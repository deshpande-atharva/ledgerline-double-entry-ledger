-- Each webhook delivery records the attempt cap of its current attempt cycle. The cap is set when
-- the delivery is created and again when it is redelivered, from the retry schedule in force at
-- that moment, so a later configuration change never lets a cycle exceed the cap it started with.
-- A delivery can enter DELIVERING only while it is below its cap; a delivery at its cap whose
-- last attempt was never recorded is failed by the dispatcher without another request.
--
-- Existing rows get the default schedule's cap (9 attempts), or their attempt count if a
-- non-default schedule already took them further.

ALTER TABLE ledger.webhook_deliveries ADD COLUMN max_attempts integer NOT NULL DEFAULT 9;

ALTER TABLE ledger.webhook_deliveries DISABLE TRIGGER webhook_deliveries_guard;
UPDATE ledger.webhook_deliveries SET max_attempts = cycle_attempts
    WHERE cycle_attempts > max_attempts;
ALTER TABLE ledger.webhook_deliveries ENABLE TRIGGER webhook_deliveries_guard;

ALTER TABLE ledger.webhook_deliveries ALTER COLUMN max_attempts DROP DEFAULT;

ALTER TABLE ledger.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_cap_valid CHECK (
        max_attempts BETWEEN 1 AND 33 AND cycle_attempts <= max_attempts);

CREATE OR REPLACE FUNCTION ledger.guard_webhook_delivery() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.id <> OLD.id OR NEW.endpoint_id <> OLD.endpoint_id OR NEW.event_id <> OLD.event_id
       OR NEW.event_type <> OLD.event_type OR NEW.payload <> OLD.payload
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'webhook delivery % identity and payload are immutable', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.attempt_count < OLD.attempt_count OR NEW.redeliveries < OLD.redeliveries THEN
        RAISE EXCEPTION 'webhook delivery % counters cannot decrease', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.status <> OLD.status OR NEW.status = 'DELIVERING' THEN
        IF NOT ledger.webhook_delivery_transition_allowed(OLD.status, NEW.status) THEN
            RAISE EXCEPTION 'webhook delivery % cannot move from % to %', OLD.id, OLD.status,
                NEW.status USING ERRCODE = 'LL129';
        END IF;
    END IF;
    IF NEW.status = 'DELIVERING'
       AND (NEW.attempt_count <> OLD.attempt_count + 1
            OR NEW.cycle_attempts <> OLD.cycle_attempts + 1
            OR NEW.redeliveries <> OLD.redeliveries
            OR NEW.lease_id = OLD.lease_id) THEN
        RAISE EXCEPTION 'webhook delivery % must start a new attempt under a new lease', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.status = 'DELIVERING' AND NEW.cycle_attempts > OLD.max_attempts THEN
        RAISE EXCEPTION 'webhook delivery % has used all % attempts of its cycle', OLD.id,
            OLD.max_attempts USING ERRCODE = 'LL132';
    END IF;
    IF OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING'
       AND (NEW.redeliveries <> OLD.redeliveries + 1 OR NEW.cycle_attempts <> 0) THEN
        RAISE EXCEPTION 'webhook delivery % is redelivered only with a new attempt cycle', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.max_attempts <> OLD.max_attempts
       AND NOT (OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING') THEN
        RAISE EXCEPTION 'webhook delivery % attempt cap changes only with a redelivery', OLD.id
            USING ERRCODE = 'LL132';
    END IF;
    IF NEW.status <> 'DELIVERING'
       AND (NEW.attempt_count <> OLD.attempt_count
            OR (NEW.redeliveries <> OLD.redeliveries
                AND NOT (OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING'))
            OR (NEW.cycle_attempts <> OLD.cycle_attempts
                AND NOT (OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING'))) THEN
        RAISE EXCEPTION 'webhook delivery % counters change only with an attempt or a redelivery',
            OLD.id USING ERRCODE = 'LL129';
    END IF;
    IF OLD.status = NEW.status AND OLD.status IN ('SUCCEEDED', 'FAILED', 'CANCELED')
       AND to_jsonb(NEW) <> to_jsonb(OLD) THEN
        RAISE EXCEPTION 'webhook delivery % is complete', OLD.id USING ERRCODE = 'LL129';
    END IF;
    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION ledger.guard_webhook_delivery() FROM PUBLIC;

GRANT UPDATE (max_attempts) ON ledger.webhook_deliveries TO ledgerline_app;

CREATE INDEX webhook_deliveries_unrecorded_idx ON ledger.webhook_deliveries (endpoint_id)
    WHERE status = 'FAILED' AND last_error_class = 'ATTEMPTS_EXHAUSTED_UNRECORDED';

COMMENT ON COLUMN ledger.webhook_deliveries.max_attempts IS
    'Attempt cap of the current attempt cycle, from the retry schedule when the cycle started.';
