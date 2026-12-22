CREATE TABLE ledger.api_keys (
    id          uuid        PRIMARY KEY,
    name        text        NOT NULL,
    secret_hash bytea       NOT NULL,
    scopes      text[]      NOT NULL,
    ledger_id   uuid        REFERENCES ledger.ledgers (id),
    created_at  timestamptz NOT NULL DEFAULT now(),
    revoked_at  timestamptz,
    CONSTRAINT api_keys_name_not_blank CHECK (length(btrim(name)) > 0),
    CONSTRAINT api_keys_secret_hash_sha256 CHECK (octet_length(secret_hash) = 32),
    CONSTRAINT api_keys_scopes_valid CHECK (
        cardinality(scopes) > 0
        AND scopes <@ ARRAY['ledger:read', 'ledger:post', 'ledger:admin']::text[])
);

COMMENT ON COLUMN ledger.api_keys.secret_hash IS
    'SHA-256 of the random secret part of the token. The token itself is never stored.';

-- Principal for rows that existed before attribution was recorded. It is revoked and its hash
-- matches no secret, so it can never authenticate.
INSERT INTO ledger.api_keys (id, name, secret_hash, scopes, revoked_at)
VALUES ('00000000-0000-0000-0000-000000000000', 'system: pre-attribution backfill',
        decode(repeat('00', 32), 'hex'), ARRAY['ledger:read'], now());

-- Adding the column with a default fills existing rows without an UPDATE, so the transaction
-- immutability trigger is not involved. The default is dropped immediately: every new row must
-- name its principal.
ALTER TABLE ledger.ledger_transactions
    ADD COLUMN created_by_api_key_id uuid NOT NULL DEFAULT '00000000-0000-0000-0000-000000000000'
        CONSTRAINT ledger_transactions_created_by_fk REFERENCES ledger.api_keys (id),
    ADD COLUMN external_reference text,
    ADD COLUMN metadata jsonb,
    ADD CONSTRAINT ledger_transactions_external_reference_length CHECK (
        external_reference IS NULL OR length(external_reference) BETWEEN 1 AND 128),
    ADD CONSTRAINT ledger_transactions_metadata_object CHECK (
        metadata IS NULL OR (jsonb_typeof(metadata) = 'object' AND octet_length(metadata::text) <= 8192));

ALTER TABLE ledger.ledger_transactions ALTER COLUMN created_by_api_key_id DROP DEFAULT;

CREATE INDEX ledger_transactions_external_reference_idx
    ON ledger.ledger_transactions (ledger_id, external_reference)
    WHERE external_reference IS NOT NULL;

REVOKE ALL ON ledger.api_keys FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.api_keys TO ledgerline_app;
