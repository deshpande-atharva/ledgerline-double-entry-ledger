-- Idempotency keys now cover every financially effective operation, not only transaction posting.
-- A completed key records the resource the operation produced or changed and the Location of the
-- original response, so a replay returns the same status, body and Location. Operations that create
-- a transaction also record it; releasing a hold creates none.

ALTER TABLE ledger.idempotency_keys
    ADD COLUMN operation text,
    ADD COLUMN resource_type text,
    ADD COLUMN resource_id uuid,
    ADD COLUMN response_location text;

ALTER TABLE ledger.idempotency_keys DISABLE TRIGGER idempotency_keys_immutable;
UPDATE ledger.idempotency_keys
SET operation = 'POST_TRANSACTION',
    resource_type = CASE WHEN transaction_id IS NULL THEN NULL ELSE 'TRANSACTION' END,
    resource_id = transaction_id,
    response_location = CASE WHEN transaction_id IS NULL THEN NULL
                             ELSE '/v1/transactions/' || transaction_id END;
ALTER TABLE ledger.idempotency_keys ENABLE TRIGGER idempotency_keys_immutable;

ALTER TABLE ledger.idempotency_keys
    ALTER COLUMN operation SET NOT NULL,
    DROP CONSTRAINT idempotency_keys_completion_consistent,
    ADD CONSTRAINT idempotency_keys_operation_valid CHECK (
        operation IN ('POST_TRANSACTION', 'REVERSE_TRANSACTION', 'AUTHORIZE_HOLD', 'CAPTURE_HOLD',
                      'RELEASE_HOLD')),
    ADD CONSTRAINT idempotency_keys_resource_type_valid CHECK (
        resource_type IS NULL OR resource_type IN ('TRANSACTION', 'HOLD')),
    ADD CONSTRAINT idempotency_keys_completion_consistent CHECK (
        (completed_at IS NULL AND transaction_id IS NULL AND response_status IS NULL
            AND response_body IS NULL AND resource_type IS NULL AND resource_id IS NULL
            AND response_location IS NULL)
        OR (completed_at IS NOT NULL AND response_status IS NOT NULL AND response_body IS NOT NULL
            AND resource_type IS NOT NULL AND resource_id IS NOT NULL
            AND response_location IS NOT NULL
            AND (transaction_id IS NOT NULL OR operation = 'RELEASE_HOLD'))),
    ADD CONSTRAINT idempotency_keys_location_relative CHECK (
        response_location IS NULL OR response_location ~ '^/v1/[A-Za-z0-9/_-]+$');

CREATE OR REPLACE FUNCTION ledger.guard_idempotency_key_immutability() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    completion_columns text[] := ARRAY['transaction_id', 'response_status', 'response_body',
                                       'completed_at', 'resource_type', 'resource_id',
                                       'response_location'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'idempotency keys are retained; delete of key % rejected', OLD.idempotency_key
            USING ERRCODE = 'LL031';
    END IF;
    IF OLD.completed_at IS NULL
       AND (to_jsonb(NEW) - completion_columns) = (to_jsonb(OLD) - completion_columns) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'idempotency key % is already completed or the update changes its identity',
        OLD.idempotency_key
        USING ERRCODE = 'LL031';
END;
$$;

GRANT UPDATE (resource_type, resource_id, response_location) ON ledger.idempotency_keys
    TO ledgerline_app;
