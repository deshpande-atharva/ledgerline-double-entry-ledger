-- Balance rebuilds recompute every materialized balance of a ledger from its journal. VERIFY reports
-- differences and changes nothing; REPAIR rewrites the balance rows that differ. Every run is kept
-- as an audit record of who ran it, when, and each account's balance before and after.
CREATE TABLE ledger.balance_rebuilds (
    id                      uuid        PRIMARY KEY,
    ledger_id               uuid        NOT NULL REFERENCES ledger.ledgers (id),
    mode                    text        NOT NULL,
    requested_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    started_at              timestamptz NOT NULL,
    finished_at             timestamptz NOT NULL,
    accounts_checked        integer     NOT NULL,
    differences             jsonb       NOT NULL,
    repaired_accounts       integer     NOT NULL,
    CONSTRAINT balance_rebuilds_mode_valid CHECK (mode IN ('VERIFY', 'REPAIR')),
    CONSTRAINT balance_rebuilds_times CHECK (finished_at >= started_at),
    CONSTRAINT balance_rebuilds_counts CHECK (accounts_checked >= 0 AND repaired_accounts >= 0),
    CONSTRAINT balance_rebuilds_differences_array CHECK (jsonb_typeof(differences) = 'array'),
    CONSTRAINT balance_rebuilds_verify_changes_nothing CHECK (mode = 'REPAIR' OR repaired_accounts = 0),
    CONSTRAINT balance_rebuilds_repair_needs_drift CHECK (
        mode = 'VERIFY' OR (repaired_accounts > 0 AND jsonb_array_length(differences) > 0))
);

CREATE INDEX balance_rebuilds_ledger_idx ON ledger.balance_rebuilds (ledger_id, started_at);

CREATE FUNCTION ledger.guard_balance_rebuild() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION 'balance rebuild records are append-only; % rejected', TG_OP
        USING ERRCODE = 'LL107';
END;
$$;

CREATE TRIGGER balance_rebuilds_append_only
    BEFORE UPDATE OR DELETE ON ledger.balance_rebuilds
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_balance_rebuild();

CREATE TRIGGER balance_rebuilds_no_truncate
    BEFORE TRUNCATE ON ledger.balance_rebuilds
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

REVOKE ALL ON FUNCTION ledger.guard_balance_rebuild() FROM PUBLIC;
REVOKE ALL ON ledger.balance_rebuilds FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.balance_rebuilds TO ledgerline_app;
