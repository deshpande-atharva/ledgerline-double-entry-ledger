-- Processor callbacks. A processor reports operation outcomes asynchronously by signed callback;
-- each delivery is stored here once its signature is verified, before it is acknowledged, so an
-- acknowledged callback is never lost. A callback is evidence of an outcome and is applied through
-- the same logic as a status inquiry: it can resolve a pending or unknown attempt, but never
-- overrides an outcome already recorded as definite (a disagreement is kept as CONFLICT for review).
--
-- Every delivery is kept. The first delivery of an event is the effective row; a repeated delivery
-- of the same event is stored as DUPLICATE and has no effect. The partial unique index makes the
-- effective row unique per processor and event, also under concurrent deliveries.

CREATE TABLE ledger.processor_callbacks (
    id                  uuid        NOT NULL PRIMARY KEY,
    processor_code      text        NOT NULL,
    processor_event_id  text        NOT NULL,
    received_at         timestamptz NOT NULL DEFAULT now(),
    signature_verified  boolean     NOT NULL,
    raw_body            text        NOT NULL,
    status              text        NOT NULL,
    processor_id        uuid        REFERENCES ledger.processors (id),
    payment_id          uuid        REFERENCES ledger.payment_intents (id),
    attempt_id          uuid        REFERENCES ledger.payment_attempts (id),
    processing_attempts integer     NOT NULL DEFAULT 0,
    next_retry_at       timestamptz,
    processed_at        timestamptz,
    note                text,
    CONSTRAINT processor_callbacks_signature_verified CHECK (signature_verified),
    CONSTRAINT processor_callbacks_code_valid CHECK (length(processor_code) BETWEEN 1 AND 64),
    CONSTRAINT processor_callbacks_event_valid CHECK (
        length(processor_event_id) BETWEEN 1 AND 128),
    CONSTRAINT processor_callbacks_body_size CHECK (octet_length(raw_body) <= 16384),
    CONSTRAINT processor_callbacks_status_valid CHECK (
        status IN ('PENDING', 'APPLIED', 'DUPLICATE', 'NO_OP', 'CONFLICT', 'UNMATCHED')),
    CONSTRAINT processor_callbacks_processed CHECK ((processed_at IS NULL) = (status = 'PENDING')),
    CONSTRAINT processor_callbacks_retry CHECK (
        next_retry_at IS NULL OR status IN ('PENDING', 'UNMATCHED')),
    CONSTRAINT processor_callbacks_attempts CHECK (processing_attempts >= 0),
    CONSTRAINT processor_callbacks_note_size CHECK (note IS NULL OR length(note) <= 500)
);

COMMENT ON TABLE ledger.processor_callbacks IS
    'Durable inbox of signed processor callbacks. One effective row per processor and event;'
    ' repeated deliveries are kept as DUPLICATE without effect. Rows are never deleted.';

CREATE UNIQUE INDEX processor_callbacks_event_key
    ON ledger.processor_callbacks (processor_code, processor_event_id)
    WHERE status <> 'DUPLICATE';
-- The retry job scans callbacks still to be processed, by next retry time.
CREATE INDEX processor_callbacks_retry_idx ON ledger.processor_callbacks (next_retry_at)
    WHERE status IN ('PENDING', 'UNMATCHED');
CREATE INDEX processor_callbacks_payment_idx ON ledger.processor_callbacks (payment_id)
    WHERE payment_id IS NOT NULL;

-- A callback names its operation by the processor idempotency key the request was sent with.
CREATE INDEX payment_attempts_processor_key_idx
    ON ledger.payment_attempts (processor_idempotency_key);

CREATE FUNCTION ledger.guard_processor_callback() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    mutable text[] := ARRAY['status', 'processor_id', 'payment_id', 'attempt_id',
                            'processing_attempts', 'next_retry_at', 'processed_at', 'note'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'processor callbacks are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL112';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status NOT IN ('PENDING', 'DUPLICATE') THEN
            RAISE EXCEPTION 'a callback is received PENDING or DUPLICATE, not %', NEW.status
                USING ERRCODE = 'LL112';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) <> (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'the delivery recorded in callback % is immutable', OLD.id
            USING ERRCODE = 'LL112';
    END IF;
    IF (OLD.processor_id IS NOT NULL AND NEW.processor_id IS DISTINCT FROM OLD.processor_id)
       OR (OLD.payment_id IS NOT NULL AND NEW.payment_id IS DISTINCT FROM OLD.payment_id)
       OR (OLD.attempt_id IS NOT NULL AND NEW.attempt_id IS DISTINCT FROM OLD.attempt_id) THEN
        RAISE EXCEPTION 'callback %: its match is written once', OLD.id USING ERRCODE = 'LL112';
    END IF;
    IF NEW.status <> OLD.status
       AND NOT ((OLD.status = 'PENDING'
                 AND NEW.status IN ('APPLIED', 'NO_OP', 'CONFLICT', 'UNMATCHED'))
                OR (OLD.status = 'UNMATCHED' AND NEW.status IN ('APPLIED', 'NO_OP', 'CONFLICT')))
    THEN
        RAISE EXCEPTION 'callback % may not move from % to %', OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL112';
    END IF;
    IF OLD.status NOT IN ('PENDING', 'UNMATCHED') AND to_jsonb(NEW) <> to_jsonb(OLD) THEN
        RAISE EXCEPTION 'callback % is settled as %', OLD.id, OLD.status USING ERRCODE = 'LL112';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER processor_callbacks_lifecycle
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.processor_callbacks
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_processor_callback();

CREATE TRIGGER processor_callbacks_no_truncate
    BEFORE TRUNCATE ON ledger.processor_callbacks
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

REVOKE ALL ON FUNCTION ledger.guard_processor_callback() FROM PUBLIC;
REVOKE ALL ON ledger.processor_callbacks FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.processor_callbacks TO ledgerline_app;
GRANT UPDATE (status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at,
              processed_at, note)
    ON ledger.processor_callbacks TO ledgerline_app;
