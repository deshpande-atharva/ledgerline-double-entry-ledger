-- Fencing of failed authorizations. When the processor has no record of an authorization after the
-- settle window, the payment fails; a copy of the request still in transit could nevertheless be
-- applied later. The fence is a cancel sent under the authorization's own processor key to the
-- same processor, which tombstones the key (or voids an authorization already created under it).
-- It is recorded as a FENCE attempt; the payment's fence_state tracks it until the processor
-- confirms. The payment status stays FAILED throughout.

ALTER TABLE ledger.payment_attempts
    DROP CONSTRAINT payment_attempts_operation_valid,
    ADD CONSTRAINT payment_attempts_operation_valid
        CHECK (operation IN ('AUTHORIZE', 'CAPTURE', 'CANCEL', 'FENCE')),
    DROP CONSTRAINT payment_attempts_amount,
    ADD CONSTRAINT payment_attempts_amount CHECK (
        (amount_minor IS NULL) = (operation IN ('CANCEL', 'FENCE'))
        AND (amount_minor IS NULL OR amount_minor > 0)),
    ADD CONSTRAINT payment_attempts_fence_sent CHECK (operation <> 'FENCE' OR request_kind = 'SEND');

ALTER TABLE ledger.payment_intents
    ADD COLUMN fence_state text,
    ADD CONSTRAINT payment_intents_fence_state_valid
        CHECK (fence_state IN ('PENDING', 'DONE', 'REJECTED')),
    ADD CONSTRAINT payment_intents_fence_failed_card CHECK (
        fence_state IS NULL OR (method = 'CARD' AND status = 'FAILED'));

COMMENT ON COLUMN ledger.payment_intents.fence_state IS
    'Progress of the fence of a failed card authorization: PENDING until the processor confirms'
    ' the cancel under the authorization key (DONE) or definitively refuses it (REJECTED).';

-- The resolver also scans payments whose fence is still to be confirmed.
CREATE INDEX payment_intents_fence_pending_idx ON ledger.payment_intents (next_resolution_at)
    WHERE fence_state = 'PENDING';

CREATE OR REPLACE FUNCTION ledger.guard_payment_intent() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    mutable text[] := ARRAY['status', 'failure_code', 'processor_id', 'processor_reference',
                            'hold_id', 'captured_amount_minor', 'fee_minor', 'fee_account_id',
                            'capture_transaction_id', 'fee_transaction_id', 'next_resolution_at',
                            'fence_state', 'updated_at', 'version'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payments are retained; delete of payment % rejected', OLD.id
            USING ERRCODE = 'LL101';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'CREATED' OR NEW.version <> 0 OR NEW.processor_id IS NOT NULL
           OR NEW.hold_id IS NOT NULL OR NEW.processor_reference IS NOT NULL
           OR NEW.captured_amount_minor IS NOT NULL OR NEW.capture_transaction_id IS NOT NULL
           OR NEW.fee_transaction_id IS NOT NULL OR NEW.fence_state IS NOT NULL THEN
            RAISE EXCEPTION 'payments are created in status CREATED with no outcome recorded'
                USING ERRCODE = 'LL101';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) <> (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'the identity of payment % is immutable', OLD.id USING ERRCODE = 'LL101';
    END IF;
    IF NEW.version <> OLD.version + 1 THEN
        RAISE EXCEPTION 'payment % update must increment its version (% -> %)',
            OLD.id, OLD.version, NEW.version
            USING ERRCODE = 'LL101';
    END IF;
    IF (OLD.processor_id IS NOT NULL AND NEW.processor_id IS DISTINCT FROM OLD.processor_id)
       OR (OLD.processor_reference IS NOT NULL
           AND NEW.processor_reference IS DISTINCT FROM OLD.processor_reference)
       OR (OLD.hold_id IS NOT NULL AND NEW.hold_id IS DISTINCT FROM OLD.hold_id)
       OR (OLD.captured_amount_minor IS NOT NULL
           AND NEW.captured_amount_minor IS DISTINCT FROM OLD.captured_amount_minor)
       OR (OLD.fee_minor IS NOT NULL AND NEW.fee_minor IS DISTINCT FROM OLD.fee_minor)
       OR (OLD.capture_transaction_id IS NOT NULL
           AND NEW.capture_transaction_id IS DISTINCT FROM OLD.capture_transaction_id)
       OR (OLD.fee_transaction_id IS NOT NULL
           AND NEW.fee_transaction_id IS DISTINCT FROM OLD.fee_transaction_id) THEN
        RAISE EXCEPTION 'payment %: processor, references and recorded outcomes are written once',
            OLD.id
            USING ERRCODE = 'LL101';
    END IF;
    IF NEW.status <> OLD.status
       AND NOT ledger.payment_transition_allowed(OLD.method, OLD.status, NEW.status) THEN
        RAISE EXCEPTION 'payment % (%) may not move from % to %',
            OLD.id, OLD.method, OLD.status, NEW.status
            USING ERRCODE = 'LL101';
    END IF;
    IF NEW.fence_state IS DISTINCT FROM OLD.fence_state
       AND NOT ((OLD.fence_state IS NULL AND NEW.fence_state = 'PENDING')
                OR (OLD.fence_state = 'PENDING' AND NEW.fence_state IN ('DONE', 'REJECTED'))) THEN
        RAISE EXCEPTION 'payment % fence may not move from % to %',
            OLD.id, coalesce(OLD.fence_state, 'none'), coalesce(NEW.fence_state, 'none')
            USING ERRCODE = 'LL108';
    END IF;
    RETURN NEW;
END;
$$;

-- A fence is sent only for a failed card payment whose fence is pending, to the payment's
-- processor, under the key of one of its authorization requests.
CREATE FUNCTION ledger.check_fence_attempt() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.operation <> 'FENCE' THEN
        RETURN NEW;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM ledger.payment_intents p
        WHERE p.id = NEW.payment_id AND p.method = 'CARD' AND p.status = 'FAILED'
          AND p.fence_state = 'PENDING') THEN
        RAISE EXCEPTION 'payment % has no pending fence', NEW.payment_id USING ERRCODE = 'LL108';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM ledger.payment_attempts a
        WHERE a.payment_id = NEW.payment_id AND a.operation = 'AUTHORIZE'
          AND a.request_kind = 'SEND' AND a.processor_idempotency_key = NEW.processor_idempotency_key) THEN
        RAISE EXCEPTION 'a fence of payment % must reuse an authorization key', NEW.payment_id
            USING ERRCODE = 'LL108';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER payment_attempts_fence_target
    BEFORE INSERT ON ledger.payment_attempts
    FOR EACH ROW EXECUTE FUNCTION ledger.check_fence_attempt();

REVOKE ALL ON FUNCTION ledger.check_fence_attempt() FROM PUBLIC;

GRANT UPDATE (fence_state) ON ledger.payment_intents TO ledgerline_app;
