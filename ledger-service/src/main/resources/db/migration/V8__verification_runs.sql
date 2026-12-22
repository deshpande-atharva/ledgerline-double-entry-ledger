CREATE TABLE ledger.verification_runs (
    id                    uuid        PRIMARY KEY,
    ledger_id             uuid        NOT NULL REFERENCES ledger.ledgers (id),
    trigger_kind          text        NOT NULL,
    requested_by_api_key_id uuid  REFERENCES ledger.api_keys (id),
    started_at            timestamptz NOT NULL,
    finished_at           timestamptz NOT NULL,
    status                text        NOT NULL,
    snapshot_isolation    text        NOT NULL,
    transactions_checked  bigint      NOT NULL,
    entries_checked       bigint      NOT NULL,
    accounts_checked      bigint      NOT NULL,
    violation_count       integer     NOT NULL,
    violations            jsonb       NOT NULL,
    CONSTRAINT verification_runs_trigger_kind_valid CHECK (trigger_kind IN ('SCHEDULED', 'ON_DEMAND')),
    CONSTRAINT verification_runs_status_valid CHECK (status IN ('PASSED', 'FAILED')),
    CONSTRAINT verification_runs_status_matches_count CHECK (
        (status = 'PASSED') = (violation_count = 0)),
    CONSTRAINT verification_runs_violations_array CHECK (jsonb_typeof(violations) = 'array'),
    CONSTRAINT verification_runs_finished_after_start CHECK (finished_at >= started_at)
);

CREATE INDEX verification_runs_ledger_started_idx ON ledger.verification_runs (ledger_id, started_at);

REVOKE ALL ON ledger.verification_runs FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.verification_runs TO ledgerline_app;
