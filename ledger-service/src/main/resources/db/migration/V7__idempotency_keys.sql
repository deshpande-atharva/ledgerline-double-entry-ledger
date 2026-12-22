CREATE TABLE ledger.idempotency_keys (
    api_key_id          uuid        NOT NULL REFERENCES ledger.api_keys (id),
    idempotency_key     text        NOT NULL,
    ledger_id           uuid        NOT NULL REFERENCES ledger.ledgers (id),
    request_fingerprint bytea       NOT NULL,
    transaction_id      uuid        REFERENCES ledger.ledger_transactions (id),
    response_status     smallint,
    response_body       text,
    created_at          timestamptz NOT NULL DEFAULT now(),
    completed_at        timestamptz,
    CONSTRAINT idempotency_keys_pkey PRIMARY KEY (api_key_id, idempotency_key),
    CONSTRAINT idempotency_keys_key_format CHECK (idempotency_key ~ '^[\x21-\x7E]{1,255}$'),
    CONSTRAINT idempotency_keys_fingerprint_sha256 CHECK (octet_length(request_fingerprint) = 32),
    CONSTRAINT idempotency_keys_response_status_valid CHECK (
        response_status IS NULL OR response_status BETWEEN 200 AND 299),
    CONSTRAINT idempotency_keys_response_body_json CHECK (
        response_body IS NULL OR response_body IS JSON OBJECT),
    CONSTRAINT idempotency_keys_completion_consistent CHECK (
        (transaction_id IS NULL AND response_status IS NULL AND response_body IS NULL
            AND completed_at IS NULL)
        OR (transaction_id IS NOT NULL AND response_status IS NOT NULL
            AND response_body IS NOT NULL AND completed_at IS NOT NULL))
);

CREATE UNIQUE INDEX idempotency_keys_transaction_id_key
    ON ledger.idempotency_keys (transaction_id) WHERE transaction_id IS NOT NULL;
CREATE INDEX idempotency_keys_ledger_id_idx ON ledger.idempotency_keys (ledger_id);

COMMENT ON COLUMN ledger.idempotency_keys.response_body IS
    'Exact response bytes, so a replay is byte-identical. jsonb would normalise key order and spacing.';

-- A key row is claimed and completed in the transaction that posts. It may only commit completed,
-- so a rolled-back or failed posting never leaves a key behind.
CREATE FUNCTION ledger.check_idempotency_key_completed() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    completed boolean;
BEGIN
    SELECT k.completed_at IS NOT NULL INTO completed
    FROM ledger.idempotency_keys k
    WHERE k.api_key_id = NEW.api_key_id AND k.idempotency_key = NEW.idempotency_key;

    IF completed IS FALSE THEN
        RAISE EXCEPTION 'idempotency key % was claimed but no completed response was recorded',
            NEW.idempotency_key
            USING ERRCODE = 'LL030';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER idempotency_keys_completed_at_commit
    AFTER INSERT ON ledger.idempotency_keys
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_idempotency_key_completed();

-- Completion happens exactly once; a completed key is immutable and keys are never deleted.
CREATE FUNCTION ledger.guard_idempotency_key_immutability() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'idempotency keys are retained; delete of key % rejected', OLD.idempotency_key
            USING ERRCODE = 'LL031';
    END IF;
    IF OLD.completed_at IS NULL
       AND (to_jsonb(NEW) - ARRAY['transaction_id', 'response_status', 'response_body', 'completed_at'])
           = (to_jsonb(OLD) - ARRAY['transaction_id', 'response_status', 'response_body', 'completed_at']) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'idempotency key % is already completed or the update changes its identity',
        OLD.idempotency_key
        USING ERRCODE = 'LL031';
END;
$$;

CREATE TRIGGER idempotency_keys_immutable
    BEFORE UPDATE OR DELETE ON ledger.idempotency_keys
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_idempotency_key_immutability();

CREATE TRIGGER idempotency_keys_no_truncate
    BEFORE TRUNCATE ON ledger.idempotency_keys
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

REVOKE ALL ON FUNCTION ledger.check_idempotency_key_completed(),
    ledger.guard_idempotency_key_immutability() FROM PUBLIC;

REVOKE ALL ON ledger.idempotency_keys FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.idempotency_keys TO ledgerline_app;
GRANT UPDATE (transaction_id, response_status, response_body, completed_at)
    ON ledger.idempotency_keys TO ledgerline_app;
