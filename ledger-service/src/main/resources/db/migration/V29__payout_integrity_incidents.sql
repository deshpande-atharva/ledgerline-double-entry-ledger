-- Payout writes that passed the application's checks and were then rejected at commit by the
-- payout consistency check (LL152). The rejected write rolls back, so the incident is recorded in
-- its own transaction and stays a CRITICAL review item until a person resolves it.

CREATE TABLE ledger.payout_integrity_incidents (
    id                     uuid        PRIMARY KEY,
    ledger_id              uuid        NOT NULL REFERENCES ledger.ledgers (id),
    payout_id              uuid,
    operation              text        NOT NULL,
    sql_state              text        NOT NULL,
    detail                 text        NOT NULL,
    occurred_at            timestamptz NOT NULL DEFAULT now(),
    resolved_at            timestamptz,
    resolved_by_api_key_id uuid        REFERENCES ledger.api_keys (id),
    resolution_note        text,
    CONSTRAINT payout_integrity_incidents_operation
        CHECK (operation IN ('ASSEMBLE', 'MARK_PAID', 'MARK_RETURNED', 'CANCEL', 'RECORD_FILE')),
    CONSTRAINT payout_integrity_incidents_sql_state CHECK (sql_state ~ '^[0-9A-Z]{5}$'),
    CONSTRAINT payout_integrity_incidents_detail CHECK (length(detail) BETWEEN 1 AND 1000),
    CONSTRAINT payout_integrity_incidents_note
        CHECK (resolution_note IS NULL OR length(resolution_note) BETWEEN 1 AND 500),
    CONSTRAINT payout_integrity_incidents_resolution
        CHECK ((resolved_at IS NULL) = (resolved_by_api_key_id IS NULL)
            AND (resolved_at IS NULL) = (resolution_note IS NULL))
);

CREATE INDEX payout_integrity_incidents_open
    ON ledger.payout_integrity_incidents (ledger_id, occurred_at) WHERE resolved_at IS NULL;

CREATE FUNCTION ledger.guard_payout_integrity_incident() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payout integrity incidents are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    IF OLD.resolved_at IS NOT NULL THEN
        RAISE EXCEPTION 'payout integrity incident % is resolved and final', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    IF (NEW.id, NEW.ledger_id, NEW.payout_id, NEW.operation, NEW.sql_state, NEW.detail,
        NEW.occurred_at)
        IS DISTINCT FROM (OLD.id, OLD.ledger_id, OLD.payout_id, OLD.operation, OLD.sql_state,
                          OLD.detail, OLD.occurred_at) THEN
        RAISE EXCEPTION 'payout integrity incident %: recorded columns are immutable', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER payout_integrity_incidents_guarded
    BEFORE UPDATE OR DELETE ON ledger.payout_integrity_incidents
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_integrity_incident();
CREATE TRIGGER payout_integrity_incidents_no_truncate
    BEFORE TRUNCATE ON ledger.payout_integrity_incidents
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

REVOKE ALL ON FUNCTION ledger.guard_payout_integrity_incident() FROM PUBLIC;

GRANT UPDATE (resolved_at, resolved_by_api_key_id, resolution_note)
    ON ledger.payout_integrity_incidents TO ledgerline_app;
