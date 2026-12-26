-- Merchant payouts: payout settings per merchant, payouts assembled from payable source
-- transactions, payout instruction files, payout events, and the read-only views through which the
-- payouts module reads the data of the ledger, payments and settlement modules.
--
-- Error codes:
--   LL150 payout, payout item, payout file or payout settings change rejected
--   LL151 payout item not eligible
--   LL152 payout inconsistent at commit (items, postings, file, events)
--   LL153 PAYOUT or PAYOUT_REVERSAL transaction without its payout
--   LL154 payout file inconsistent at commit
--   LL155 payout would leave the merchant payable negative

-- ---------------------------------------------------------------------------------------------
-- Read-only views published by their owning modules. Each is the contract through which another
-- module reads the owner's data; the tables behind it stay private to the owner.
-- ---------------------------------------------------------------------------------------------

-- Ledger module: posted entries with their transaction, and account balances with their account.
CREATE VIEW ledger.transaction_entries_view AS
SELECT t.id AS transaction_id, t.ledger_id, t.kind, t.status AS transaction_status,
       t.effective_at, e.account_id, e.currency, e.direction, e.amount_minor,
       e.status AS entry_status
FROM ledger.ledger_transactions t
JOIN ledger.entries e ON e.transaction_id = t.id;

COMMENT ON VIEW ledger.transaction_entries_view IS
    'Published by the ledger module: every entry with its transaction''s kind and status.';

CREATE VIEW ledger.account_balances_view AS
SELECT a.id AS account_id, a.ledger_id, a.currency, a.type, a.normal_balance, a.allow_negative,
       a.system_role, b.posted_debits, b.posted_credits, b.pending_debits, b.pending_credits,
       CASE a.normal_balance
           WHEN 'CREDIT' THEN b.posted_credits - b.posted_debits
           ELSE b.posted_debits - b.posted_credits
       END AS posted_minor,
       CASE a.normal_balance
           WHEN 'CREDIT' THEN b.posted_credits - b.posted_debits - b.pending_debits
           ELSE b.posted_debits - b.posted_credits - b.pending_credits
       END AS available_minor
FROM ledger.accounts a
JOIN ledger.account_balances b ON b.account_id = a.id;

COMMENT ON VIEW ledger.account_balances_view IS
    'Published by the ledger module: each account with its materialized balance, signed by the'
    ' account''s normal side.';

-- Payments module: merchants, and every posted payment transaction that moved a merchant's
-- payable, with the signed amount it moved there (credits positive, debits negative).
CREATE VIEW ledger.merchants_view AS
SELECT m.id AS merchant_id, m.ledger_id, m.code, m.name, m.currency, m.payable_account_id
FROM ledger.merchants m;

COMMENT ON VIEW ledger.merchants_view IS
    'Published by the payments module: merchant identity and payable account.';

CREATE VIEW ledger.merchant_payable_movements_view AS
WITH sources AS (
    SELECT p.capture_transaction_id AS transaction_id, p.id AS payment_id, NULL::uuid AS refund_id,
           p.merchant_id, p.method, 'CAPTURE'::text AS movement
    FROM ledger.payment_intents p
    WHERE p.method = 'CARD' AND p.capture_transaction_id IS NOT NULL
    UNION ALL
    SELECT h.capture_transaction_id, p.id, NULL::uuid, p.merchant_id, p.method, 'CAPTURE'
    FROM ledger.payment_intents p
    JOIN ledger.holds h ON h.id = p.hold_id
    WHERE p.method = 'WALLET' AND h.capture_transaction_id IS NOT NULL
    UNION ALL
    SELECT p.fee_transaction_id, p.id, NULL::uuid, p.merchant_id, p.method, 'FEE'
    FROM ledger.payment_intents p
    WHERE p.fee_transaction_id IS NOT NULL
    UNION ALL
    SELECT r.refund_transaction_id, p.id, r.id, p.merchant_id, p.method, 'REFUND'
    FROM ledger.payment_refunds r
    JOIN ledger.payment_intents p ON p.id = r.payment_id
    WHERE r.refund_transaction_id IS NOT NULL)
SELECT s.transaction_id, t.ledger_id, m.currency, s.merchant_id, m.payable_account_id,
       s.payment_id, s.refund_id, s.method, s.movement, t.kind, t.effective_at,
       sum(CASE e.direction WHEN 'CREDIT' THEN e.amount_minor ELSE -e.amount_minor END)
           AS merchant_amount_minor
FROM sources s
JOIN ledger.merchants m ON m.id = s.merchant_id
JOIN ledger.ledger_transactions t ON t.id = s.transaction_id AND t.status = 'POSTED'
JOIN ledger.entries e ON e.transaction_id = t.id AND e.account_id = m.payable_account_id
                     AND e.status = 'POSTED'
GROUP BY s.transaction_id, t.ledger_id, m.currency, s.merchant_id, m.payable_account_id,
         s.payment_id, s.refund_id, s.method, s.movement, t.kind, t.effective_at;

COMMENT ON VIEW ledger.merchant_payable_movements_view IS
    'Published by the payments module: each posted card capture, wallet capture, wallet fee and'
    ' refund with the signed amount it moved on the merchant payable (credit positive).';

-- Settlement module: card items in closed batches, and business calendars with their holidays.
CREATE VIEW ledger.settled_items_view AS
SELECT i.source_transaction_id, i.batch_id, b.ledger_id, b.currency, b.settlement_date,
       b.closed_at
FROM ledger.settlement_items i
JOIN ledger.settlement_batches b ON b.id = i.batch_id
WHERE b.status = 'CLOSED';

COMMENT ON VIEW ledger.settled_items_view IS
    'Published by the settlement module: source transactions settled in a CLOSED batch.';

CREATE VIEW ledger.business_calendars_view AS
SELECT c.code, c.time_zone FROM ledger.business_calendars c;

CREATE VIEW ledger.calendar_holidays_view AS
SELECT h.calendar_code, h.holiday_date FROM ledger.calendar_holidays h;

COMMENT ON VIEW ledger.business_calendars_view IS
    'Published by the settlement module: business calendars and their time zones.';
COMMENT ON VIEW ledger.calendar_holidays_view IS
    'Published by the settlement module: the holidays of each business calendar.';

-- Business-day arithmetic over the published calendar views (Saturdays and Sundays are weekends).
CREATE FUNCTION ledger.is_business_day(p_calendar text, p_date date) RETURNS boolean
    LANGUAGE sql STABLE AS
$$
SELECT extract(isodow FROM p_date) < 6
   AND NOT EXISTS (SELECT 1 FROM ledger.calendar_holidays_view h
                   WHERE h.calendar_code = p_calendar AND h.holiday_date = p_date)
$$;

CREATE FUNCTION ledger.next_business_day_on_or_after(p_calendar text, p_date date) RETURNS date
    LANGUAGE plpgsql STABLE AS
$$
DECLARE
    d date := p_date;
BEGIN
    FOR i IN 1..3660 LOOP
        IF ledger.is_business_day(p_calendar, d) THEN
            RETURN d;
        END IF;
        d := d + 1;
    END LOOP;
    RAISE EXCEPTION 'calendar % has no business day within ten years of %', p_calendar, p_date;
END;
$$;

CREATE FUNCTION ledger.add_business_days(p_calendar text, p_date date, p_days integer)
    RETURNS date
    LANGUAGE plpgsql STABLE AS
$$
DECLARE
    d date := p_date;
    n integer := p_days;
BEGIN
    WHILE n > 0 LOOP
        d := ledger.next_business_day_on_or_after(p_calendar, d + 1);
        n := n - 1;
    END LOOP;
    RETURN d;
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- Ledger: the payouts-in-transit system role and the payout transaction kinds.
-- ---------------------------------------------------------------------------------------------

ALTER TABLE ledger.accounts
    DROP CONSTRAINT accounts_system_role_valid,
    ADD CONSTRAINT accounts_system_role_valid CHECK (
        system_role IN ('FX_POSITION', 'FEE_REVENUE', 'SETTLEMENT_CLEARING', 'PROCESSOR_FEE_EXPENSE',
                        'PAYOUTS_IN_TRANSIT')),
    ADD CONSTRAINT accounts_payouts_in_transit_kind CHECK (
        system_role IS DISTINCT FROM 'PAYOUTS_IN_TRANSIT'
        OR (type = 'LIABILITY' AND normal_balance = 'CREDIT' AND NOT allow_negative));

-- Existing ledgers get a payouts-in-transit account beside each settlement clearing account.
WITH clearing AS (
    SELECT a.ledger_id, a.currency, gen_random_uuid() AS id
    FROM ledger.accounts a
    WHERE a.system_role = 'SETTLEMENT_CLEARING'
      AND NOT EXISTS (SELECT 1 FROM ledger.accounts x
                      WHERE x.ledger_id = a.ledger_id
                        AND (x.code = 'PAYOUTS_IN_TRANSIT'
                             OR (x.currency = a.currency AND x.system_role = 'PAYOUTS_IN_TRANSIT')))),
inserted AS (
    INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency,
                                 allow_negative, system_role)
    SELECT id, ledger_id, 'PAYOUTS_IN_TRANSIT', 'Merchant payouts in transit', 'LIABILITY',
           'CREDIT', currency, false, 'PAYOUTS_IN_TRANSIT'
    FROM clearing
    RETURNING id, normal_balance, allow_negative)
INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)
SELECT id, normal_balance, allow_negative FROM inserted;

-- PAYOUT: a merchant payout created (merchant payable to payouts in transit).
-- PAYOUT_REVERSAL: a canceled or returned payout (the mirror of its PAYOUT).
ALTER TABLE ledger.ledger_transactions
    DROP CONSTRAINT ledger_transactions_kind_valid,
    ADD CONSTRAINT ledger_transactions_kind_valid CHECK (
        kind IN ('STANDARD', 'HOLD_AUTHORIZATION', 'HOLD_CAPTURE', 'REVERSAL', 'ADJUSTMENT',
                 'FX_CONVERSION', 'PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND', 'SETTLEMENT',
                 'PAYOUT', 'PAYOUT_REVERSAL'));

-- Payout transactions are corrected through their payout (cancel or return), never reversed.
CREATE OR REPLACE FUNCTION ledger.check_reversal(p_reversal_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    reversal record;
    target   record;
    mismatches bigint;
BEGIN
    SELECT id, status, effective_at, reverses_transaction_id INTO reversal
    FROM ledger.ledger_transactions WHERE id = p_reversal_id;

    SELECT id, status, kind, effective_at INTO target
    FROM ledger.ledger_transactions WHERE id = reversal.reverses_transaction_id;

    IF target.status <> 'POSTED'
       OR target.kind IN ('REVERSAL', 'SETTLEMENT', 'PAYOUT', 'PAYOUT_REVERSAL')
       OR reversal.status <> 'POSTED' OR reversal.effective_at < target.effective_at THEN
        RAISE EXCEPTION 'transaction % cannot reverse transaction % (target status %, kind %)',
            reversal.id, target.id, target.status, target.kind
            USING ERRCODE = 'LL040';
    END IF;

    WITH expected AS (
        SELECT account_id, currency,
               CASE direction WHEN 'DEBIT' THEN 'CREDIT' ELSE 'DEBIT' END AS direction,
               amount_minor, 'POSTED'::text AS status
        FROM ledger.entries WHERE transaction_id = target.id AND status = 'POSTED'),
    actual AS (
        SELECT account_id, currency, direction, amount_minor, status
        FROM ledger.entries WHERE transaction_id = reversal.id)
    SELECT count(*) INTO mismatches
    FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;

    IF mismatches > 0 THEN
        RAISE EXCEPTION 'reversal % does not mirror the posted entries of transaction % (% differences)',
            reversal.id, target.id, mismatches
            USING ERRCODE = 'LL041';
    END IF;
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- Payouts module tables.
-- ---------------------------------------------------------------------------------------------

CREATE TABLE ledger.merchant_payout_settings (
    merchant_id               uuid        PRIMARY KEY,
    ledger_id                 uuid        NOT NULL,
    currency                  char(3)     NOT NULL,
    schedule                  text        NOT NULL,
    weekly_day                smallint,
    calendar_code             text        NOT NULL REFERENCES ledger.business_calendars (code),
    payout_lag_business_days  integer     NOT NULL DEFAULT 0,
    minimum_payout_minor      bigint      NOT NULL,
    destination_token         text        NOT NULL,
    destination_last4         text        NOT NULL,
    payouts_enabled           boolean     NOT NULL,
    wallet_hold_business_days integer     NOT NULL DEFAULT 2,
    created_by_api_key_id     uuid        NOT NULL REFERENCES ledger.api_keys (id),
    updated_by_api_key_id     uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at                timestamptz NOT NULL DEFAULT now(),
    updated_at                timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT merchant_payout_settings_merchant_fk FOREIGN KEY (merchant_id, ledger_id, currency)
        REFERENCES ledger.merchants (id, ledger_id, currency),
    CONSTRAINT merchant_payout_settings_schedule_valid CHECK (
        (schedule = 'DAILY' AND weekly_day IS NULL)
        OR (schedule = 'WEEKLY' AND weekly_day BETWEEN 1 AND 7)),
    CONSTRAINT merchant_payout_settings_lag_range CHECK (payout_lag_business_days BETWEEN 0 AND 10),
    CONSTRAINT merchant_payout_settings_hold_range CHECK (wallet_hold_business_days BETWEEN 0 AND 30),
    CONSTRAINT merchant_payout_settings_minimum_positive CHECK (minimum_payout_minor > 0),
    CONSTRAINT merchant_payout_settings_token_format CHECK (
        destination_token ~ '^dtok_[a-z0-9]{24}$'),
    CONSTRAINT merchant_payout_settings_last4_format CHECK (destination_last4 ~ '^[0-9]{4}$')
);

COMMENT ON TABLE ledger.merchant_payout_settings IS
    'Payout schedule, calendar and destination of a merchant. The destination is a synthetic'
    ' token and the last four digits; bank account and routing numbers are never stored.';
COMMENT ON COLUMN ledger.merchant_payout_settings.weekly_day IS
    'ISO day of week (1 = Monday) of a WEEKLY schedule; a holiday moves the payout to the next'
    ' business day.';
COMMENT ON COLUMN ledger.merchant_payout_settings.payout_lag_business_days IS
    'Business days from the payout date to the expected arrival at the destination.';

CREATE TABLE ledger.payout_files (
    id               uuid        PRIMARY KEY,
    ledger_id        uuid        NOT NULL REFERENCES ledger.ledgers (id),
    currency         char(3)     NOT NULL REFERENCES ledger.currencies (code),
    payout_date      date        NOT NULL,
    file_sequence    integer     NOT NULL,
    format_version   text        NOT NULL,
    payout_count     integer     NOT NULL,
    total_minor      bigint      NOT NULL,
    sha256           text        NOT NULL,
    created_by_api_key_id uuid   NOT NULL REFERENCES ledger.api_keys (id),
    created_at       timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT payout_files_natural_key UNIQUE (ledger_id, currency, payout_date, file_sequence),
    CONSTRAINT payout_files_sequence_positive CHECK (file_sequence > 0),
    CONSTRAINT payout_files_format_valid CHECK (format_version = 'LLPAYOUT-1'),
    CONSTRAINT payout_files_counts_positive CHECK (payout_count > 0 AND total_minor > 0),
    CONSTRAINT payout_files_sha256_format CHECK (sha256 ~ '^[0-9a-f]{64}$')
);

COMMENT ON TABLE ledger.payout_files IS
    'Payout instruction files. A file''s content is regenerated from its payouts byte for byte;'
    ' sha256 is the digest of the whole file.';

CREATE TABLE ledger.payouts (
    id                      uuid        PRIMARY KEY,
    ledger_id               uuid        NOT NULL,
    merchant_id             uuid        NOT NULL,
    currency                char(3)     NOT NULL,
    payout_date             date        NOT NULL,
    expected_arrival_date   date        NOT NULL,
    status                  text        NOT NULL,
    amount_minor            bigint      NOT NULL,
    item_count              integer     NOT NULL,
    destination_token       text        NOT NULL,
    destination_last4       text        NOT NULL,
    payout_transaction_id   uuid        NOT NULL,
    reversal_transaction_id uuid,
    payout_file_id          uuid        REFERENCES ledger.payout_files (id),
    return_reason           text,
    created_by_api_key_id   uuid        NOT NULL REFERENCES ledger.api_keys (id),
    outcome_by_api_key_id   uuid        REFERENCES ledger.api_keys (id),
    created_at              timestamptz NOT NULL DEFAULT now(),
    submitted_at            timestamptz,
    paid_at                 timestamptz,
    returned_at             timestamptz,
    canceled_at             timestamptz,
    CONSTRAINT payouts_merchant_fk FOREIGN KEY (merchant_id, ledger_id, currency)
        REFERENCES ledger.merchants (id, ledger_id, currency),
    CONSTRAINT payouts_transaction_key UNIQUE (payout_transaction_id),
    CONSTRAINT payouts_reversal_key UNIQUE (reversal_transaction_id),
    CONSTRAINT payouts_transaction_fk FOREIGN KEY (payout_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT payouts_reversal_fk FOREIGN KEY (reversal_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT payouts_status_valid CHECK (
        status IN ('CREATED', 'SUBMITTED', 'PAID', 'RETURNED', 'CANCELED')),
    CONSTRAINT payouts_amount_positive CHECK (amount_minor > 0 AND item_count > 0),
    CONSTRAINT payouts_arrival_not_before CHECK (expected_arrival_date >= payout_date),
    CONSTRAINT payouts_token_format CHECK (destination_token ~ '^dtok_[a-z0-9]{24}$'),
    CONSTRAINT payouts_last4_format CHECK (destination_last4 ~ '^[0-9]{4}$'),
    CONSTRAINT payouts_return_reason_valid CHECK (
        return_reason IS NULL
        OR return_reason IN ('ACCOUNT_CLOSED', 'INVALID_DESTINATION', 'DESTINATION_FROZEN',
                             'OTHER')),
    CONSTRAINT payouts_file_when_submitted CHECK (
        (payout_file_id IS NULL) = (status IN ('CREATED', 'CANCELED'))),
    CONSTRAINT payouts_reversal_when_undone CHECK (
        (reversal_transaction_id IS NULL) = (status NOT IN ('CANCELED', 'RETURNED'))),
    CONSTRAINT payouts_timestamps CHECK (
        (submitted_at IS NULL) = (status IN ('CREATED', 'CANCELED'))
        AND (paid_at IS NULL) = (status <> 'PAID')
        AND (returned_at IS NULL) = (status <> 'RETURNED')
        AND (canceled_at IS NULL) = (status <> 'CANCELED')
        AND (return_reason IS NULL) = (status <> 'RETURNED')
        AND (outcome_by_api_key_id IS NULL) = (status IN ('CREATED', 'SUBMITTED')))
);

COMMENT ON TABLE ledger.payouts IS
    'One payout of a merchant for a payout date. CREATED posts the PAYOUT transaction; CANCELED'
    ' (before submission) and RETURNED post its PAYOUT_REVERSAL and release the items; PAID posts'
    ' nothing until bank reconciliation confirms the cash.';

CREATE UNIQUE INDEX payouts_one_live_per_merchant_date
    ON ledger.payouts (merchant_id, payout_date)
    WHERE status IN ('CREATED', 'SUBMITTED', 'PAID');
CREATE INDEX payouts_ledger_idx ON ledger.payouts (ledger_id, payout_date, id);
CREATE INDEX payouts_status_idx ON ledger.payouts (status, ledger_id, currency, payout_date);
CREATE INDEX payouts_file_idx ON ledger.payouts (payout_file_id);

CREATE TABLE ledger.payout_items (
    id                    uuid        PRIMARY KEY,
    payout_id             uuid        NOT NULL REFERENCES ledger.payouts (id),
    source_transaction_id uuid        NOT NULL REFERENCES ledger.ledger_transactions (id),
    movement              text        NOT NULL,
    merchant_amount_minor bigint      NOT NULL,
    active                boolean     NOT NULL,
    created_at            timestamptz NOT NULL DEFAULT now(),
    deactivated_at        timestamptz,
    CONSTRAINT payout_items_movement_valid CHECK (movement IN ('CAPTURE', 'FEE', 'REFUND')),
    CONSTRAINT payout_items_amount_nonzero CHECK (merchant_amount_minor <> 0),
    CONSTRAINT payout_items_deactivated CHECK ((deactivated_at IS NULL) = active)
);

CREATE UNIQUE INDEX payout_items_one_active_per_source
    ON ledger.payout_items (source_transaction_id) WHERE active;
CREATE INDEX payout_items_payout_idx ON ledger.payout_items (payout_id, id);

CREATE TABLE ledger.payout_events (
    id          uuid        PRIMARY KEY,
    payout_id   uuid        NOT NULL REFERENCES ledger.payouts (id),
    ledger_id   uuid        NOT NULL REFERENCES ledger.ledgers (id),
    merchant_id uuid        NOT NULL,
    status      text        NOT NULL,
    occurred_at timestamptz NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT payout_events_status_key UNIQUE (payout_id, status),
    CONSTRAINT payout_events_status_valid CHECK (
        status IN ('CREATED', 'SUBMITTED', 'PAID', 'RETURNED', 'CANCELED'))
);

COMMENT ON TABLE ledger.payout_events IS
    'One row per payout state reached, each published through the outbox in the same transaction.';

CREATE INDEX payout_events_payout_idx ON ledger.payout_events (payout_id);

-- ---------------------------------------------------------------------------------------------
-- Guards.
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ledger.guard_merchant_payout_settings() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payout settings are retained; disable payouts instead'
            USING ERRCODE = 'LL150';
    END IF;
    IF NEW.merchant_id <> OLD.merchant_id OR NEW.ledger_id <> OLD.ledger_id
       OR NEW.currency <> OLD.currency OR NEW.created_at <> OLD.created_at
       OR NEW.created_by_api_key_id <> OLD.created_by_api_key_id THEN
        RAISE EXCEPTION 'payout settings of merchant %: identity columns are immutable',
            OLD.merchant_id USING ERRCODE = 'LL150';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER merchant_payout_settings_guard
    BEFORE UPDATE OR DELETE ON ledger.merchant_payout_settings
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_merchant_payout_settings();
CREATE TRIGGER merchant_payout_settings_no_truncate
    BEFORE TRUNCATE ON ledger.merchant_payout_settings
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE FUNCTION ledger.guard_payout() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    keep text[] := ARRAY['status', 'reversal_transaction_id', 'payout_file_id', 'return_reason',
                         'outcome_by_api_key_id', 'submitted_at', 'paid_at', 'returned_at',
                         'canceled_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payouts are retained; delete of % rejected', OLD.id USING ERRCODE = 'LL150';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'CREATED' THEN
            RAISE EXCEPTION 'a payout is created CREATED' USING ERRCODE = 'LL150';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status IN ('PAID', 'RETURNED', 'CANCELED') THEN
        RAISE EXCEPTION 'payout % is % and final', OLD.id, OLD.status USING ERRCODE = 'LL150';
    END IF;
    IF (to_jsonb(NEW) - keep) IS DISTINCT FROM (to_jsonb(OLD) - keep) THEN
        RAISE EXCEPTION 'payout %: identity columns are immutable', OLD.id USING ERRCODE = 'LL150';
    END IF;
    IF NOT ((OLD.status = 'CREATED' AND NEW.status IN ('SUBMITTED', 'CANCELED'))
            OR (OLD.status = 'SUBMITTED' AND NEW.status IN ('PAID', 'RETURNED'))) THEN
        RAISE EXCEPTION 'payout %: % -> % is not a legal transition', OLD.id, OLD.status,
            NEW.status USING ERRCODE = 'LL150';
    END IF;
    IF OLD.payout_file_id IS NOT NULL AND NEW.payout_file_id IS DISTINCT FROM OLD.payout_file_id THEN
        RAISE EXCEPTION 'payout %: the payout file is fixed once submitted', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER payouts_guard
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.payouts
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout();
CREATE TRIGGER payouts_no_truncate
    BEFORE TRUNCATE ON ledger.payouts
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- An item enters only a CREATED payout of its merchant, for a source transaction that moved the
-- merchant's payable by exactly the item's amount and is payable on the payout's date: a card
-- capture or refund once its settlement batch is CLOSED, a wallet capture, fee or refund once its
-- effective day plus the merchant's wallet hold (in business days) is on or before the payout date.
-- Items never change except active true -> false, and only when their payout is CANCELED or
-- RETURNED in the same transaction.
CREATE FUNCTION ledger.guard_payout_item() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    p      record;
    src    record;
    cfg    record;
    zone   text;
    avail  date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payout items are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF (to_jsonb(NEW) - ARRAY['active', 'deactivated_at'])
               IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['active', 'deactivated_at'])
           OR NOT (OLD.active AND NOT NEW.active) THEN
            RAISE EXCEPTION 'payout item %: only deactivation is allowed', OLD.id
                USING ERRCODE = 'LL150';
        END IF;
        SELECT status INTO p FROM ledger.payouts WHERE id = OLD.payout_id;
        IF p.status NOT IN ('CANCELED', 'RETURNED') THEN
            RAISE EXCEPTION 'payout item %: its payout is %; items are released only by a cancel or return',
                OLD.id, p.status USING ERRCODE = 'LL150';
        END IF;
        RETURN NEW;
    END IF;

    SELECT id, status, ledger_id, merchant_id, currency, payout_date INTO p
    FROM ledger.payouts WHERE id = NEW.payout_id;
    IF p.status <> 'CREATED' OR NOT NEW.active THEN
        RAISE EXCEPTION 'payout item % must enter its CREATED payout active', NEW.id
            USING ERRCODE = 'LL151';
    END IF;
    SELECT * INTO src FROM ledger.merchant_payable_movements_view v
    WHERE v.transaction_id = NEW.source_transaction_id;
    IF NOT FOUND OR src.merchant_id <> p.merchant_id OR src.ledger_id <> p.ledger_id
       OR src.currency <> p.currency OR src.merchant_amount_minor <> NEW.merchant_amount_minor
       OR src.movement <> NEW.movement THEN
        RAISE EXCEPTION 'payout item %: transaction % did not move % on the payable of merchant %',
            NEW.id, NEW.source_transaction_id, NEW.merchant_amount_minor, p.merchant_id
            USING ERRCODE = 'LL151';
    END IF;
    IF src.method = 'CARD' THEN
        IF NOT EXISTS (SELECT 1 FROM ledger.settled_items_view s
                       WHERE s.source_transaction_id = NEW.source_transaction_id) THEN
            RAISE EXCEPTION 'payout item %: card transaction % is not in a closed settlement batch',
                NEW.id, NEW.source_transaction_id USING ERRCODE = 'LL151';
        END IF;
    ELSE
        SELECT calendar_code, wallet_hold_business_days INTO cfg
        FROM ledger.merchant_payout_settings WHERE merchant_id = p.merchant_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'payout item %: merchant % has no payout settings', NEW.id, p.merchant_id
                USING ERRCODE = 'LL151';
        END IF;
        SELECT time_zone INTO zone FROM ledger.business_calendars_view WHERE code = cfg.calendar_code;
        avail := ledger.add_business_days(
            cfg.calendar_code,
            ledger.next_business_day_on_or_after(
                cfg.calendar_code, (src.effective_at AT TIME ZONE zone)::date),
            cfg.wallet_hold_business_days);
        IF avail > p.payout_date THEN
            RAISE EXCEPTION 'payout item %: wallet transaction % is payable from %, after %',
                NEW.id, NEW.source_transaction_id, avail, p.payout_date USING ERRCODE = 'LL151';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER payout_items_guard
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.payout_items
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_item();
CREATE TRIGGER payout_items_no_truncate
    BEFORE TRUNCATE ON ledger.payout_items
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE FUNCTION ledger.guard_payout_record() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION '% rows are immutable; % rejected', TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'LL150';
END;
$$;

CREATE TRIGGER payout_files_immutable
    BEFORE UPDATE OR DELETE ON ledger.payout_files
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_record();
CREATE TRIGGER payout_files_no_truncate
    BEFORE TRUNCATE ON ledger.payout_files
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER payout_events_immutable
    BEFORE UPDATE OR DELETE ON ledger.payout_events
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_record();
CREATE TRIGGER payout_events_no_truncate
    BEFORE TRUNCATE ON ledger.payout_events
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- ---------------------------------------------------------------------------------------------
-- Deferred consistency checks.
-- ---------------------------------------------------------------------------------------------

-- At commit a payout agrees with its items, its postings, its file and its events:
--   amount and item count equal the sum and count of its items (all of them were active when the
--   payout was created), and its items are active exactly while it is not CANCELED or RETURNED;
--   its PAYOUT transaction is POSTED and debits the merchant payable and credits the ledger's
--   payouts-in-transit account by the amount, nothing else;
--   a CANCELED or RETURNED payout's PAYOUT_REVERSAL is POSTED and mirrors that transaction;
--   a submitted payout's file has the payout's ledger, currency and date;
--   every state the payout has reached has its payout event.
CREATE FUNCTION ledger.check_payout(p_payout_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    p          record;
    payable    uuid;
    transit    uuid;
    sums       record;
    txn        record;
    f          record;
    mismatches bigint;
BEGIN
    SELECT * INTO p FROM ledger.payouts WHERE id = p_payout_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT count(*) AS n, coalesce(sum(merchant_amount_minor), 0) AS total,
           count(*) FILTER (WHERE active) AS active_n
    INTO sums FROM ledger.payout_items WHERE payout_id = p.id;
    IF sums.n <> p.item_count OR sums.total <> p.amount_minor THEN
        RAISE EXCEPTION 'payout %: amount % over % items, but its items sum to % over %',
            p.id, p.amount_minor, p.item_count, sums.total, sums.n USING ERRCODE = 'LL152';
    END IF;
    IF (p.status IN ('CANCELED', 'RETURNED') AND sums.active_n <> 0)
       OR (p.status NOT IN ('CANCELED', 'RETURNED') AND sums.active_n <> sums.n) THEN
        RAISE EXCEPTION 'payout % is % with % of % items active', p.id, p.status, sums.active_n,
            sums.n USING ERRCODE = 'LL152';
    END IF;

    SELECT payable_account_id INTO payable FROM ledger.merchants_view WHERE merchant_id = p.merchant_id;
    SELECT account_id INTO transit FROM ledger.account_balances_view
    WHERE ledger_id = p.ledger_id AND currency = p.currency AND system_role = 'PAYOUTS_IN_TRANSIT';

    SELECT DISTINCT kind, transaction_status INTO txn FROM ledger.transaction_entries_view
    WHERE transaction_id = p.payout_transaction_id;
    IF txn.kind IS DISTINCT FROM 'PAYOUT' OR txn.transaction_status IS DISTINCT FROM 'POSTED' THEN
        RAISE EXCEPTION 'payout %: transaction % is not a POSTED PAYOUT', p.id,
            p.payout_transaction_id USING ERRCODE = 'LL152';
    END IF;
    WITH expected (account_id, currency, direction, amount_minor, entry_status) AS (
        VALUES (payable, p.currency::char(3), 'DEBIT'::text, p.amount_minor, 'POSTED'::text),
               (transit, p.currency::char(3), 'CREDIT'::text, p.amount_minor, 'POSTED'::text)),
    actual AS (
        SELECT account_id, currency, direction, amount_minor, entry_status
        FROM ledger.transaction_entries_view WHERE transaction_id = p.payout_transaction_id)
    SELECT count(*) INTO mismatches
    FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
    IF mismatches > 0 THEN
        RAISE EXCEPTION 'payout %: transaction % does not move % from the merchant payable to'
            ' payouts in transit', p.id, p.payout_transaction_id, p.amount_minor
            USING ERRCODE = 'LL152';
    END IF;

    IF p.reversal_transaction_id IS NOT NULL THEN
        SELECT DISTINCT kind, transaction_status INTO txn FROM ledger.transaction_entries_view
        WHERE transaction_id = p.reversal_transaction_id;
        IF txn.kind IS DISTINCT FROM 'PAYOUT_REVERSAL'
           OR txn.transaction_status IS DISTINCT FROM 'POSTED' THEN
            RAISE EXCEPTION 'payout %: transaction % is not a POSTED PAYOUT_REVERSAL', p.id,
                p.reversal_transaction_id USING ERRCODE = 'LL152';
        END IF;
        WITH expected AS (
            SELECT account_id, currency,
                   CASE direction WHEN 'DEBIT' THEN 'CREDIT' ELSE 'DEBIT' END AS direction,
                   amount_minor, entry_status
            FROM ledger.transaction_entries_view WHERE transaction_id = p.payout_transaction_id),
        actual AS (
            SELECT account_id, currency, direction, amount_minor, entry_status
            FROM ledger.transaction_entries_view WHERE transaction_id = p.reversal_transaction_id)
        SELECT count(*) INTO mismatches
        FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
              UNION ALL
              (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
        IF mismatches > 0 THEN
            RAISE EXCEPTION 'payout %: transaction % does not mirror transaction %', p.id,
                p.reversal_transaction_id, p.payout_transaction_id USING ERRCODE = 'LL152';
        END IF;
    END IF;

    IF p.payout_file_id IS NOT NULL THEN
        SELECT ledger_id, currency, payout_date INTO f FROM ledger.payout_files
        WHERE id = p.payout_file_id;
        IF f.ledger_id <> p.ledger_id OR f.currency <> p.currency OR f.payout_date <> p.payout_date THEN
            RAISE EXCEPTION 'payout %: file % is for another ledger, currency or date', p.id,
                p.payout_file_id USING ERRCODE = 'LL152';
        END IF;
    END IF;

    IF EXISTS (
        SELECT s FROM unnest(CASE p.status
                WHEN 'CREATED' THEN ARRAY['CREATED']
                WHEN 'SUBMITTED' THEN ARRAY['CREATED', 'SUBMITTED']
                WHEN 'PAID' THEN ARRAY['CREATED', 'SUBMITTED', 'PAID']
                WHEN 'RETURNED' THEN ARRAY['CREATED', 'SUBMITTED', 'RETURNED']
                ELSE ARRAY['CREATED', 'CANCELED'] END) AS s
        WHERE NOT EXISTS (SELECT 1 FROM ledger.payout_events e
                          WHERE e.payout_id = p.id AND e.status = s)) THEN
        RAISE EXCEPTION 'payout % is % without an event for every state it reached', p.id,
            p.status USING ERRCODE = 'LL152';
    END IF;
END;
$$;

CREATE FUNCTION ledger.check_payout_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_TABLE_NAME = 'payouts' THEN
        PERFORM ledger.check_payout(NEW.id);
    ELSE
        PERFORM ledger.check_payout(NEW.payout_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER payouts_consistent
    AFTER INSERT OR UPDATE ON ledger.payouts
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_row();
CREATE CONSTRAINT TRIGGER payout_items_consistent
    AFTER INSERT OR UPDATE ON ledger.payout_items
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_row();
CREATE CONSTRAINT TRIGGER payout_events_consistent
    AFTER INSERT ON ledger.payout_events
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_row();

-- A payout never leaves its merchant's payable with a negative available balance: checked at the
-- commit of the creating transaction, whose PAYOUT posting holds the balance row locked.
CREATE FUNCTION ledger.check_payout_funded() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    available bigint;
BEGIN
    SELECT b.available_minor INTO available
    FROM ledger.merchants_view m
    JOIN ledger.account_balances_view b ON b.account_id = m.payable_account_id
    WHERE m.merchant_id = NEW.merchant_id;
    IF available < 0 THEN
        RAISE EXCEPTION 'payout % would leave the payable of merchant % at %', NEW.id,
            NEW.merchant_id, available USING ERRCODE = 'LL155';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER payouts_funded
    AFTER INSERT ON ledger.payouts
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_funded();

-- A PAYOUT or PAYOUT_REVERSAL transaction exists only together with the payout that records it.
CREATE FUNCTION ledger.check_payout_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    payout_id uuid;
    owners    bigint;
BEGIN
    SELECT count(*), min(id::text)::uuid INTO owners, payout_id FROM ledger.payouts
    WHERE payout_transaction_id = p_transaction_id OR reversal_transaction_id = p_transaction_id;
    IF owners <> 1 THEN
        RAISE EXCEPTION 'payout transaction % belongs to % payouts', p_transaction_id, owners
            USING ERRCODE = 'LL153';
    END IF;
    PERFORM ledger.check_payout(payout_id);
END;
$$;

CREATE FUNCTION ledger.check_payout_transaction_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_payout_transaction(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_transactions_payout_recorded
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind IN ('PAYOUT', 'PAYOUT_REVERSAL'))
    EXECUTE FUNCTION ledger.check_payout_transaction_row();

CREATE OR REPLACE FUNCTION ledger.check_payment_entry() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    txn_kind text;
BEGIN
    SELECT kind INTO txn_kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id;
    IF txn_kind IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND') THEN
        PERFORM ledger.check_payment_transaction(NEW.transaction_id);
    ELSIF txn_kind = 'SETTLEMENT' THEN
        PERFORM ledger.check_settlement_transaction(NEW.transaction_id);
    ELSIF txn_kind IN ('PAYOUT', 'PAYOUT_REVERSAL') THEN
        PERFORM ledger.check_payout_transaction(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

-- A payout file's count and total equal its member payouts.
CREATE FUNCTION ledger.check_payout_file(p_file_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    f    record;
    sums record;
BEGIN
    SELECT * INTO f FROM ledger.payout_files WHERE id = p_file_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT count(*) AS n, coalesce(sum(amount_minor), 0) AS total INTO sums
    FROM ledger.payouts WHERE payout_file_id = f.id;
    IF sums.n <> f.payout_count OR sums.total <> f.total_minor THEN
        RAISE EXCEPTION 'payout file %: % payouts totalling %, but its payouts are % totalling %',
            f.id, f.payout_count, f.total_minor, sums.n, sums.total USING ERRCODE = 'LL154';
    END IF;
END;
$$;

CREATE FUNCTION ledger.check_payout_file_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_TABLE_NAME = 'payout_files' THEN
        PERFORM ledger.check_payout_file(NEW.id);
    ELSIF NEW.payout_file_id IS NOT NULL THEN
        PERFORM ledger.check_payout_file(NEW.payout_file_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER payout_files_consistent
    AFTER INSERT ON ledger.payout_files
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_file_row();
CREATE CONSTRAINT TRIGGER payouts_file_consistent
    AFTER UPDATE OF payout_file_id ON ledger.payouts
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_file_row();

-- ---------------------------------------------------------------------------------------------
-- Events: every payout state is published through the outbox in the transaction that reaches it.
-- ---------------------------------------------------------------------------------------------

ALTER TABLE ledger.outbox_events
    DROP CONSTRAINT outbox_events_kind,
    ADD CONSTRAINT outbox_events_kind CHECK (
        (aggregate_type, source_table, topic, event_type) IN (
            ('LEDGER_TRANSACTION', 'ledger_transactions', 'ledgerline.ledger.transactions',
                'LedgerTransactionPosted'),
            ('PAYMENT', 'payment_events', 'ledgerline.payments', 'PaymentStatusChanged'),
            ('PAYMENT', 'payment_events', 'ledgerline.payments', 'RefundStatusChanged'),
            ('FX_CONVERSION', 'fx_conversions', 'ledgerline.fx', 'FxConversionExecuted'),
            ('ACCOUNTING_PERIOD', 'accounting_periods', 'ledgerline.periods',
                'AccountingPeriodClosed'),
            ('SETTLEMENT_BATCH', 'settlement_batches', 'ledgerline.settlement',
                'SettlementBatchClosed'),
            ('PAYOUT', 'payout_events', 'ledgerline.payouts', 'PayoutCreated'),
            ('PAYOUT', 'payout_events', 'ledgerline.payouts', 'PayoutSubmitted'),
            ('PAYOUT', 'payout_events', 'ledgerline.payouts', 'PayoutPaid'),
            ('PAYOUT', 'payout_events', 'ledgerline.payouts', 'PayoutReturned'),
            ('PAYOUT', 'payout_events', 'ledgerline.payouts', 'PayoutCanceled')));

CREATE OR REPLACE FUNCTION ledger.require_outbox_event() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    source     text := TG_ARGV[0];
    aggregate  uuid;
    ledger     uuid := NEW.ledger_id;
BEGIN
    IF source = 'payment_events' THEN
        aggregate := NEW.payment_id;
    ELSIF source = 'payout_events' THEN
        aggregate := NEW.payout_id;
    ELSE
        aggregate := NEW.id;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM ledger.outbox_events o
        WHERE o.source_table = source AND o.source_id = NEW.id
          AND o.aggregate_id = aggregate AND o.ledger_id = ledger) THEN
        RAISE EXCEPTION '% row % has no outbox event', source, NEW.id USING ERRCODE = 'LL123';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER payout_events_outbox_complete
    AFTER INSERT ON ledger.payout_events
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('payout_events');

CREATE OR REPLACE FUNCTION ledger.require_outbox_source() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    found boolean;
BEGIN
    found := CASE NEW.source_table
        WHEN 'ledger_transactions' THEN EXISTS (
            SELECT 1 FROM ledger.ledger_transactions t
            WHERE t.id = NEW.source_id AND t.id = NEW.aggregate_id
              AND t.ledger_id = NEW.ledger_id AND t.status = 'POSTED')
        WHEN 'payment_events' THEN EXISTS (
            SELECT 1 FROM ledger.payment_events e
            WHERE e.id = NEW.source_id AND e.payment_id = NEW.aggregate_id
              AND e.ledger_id = NEW.ledger_id)
        WHEN 'fx_conversions' THEN EXISTS (
            SELECT 1 FROM ledger.fx_conversions c
            WHERE c.id = NEW.source_id AND c.id = NEW.aggregate_id AND c.ledger_id = NEW.ledger_id)
        WHEN 'accounting_periods' THEN EXISTS (
            SELECT 1 FROM ledger.accounting_periods p
            WHERE p.id = NEW.source_id AND p.id = NEW.aggregate_id
              AND p.ledger_id = NEW.ledger_id AND p.status = 'CLOSED')
        WHEN 'settlement_batches' THEN EXISTS (
            SELECT 1 FROM ledger.settlement_batches s
            WHERE s.id = NEW.source_id AND s.id = NEW.aggregate_id
              AND s.ledger_id = NEW.ledger_id AND s.status = 'CLOSED')
        WHEN 'payout_events' THEN EXISTS (
            SELECT 1 FROM ledger.payout_events e
            WHERE e.id = NEW.source_id AND e.payout_id = NEW.aggregate_id
              AND e.ledger_id = NEW.ledger_id)
        ELSE false
    END;
    IF NOT found THEN
        RAISE EXCEPTION 'outbox event % describes no % row %', NEW.id, NEW.source_table,
            NEW.source_id USING ERRCODE = 'LL124';
    END IF;
    RETURN NULL;
END;
$$;

-- Merchants can subscribe their webhook endpoints to payout events.
CREATE OR REPLACE FUNCTION ledger.webhook_event_types() RETURNS text[]
    LANGUAGE sql IMMUTABLE AS
$$
SELECT ARRAY['payment.authorized', 'payment.captured', 'payment.canceled', 'payment.declined',
             'payment.failed', 'payment.expired', 'payment.refunded',
             'payment.partially_refunded', 'refund.succeeded', 'refund.failed', 'webhook.ping',
             'payout.created', 'payout.paid', 'payout.returned', 'payout.canceled']
$$;

-- ---------------------------------------------------------------------------------------------
-- Privileges.
-- ---------------------------------------------------------------------------------------------

REVOKE ALL ON FUNCTION ledger.guard_merchant_payout_settings(), ledger.guard_payout(),
    ledger.guard_payout_item(), ledger.guard_payout_record(), ledger.check_payout_row(),
    ledger.check_payout_funded(), ledger.check_payout_transaction_row(),
    ledger.check_payout_file_row() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ledger.check_payout(uuid), ledger.check_payout_transaction(uuid),
    ledger.check_payout_file(uuid) TO ledgerline_app;

-- Default privileges grant INSERT on every new relation, views included, and a view over one table
-- is automatically updatable: the published views are made read-only explicitly.
REVOKE ALL ON ledger.transaction_entries_view, ledger.account_balances_view,
    ledger.merchants_view, ledger.merchant_payable_movements_view, ledger.settled_items_view,
    ledger.business_calendars_view, ledger.calendar_holidays_view FROM ledgerline_app;
GRANT SELECT ON ledger.transaction_entries_view, ledger.account_balances_view,
    ledger.merchants_view, ledger.merchant_payable_movements_view, ledger.settled_items_view,
    ledger.business_calendars_view, ledger.calendar_holidays_view TO ledgerline_app;

REVOKE ALL ON ledger.merchant_payout_settings, ledger.payouts, ledger.payout_items,
    ledger.payout_files, ledger.payout_events FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.merchant_payout_settings, ledger.payouts, ledger.payout_items,
    ledger.payout_files, ledger.payout_events TO ledgerline_app;
GRANT UPDATE (schedule, weekly_day, calendar_code, payout_lag_business_days, minimum_payout_minor,
              destination_token, destination_last4, payouts_enabled, wallet_hold_business_days,
              updated_by_api_key_id, updated_at)
    ON ledger.merchant_payout_settings TO ledgerline_app;
GRANT UPDATE (status, reversal_transaction_id, payout_file_id, return_reason, outcome_by_api_key_id,
              submitted_at, paid_at, returned_at, canceled_at)
    ON ledger.payouts TO ledgerline_app;
GRANT UPDATE (active, deactivated_at) ON ledger.payout_items TO ledgerline_app;
