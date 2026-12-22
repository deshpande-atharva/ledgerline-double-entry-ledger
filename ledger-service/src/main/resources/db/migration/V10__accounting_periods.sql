-- Error codes raised here (SQLSTATE class LL):
--   LL070 no accounting period covers a new transaction's effective time
--   LL071 the covering accounting period is closed
--   LL072 accounting period update rejected (only OPEN -> CLOSED; other columns immutable)
--   LL073 accounting period closed while an earlier period of the ledger is open
--   LL074 accounting period opened before a closed period of the ledger
--   LL075 accounting period or closing balance delete rejected
--   LL076 closing balances written for a period that is not closed, or changed

-- btree_gist is a trusted extension: the database owner creates it without superuser rights.
CREATE EXTENSION IF NOT EXISTS btree_gist SCHEMA ledger;

CREATE TABLE ledger.accounting_periods (
    id                   uuid        PRIMARY KEY,
    ledger_id            uuid        NOT NULL REFERENCES ledger.ledgers (id),
    starts_at            timestamptz NOT NULL,
    ends_at              timestamptz NOT NULL,
    status               text        NOT NULL DEFAULT 'OPEN',
    created_at           timestamptz NOT NULL DEFAULT now(),
    closed_at            timestamptz,
    closed_by_api_key_id uuid        REFERENCES ledger.api_keys (id),
    CONSTRAINT accounting_periods_range_valid CHECK (starts_at < ends_at),
    CONSTRAINT accounting_periods_status_valid CHECK (status IN ('OPEN', 'CLOSED')),
    CONSTRAINT accounting_periods_close_consistent CHECK (
        (status = 'OPEN' AND closed_at IS NULL AND closed_by_api_key_id IS NULL)
        OR (status = 'CLOSED' AND closed_at IS NOT NULL AND closed_by_api_key_id IS NOT NULL)),
    -- Half-open [starts_at, ends_at): adjacent periods touch without overlapping.
    CONSTRAINT accounting_periods_no_overlap EXCLUDE USING gist (
        ledger_id WITH =, tstzrange(starts_at, ends_at, '[)') WITH &&)
);

COMMENT ON TABLE ledger.accounting_periods IS
    'Half-open [starts_at, ends_at) per ledger, UTC. Every new transaction needs an OPEN covering period.';

CREATE TABLE ledger.period_closing_balances (
    period_id      uuid    NOT NULL REFERENCES ledger.accounting_periods (id),
    account_id     uuid    NOT NULL REFERENCES ledger.accounts (id),
    currency       char(3) NOT NULL REFERENCES ledger.currencies (code),
    posted_debits  bigint  NOT NULL,
    posted_credits bigint  NOT NULL,
    CONSTRAINT period_closing_balances_pkey PRIMARY KEY (period_id, account_id),
    CONSTRAINT period_closing_balances_sums_non_negative CHECK (
        posted_debits >= 0 AND posted_credits >= 0)
);

COMMENT ON TABLE ledger.period_closing_balances IS
    'Cumulative posted sums of entries effective before the period end, written once at close.';

-- Period administration (opening and closing) for one ledger is serialised by a transaction-scoped
-- advisory lock, so a period can never be opened before a period that is concurrently being closed.
CREATE FUNCTION ledger.lock_period_administration(p_ledger_id uuid) RETURNS void
    LANGUAGE sql AS
$$
    SELECT pg_advisory_xact_lock(hashtextextended('ledgerline.periods:' || p_ledger_id::text, 0));
$$;

-- Postings into a period take its gate in shared mode and closing takes it exclusively, before
-- either touches the period row. Advisory locks queue fairly: once a close waits for the gate, later
-- postings queue behind it instead of renewing the shared row lock indefinitely, so a steady stream
-- of postings cannot starve a close.
CREATE FUNCTION ledger.lock_period_gate(p_period_id uuid, p_exclusive boolean) RETURNS void
    LANGUAGE plpgsql AS
$$
BEGIN
    IF p_exclusive THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('ledgerline.period:' || p_period_id::text, 0));
    ELSE
        PERFORM pg_advisory_xact_lock_shared(
            hashtextextended('ledgerline.period:' || p_period_id::text, 0));
    END IF;
END;
$$;

-- Every new transaction must fall in an OPEN period. After the shared gate, FOR SHARE conflicts
-- with the row lock that closing takes, so a close waits for in-flight postings into the period,
-- and a posting that waited for a close re-reads the period row and sees it CLOSED.
CREATE FUNCTION ledger.require_open_period() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    covering_id   uuid;
    period_status text;
BEGIN
    SELECT p.id INTO covering_id
    FROM ledger.accounting_periods p
    WHERE p.ledger_id = NEW.ledger_id
      AND tstzrange(p.starts_at, p.ends_at, '[)') @> NEW.effective_at;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'no accounting period of ledger % covers %', NEW.ledger_id, NEW.effective_at
            USING ERRCODE = 'LL070';
    END IF;

    PERFORM ledger.lock_period_gate(covering_id, false);
    SELECT p.status INTO period_status
    FROM ledger.accounting_periods p
    WHERE p.id = covering_id
    FOR SHARE;

    IF period_status <> 'OPEN' THEN
        RAISE EXCEPTION 'the accounting period of ledger % covering % is closed',
            NEW.ledger_id, NEW.effective_at
            USING ERRCODE = 'LL071';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER ledger_transactions_require_open_period
    BEFORE INSERT ON ledger.ledger_transactions
    FOR EACH ROW EXECUTE FUNCTION ledger.require_open_period();

CREATE FUNCTION ledger.guard_period_insert() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.lock_period_administration(NEW.ledger_id);
    IF NEW.status <> 'OPEN' THEN
        RAISE EXCEPTION 'accounting periods are created OPEN' USING ERRCODE = 'LL072';
    END IF;
    IF EXISTS (SELECT 1 FROM ledger.accounting_periods
               WHERE ledger_id = NEW.ledger_id AND status = 'CLOSED' AND starts_at >= NEW.ends_at) THEN
        RAISE EXCEPTION 'accounting period [%, %) of ledger % ends before a closed period',
            NEW.starts_at, NEW.ends_at, NEW.ledger_id
            USING ERRCODE = 'LL074';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER accounting_periods_guard_insert
    BEFORE INSERT ON ledger.accounting_periods
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_period_insert();

CREATE FUNCTION ledger.guard_period_update() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'accounting periods are retained; delete of period % rejected', OLD.id
            USING ERRCODE = 'LL075';
    END IF;
    IF NOT (OLD.status = 'OPEN' AND NEW.status = 'CLOSED'
            AND (to_jsonb(NEW) - ARRAY['status', 'closed_at', 'closed_by_api_key_id'])
                = (to_jsonb(OLD) - ARRAY['status', 'closed_at', 'closed_by_api_key_id'])) THEN
        RAISE EXCEPTION 'accounting period % may only change from OPEN to CLOSED (attempted % -> %)',
            OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL072';
    END IF;
    PERFORM ledger.lock_period_administration(OLD.ledger_id);
    IF EXISTS (SELECT 1 FROM ledger.accounting_periods
               WHERE ledger_id = OLD.ledger_id AND status = 'OPEN' AND ends_at <= OLD.starts_at) THEN
        RAISE EXCEPTION 'accounting period % cannot close while an earlier period is open', OLD.id
            USING ERRCODE = 'LL073';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER accounting_periods_guard_update
    BEFORE UPDATE OR DELETE ON ledger.accounting_periods
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_period_update();

CREATE TRIGGER accounting_periods_no_truncate
    BEFORE TRUNCATE ON ledger.accounting_periods
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE FUNCTION ledger.guard_closing_balance() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'closing balances are retained' USING ERRCODE = 'LL075';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION 'closing balances are immutable' USING ERRCODE = 'LL076';
    END IF;
    IF (SELECT status FROM ledger.accounting_periods WHERE id = NEW.period_id) <> 'CLOSED' THEN
        RAISE EXCEPTION 'closing balances may only be written for a closed period'
            USING ERRCODE = 'LL076';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER period_closing_balances_guard
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.period_closing_balances
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_closing_balance();

CREATE TRIGGER period_closing_balances_no_truncate
    BEFORE TRUNCATE ON ledger.period_closing_balances
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Existing ledgers get open UTC calendar-month periods from the month of their earliest activity
-- through the month after the migration runs, so existing transactions stay covered.
INSERT INTO ledger.accounting_periods (id, ledger_id, starts_at, ends_at)
SELECT gen_random_uuid(), l.id, gs.m AT TIME ZONE 'UTC', (gs.m + interval '1 month') AT TIME ZONE 'UTC'
FROM ledger.ledgers l
CROSS JOIN LATERAL (
    SELECT date_trunc('month',
                      least(l.created_at, coalesce(min(t.effective_at), l.created_at)) AT TIME ZONE 'UTC')
               AS first_month
    FROM ledger.ledger_transactions t
    WHERE t.ledger_id = l.id) f
CROSS JOIN LATERAL generate_series(
    f.first_month,
    date_trunc('month', now() AT TIME ZONE 'UTC') + interval '1 month',
    interval '1 month') AS gs(m);

REVOKE ALL ON FUNCTION ledger.lock_period_administration(uuid),
    ledger.lock_period_gate(uuid, boolean), ledger.require_open_period(),
    ledger.guard_period_insert(), ledger.guard_period_update(), ledger.guard_closing_balance()
    FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ledger.lock_period_administration(uuid),
    ledger.lock_period_gate(uuid, boolean) TO ledgerline_app;

REVOKE ALL ON ledger.accounting_periods, ledger.period_closing_balances FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.accounting_periods TO ledgerline_app;
-- Closing is the only update. Column-level UPDATE also lets the runtime role lock a period row
-- FOR SHARE, which the posting trigger needs.
GRANT UPDATE (status, closed_at, closed_by_api_key_id) ON ledger.accounting_periods TO ledgerline_app;
GRANT SELECT, INSERT ON ledger.period_closing_balances TO ledgerline_app;
