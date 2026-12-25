-- Card settlement. Each processor integration settles per currency on a business-day calendar: an
-- item captured or refunded before the cutoff on a business day is settled the given number of
-- business days later, and the processor withholds its fee per item from a schedule. Settlement
-- batches collect the items of one integration, ledger, currency and settlement date; closing a
-- batch freezes its totals and posts one SETTLEMENT transaction that moves the settled gross from
-- the processor receivable to settlement clearing, less the processor fee, which is expensed.
-- Bank cash is not posted here: it waits for the bank statement to be reconciled.
--
-- The Spring Batch job repository that runs the settlement jobs lives in schema batch, created
-- here rather than by Spring Batch itself, so the runtime role gets only the privileges the
-- repository uses.
--
-- Error codes:
--   LL140 calendar, holiday, settlement terms or fee schedule change rejected
--   LL141 settlement batch insert, transition or change rejected
--   LL142 settlement item rejected (batch not open, source not eligible, amounts inconsistent,
--         update or delete)
--   LL143 closed settlement batch inconsistent with its items or its SETTLEMENT transaction
--   LL144 SETTLEMENT transaction without a closed batch recording it

-- Spring Batch job repository (the PostgreSQL schema shipped with Spring Batch 6.0, in schema batch).
CREATE SCHEMA batch AUTHORIZATION ledgerline_owner;
REVOKE ALL ON SCHEMA batch FROM PUBLIC;
GRANT USAGE ON SCHEMA batch TO ledgerline_app;

CREATE TABLE batch.BATCH_JOB_INSTANCE (
    JOB_INSTANCE_ID BIGINT NOT NULL PRIMARY KEY,
    VERSION BIGINT,
    JOB_NAME VARCHAR(100) NOT NULL,
    JOB_KEY VARCHAR(32) NOT NULL,
    CONSTRAINT JOB_INST_UN UNIQUE (JOB_NAME, JOB_KEY)
);

CREATE TABLE batch.BATCH_JOB_EXECUTION (
    JOB_EXECUTION_ID BIGINT NOT NULL PRIMARY KEY,
    VERSION BIGINT,
    JOB_INSTANCE_ID BIGINT NOT NULL,
    CREATE_TIME TIMESTAMP NOT NULL,
    START_TIME TIMESTAMP DEFAULT NULL,
    END_TIME TIMESTAMP DEFAULT NULL,
    STATUS VARCHAR(10),
    EXIT_CODE VARCHAR(2500),
    EXIT_MESSAGE VARCHAR(2500),
    LAST_UPDATED TIMESTAMP,
    CONSTRAINT JOB_INST_EXEC_FK FOREIGN KEY (JOB_INSTANCE_ID)
        REFERENCES batch.BATCH_JOB_INSTANCE (JOB_INSTANCE_ID)
);

CREATE TABLE batch.BATCH_JOB_EXECUTION_PARAMS (
    JOB_EXECUTION_ID BIGINT NOT NULL,
    PARAMETER_NAME VARCHAR(100) NOT NULL,
    PARAMETER_TYPE VARCHAR(100) NOT NULL,
    PARAMETER_VALUE VARCHAR(2500),
    IDENTIFYING CHAR(1) NOT NULL,
    CONSTRAINT JOB_EXEC_PARAMS_FK FOREIGN KEY (JOB_EXECUTION_ID)
        REFERENCES batch.BATCH_JOB_EXECUTION (JOB_EXECUTION_ID)
);

CREATE TABLE batch.BATCH_STEP_EXECUTION (
    STEP_EXECUTION_ID BIGINT NOT NULL PRIMARY KEY,
    VERSION BIGINT NOT NULL,
    STEP_NAME VARCHAR(100) NOT NULL,
    JOB_EXECUTION_ID BIGINT NOT NULL,
    CREATE_TIME TIMESTAMP NOT NULL,
    START_TIME TIMESTAMP DEFAULT NULL,
    END_TIME TIMESTAMP DEFAULT NULL,
    STATUS VARCHAR(10),
    COMMIT_COUNT BIGINT,
    READ_COUNT BIGINT,
    FILTER_COUNT BIGINT,
    WRITE_COUNT BIGINT,
    READ_SKIP_COUNT BIGINT,
    WRITE_SKIP_COUNT BIGINT,
    PROCESS_SKIP_COUNT BIGINT,
    ROLLBACK_COUNT BIGINT,
    EXIT_CODE VARCHAR(2500),
    EXIT_MESSAGE VARCHAR(2500),
    LAST_UPDATED TIMESTAMP,
    CONSTRAINT JOB_EXEC_STEP_FK FOREIGN KEY (JOB_EXECUTION_ID)
        REFERENCES batch.BATCH_JOB_EXECUTION (JOB_EXECUTION_ID)
);

CREATE TABLE batch.BATCH_STEP_EXECUTION_CONTEXT (
    STEP_EXECUTION_ID BIGINT NOT NULL PRIMARY KEY,
    SHORT_CONTEXT VARCHAR(2500) NOT NULL,
    SERIALIZED_CONTEXT TEXT,
    CONSTRAINT STEP_EXEC_CTX_FK FOREIGN KEY (STEP_EXECUTION_ID)
        REFERENCES batch.BATCH_STEP_EXECUTION (STEP_EXECUTION_ID)
);

CREATE TABLE batch.BATCH_JOB_EXECUTION_CONTEXT (
    JOB_EXECUTION_ID BIGINT NOT NULL PRIMARY KEY,
    SHORT_CONTEXT VARCHAR(2500) NOT NULL,
    SERIALIZED_CONTEXT TEXT,
    CONSTRAINT JOB_EXEC_CTX_FK FOREIGN KEY (JOB_EXECUTION_ID)
        REFERENCES batch.BATCH_JOB_EXECUTION (JOB_EXECUTION_ID)
);

CREATE SEQUENCE batch.BATCH_STEP_EXECUTION_SEQ MAXVALUE 9223372036854775807 NO CYCLE;
CREATE SEQUENCE batch.BATCH_JOB_EXECUTION_SEQ MAXVALUE 9223372036854775807 NO CYCLE;
CREATE SEQUENCE batch.BATCH_JOB_INSTANCE_SEQ MAXVALUE 9223372036854775807 NO CYCLE;

-- The job repository inserts instances and parameters, and inserts then updates executions, step
-- executions and their contexts. It never deletes in normal operation.
GRANT SELECT, INSERT ON batch.BATCH_JOB_INSTANCE, batch.BATCH_JOB_EXECUTION_PARAMS TO ledgerline_app;
GRANT SELECT, INSERT, UPDATE ON batch.BATCH_JOB_EXECUTION, batch.BATCH_STEP_EXECUTION,
    batch.BATCH_STEP_EXECUTION_CONTEXT, batch.BATCH_JOB_EXECUTION_CONTEXT TO ledgerline_app;
GRANT USAGE ON SEQUENCE batch.BATCH_STEP_EXECUTION_SEQ, batch.BATCH_JOB_EXECUTION_SEQ,
    batch.BATCH_JOB_INSTANCE_SEQ TO ledgerline_app;

-- Business calendars: a time zone and holidays. Weekends (Saturday, Sunday) are never business days.
CREATE TABLE ledger.business_calendars (
    code                  text        PRIMARY KEY,
    time_zone             text        NOT NULL,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT business_calendars_code_format CHECK (code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'),
    CONSTRAINT business_calendars_time_zone_length CHECK (length(time_zone) BETWEEN 1 AND 64)
);

CREATE TABLE ledger.calendar_holidays (
    calendar_code         text        NOT NULL REFERENCES ledger.business_calendars (code),
    holiday_date          date        NOT NULL,
    name                  text        NOT NULL,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT calendar_holidays_pkey PRIMARY KEY (calendar_code, holiday_date),
    CONSTRAINT calendar_holidays_name_valid CHECK (length(btrim(name)) BETWEEN 1 AND 200)
);

COMMENT ON TABLE ledger.calendar_holidays IS
    'Non-business days besides weekends. Holidays may be added or removed; a change affects'
    ' settlement dates computed afterwards, never the settlement date of an existing batch.';

-- Settlement terms per integration and currency: the calendar, the local cutoff time and the lag.
CREATE TABLE ledger.settlement_terms (
    integration_id               uuid        NOT NULL REFERENCES ledger.processor_integrations (id),
    currency                     char(3)     NOT NULL REFERENCES ledger.currencies (code),
    calendar_code                text        NOT NULL REFERENCES ledger.business_calendars (code),
    cutoff_local_time            time        NOT NULL,
    settlement_lag_business_days smallint    NOT NULL,
    created_by_api_key_id        uuid        NOT NULL REFERENCES ledger.api_keys (id),
    updated_by_api_key_id        uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at                   timestamptz NOT NULL DEFAULT now(),
    updated_at                   timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT settlement_terms_pkey PRIMARY KEY (integration_id, currency),
    CONSTRAINT settlement_terms_cutoff_minutes CHECK (extract(second FROM cutoff_local_time) = 0),
    CONSTRAINT settlement_terms_lag_range CHECK (settlement_lag_business_days BETWEEN 0 AND 30)
);

-- Processor fee schedules per integration and currency. NONE: refunds carry no processor fee and
-- the fee of the refunded capture is not returned. CHARGE: a refund is charged the same schedule.
CREATE TABLE ledger.processor_fee_schedules (
    integration_id        uuid        NOT NULL REFERENCES ledger.processor_integrations (id),
    currency              char(3)     NOT NULL REFERENCES ledger.currencies (code),
    fee_bps               integer     NOT NULL,
    fee_fixed_minor       bigint      NOT NULL,
    refund_fee_policy     text        NOT NULL,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    updated_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT processor_fee_schedules_pkey PRIMARY KEY (integration_id, currency),
    CONSTRAINT processor_fee_schedules_bps_range CHECK (fee_bps BETWEEN 0 AND 10000),
    CONSTRAINT processor_fee_schedules_fixed_non_negative CHECK (fee_fixed_minor >= 0),
    CONSTRAINT processor_fee_schedules_refund_policy_valid CHECK (
        refund_fee_policy IN ('NONE', 'CHARGE'))
);

COMMENT ON TABLE ledger.processor_fee_schedules IS
    'The fee a processor withholds per settled item. Each item stores the fee computed when it was'
    ' assigned to a batch, so a schedule change affects only items assigned afterwards.';

CREATE FUNCTION ledger.guard_settlement_reference() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    mutable text[];
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF TG_TABLE_NAME = 'business_calendars'
           AND NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = NEW.time_zone) THEN
            RAISE EXCEPTION 'unknown time zone %', NEW.time_zone USING ERRCODE = 'LL140';
        END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'DELETE' THEN
        IF TG_TABLE_NAME = 'calendar_holidays' THEN
            RETURN OLD;
        END IF;
        RAISE EXCEPTION '% rows are retained; delete rejected', TG_TABLE_NAME USING ERRCODE = 'LL140';
    END IF;
    mutable := CASE TG_TABLE_NAME
        WHEN 'settlement_terms' THEN ARRAY['calendar_code', 'cutoff_local_time',
            'settlement_lag_business_days', 'updated_by_api_key_id', 'updated_at']
        WHEN 'processor_fee_schedules' THEN ARRAY['fee_bps', 'fee_fixed_minor', 'refund_fee_policy',
            'updated_by_api_key_id', 'updated_at']
        ELSE ARRAY[]::text[]
    END;
    IF (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION '% row: only % may change', TG_TABLE_NAME, mutable USING ERRCODE = 'LL140';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER business_calendars_guard
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.business_calendars
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();
CREATE TRIGGER calendar_holidays_guard
    BEFORE UPDATE OR DELETE ON ledger.calendar_holidays
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();
CREATE TRIGGER settlement_terms_guard
    BEFORE UPDATE OR DELETE ON ledger.settlement_terms
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();
CREATE TRIGGER processor_fee_schedules_guard
    BEFORE UPDATE OR DELETE ON ledger.processor_fee_schedules
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();

CREATE TRIGGER business_calendars_no_truncate
    BEFORE TRUNCATE ON ledger.business_calendars
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER calendar_holidays_no_truncate
    BEFORE TRUNCATE ON ledger.calendar_holidays
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER settlement_terms_no_truncate
    BEFORE TRUNCATE ON ledger.settlement_terms
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER processor_fee_schedules_no_truncate
    BEFORE TRUNCATE ON ledger.processor_fee_schedules
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Settlement clearing and processor fee expense accounts are identified by system role.
ALTER TABLE ledger.accounts
    DROP CONSTRAINT accounts_system_role_valid,
    ADD CONSTRAINT accounts_system_role_valid CHECK (
        system_role IN ('FX_POSITION', 'FEE_REVENUE', 'SETTLEMENT_CLEARING', 'PROCESSOR_FEE_EXPENSE')),
    ADD CONSTRAINT accounts_settlement_clearing_kind CHECK (
        system_role IS DISTINCT FROM 'SETTLEMENT_CLEARING'
        OR (type = 'ASSET' AND normal_balance = 'DEBIT' AND allow_negative)),
    ADD CONSTRAINT accounts_processor_fee_expense_kind CHECK (
        system_role IS DISTINCT FROM 'PROCESSOR_FEE_EXPENSE'
        OR (type = 'EXPENSE' AND normal_balance = 'DEBIT'));

ALTER TABLE ledger.accounts DISABLE TRIGGER accounts_system_role_immutable;
UPDATE ledger.accounts
SET system_role = 'SETTLEMENT_CLEARING'
WHERE code = 'SETTLEMENT_CLEARING' AND type = 'ASSET' AND normal_balance = 'DEBIT'
  AND allow_negative AND system_role IS NULL;
ALTER TABLE ledger.accounts ENABLE TRIGGER accounts_system_role_immutable;

-- Existing ledgers get a processor fee expense account beside their settlement clearing account.
WITH clearing AS (
    SELECT a.ledger_id, a.currency, gen_random_uuid() AS id
    FROM ledger.accounts a
    WHERE a.system_role = 'SETTLEMENT_CLEARING'
      AND NOT EXISTS (SELECT 1 FROM ledger.accounts x
                      WHERE x.ledger_id = a.ledger_id
                        AND (x.code = 'PROCESSOR_FEE_EXPENSE'
                             OR (x.currency = a.currency AND x.system_role = 'PROCESSOR_FEE_EXPENSE')))),
inserted AS (
    INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency,
                                 allow_negative, system_role)
    SELECT id, ledger_id, 'PROCESSOR_FEE_EXPENSE', 'Processor fee expense', 'EXPENSE', 'DEBIT',
           currency, true, 'PROCESSOR_FEE_EXPENSE'
    FROM clearing
    RETURNING id, normal_balance, allow_negative)
INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)
SELECT id, normal_balance, allow_negative FROM inserted;

-- SETTLEMENT: a closed settlement batch (processor receivable to settlement clearing and fee expense).
ALTER TABLE ledger.ledger_transactions
    DROP CONSTRAINT ledger_transactions_kind_valid,
    ADD CONSTRAINT ledger_transactions_kind_valid CHECK (
        kind IN ('STANDARD', 'HOLD_AUTHORIZATION', 'HOLD_CAPTURE', 'REVERSAL', 'ADJUSTMENT',
                 'FX_CONVERSION', 'PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND', 'SETTLEMENT'));

-- A settlement is corrected through reconciliation, never by reversing its transaction, which
-- would leave the batch claiming money the receivable no longer shows as settled.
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

    IF target.status <> 'POSTED' OR target.kind IN ('REVERSAL', 'SETTLEMENT')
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

CREATE TABLE ledger.settlement_batches (
    id                        uuid        PRIMARY KEY,
    integration_id            uuid        NOT NULL REFERENCES ledger.processor_integrations (id),
    ledger_id                 uuid        NOT NULL REFERENCES ledger.ledgers (id),
    processor_id              uuid        NOT NULL,
    currency                  char(3)     NOT NULL,
    settlement_date           date        NOT NULL,
    status                    text        NOT NULL,
    gross_minor               bigint,
    fee_minor                 bigint,
    net_minor                 bigint,
    item_count                integer,
    settlement_transaction_id uuid,
    closed_by_api_key_id      uuid        REFERENCES ledger.api_keys (id),
    created_at                timestamptz NOT NULL DEFAULT now(),
    closed_at                 timestamptz,
    CONSTRAINT settlement_batches_natural_key
        UNIQUE (integration_id, ledger_id, currency, settlement_date),
    CONSTRAINT settlement_batches_transaction_key UNIQUE (settlement_transaction_id),
    CONSTRAINT settlement_batches_processor_fk FOREIGN KEY (processor_id, ledger_id, currency)
        REFERENCES ledger.processors (id, ledger_id, currency),
    CONSTRAINT settlement_batches_transaction_fk FOREIGN KEY (settlement_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT settlement_batches_status_valid CHECK (status IN ('OPEN', 'CLOSING', 'CLOSED')),
    CONSTRAINT settlement_batches_totals_when_closed CHECK (
        (status = 'CLOSED') = (gross_minor IS NOT NULL AND fee_minor IS NOT NULL
                               AND net_minor IS NOT NULL AND item_count IS NOT NULL
                               AND closed_at IS NOT NULL AND closed_by_api_key_id IS NOT NULL)),
    CONSTRAINT settlement_batches_totals_valid CHECK (
        status <> 'CLOSED'
        OR (fee_minor >= 0 AND item_count >= 0 AND net_minor = gross_minor - fee_minor)),
    CONSTRAINT settlement_batches_transaction_when_moved CHECK (
        status <> 'CLOSED'
        OR (settlement_transaction_id IS NULL) = (gross_minor = 0 AND fee_minor = 0)),
    CONSTRAINT settlement_batches_transaction_only_closed CHECK (
        settlement_transaction_id IS NULL OR status = 'CLOSED')
);

COMMENT ON TABLE ledger.settlement_batches IS
    'One per integration, ledger, currency and settlement date. OPEN takes items; CLOSING and'
    ' CLOSED exist only inside and after the closing transaction, which freezes the totals and'
    ' posts the SETTLEMENT transaction. A closed batch with no movement has no transaction.';

CREATE INDEX settlement_batches_ledger_idx
    ON ledger.settlement_batches (ledger_id, settlement_date, id);

CREATE TABLE ledger.settlement_items (
    id                      uuid        PRIMARY KEY,
    batch_id                uuid        NOT NULL REFERENCES ledger.settlement_batches (id),
    payment_id              uuid        REFERENCES ledger.payment_intents (id),
    refund_id               uuid        REFERENCES ledger.payment_refunds (id),
    source_transaction_id   uuid        NOT NULL REFERENCES ledger.ledger_transactions (id),
    kind                    text        NOT NULL,
    gross_minor             bigint      NOT NULL,
    processor_fee_minor     bigint      NOT NULL,
    net_minor               bigint      NOT NULL,
    captured_or_refunded_at timestamptz NOT NULL,
    late                    boolean     NOT NULL,
    created_at              timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT settlement_items_source_key UNIQUE (source_transaction_id),
    CONSTRAINT settlement_items_kind_valid CHECK (kind IN ('CAPTURE', 'REFUND')),
    CONSTRAINT settlement_items_one_source CHECK (
        (kind = 'CAPTURE' AND payment_id IS NOT NULL AND refund_id IS NULL)
        OR (kind = 'REFUND' AND refund_id IS NOT NULL AND payment_id IS NULL)),
    CONSTRAINT settlement_items_gross_sign CHECK (
        CASE kind WHEN 'CAPTURE' THEN gross_minor > 0 ELSE gross_minor < 0 END),
    CONSTRAINT settlement_items_fee_range CHECK (
        processor_fee_minor >= 0 AND processor_fee_minor <= abs(gross_minor)),
    CONSTRAINT settlement_items_net CHECK (net_minor = gross_minor - processor_fee_minor)
);

COMMENT ON COLUMN ledger.settlement_items.late IS
    'The item belongs to an earlier settlement date whose batch was already closed (or had been'
    ' assembled) when the item was recorded, so it settles in this later batch.';

CREATE INDEX settlement_items_batch_idx ON ledger.settlement_items (batch_id, id);

CREATE FUNCTION ledger.guard_settlement_batch() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    identity text[] := ARRAY['id', 'integration_id', 'ledger_id', 'processor_id', 'currency',
                             'settlement_date', 'created_at'];
    keep     text[] := ARRAY['status', 'gross_minor', 'fee_minor', 'net_minor', 'item_count',
                             'settlement_transaction_id', 'closed_by_api_key_id', 'closed_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'settlement batches are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL141';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'OPEN' THEN
            RAISE EXCEPTION 'a settlement batch is created OPEN' USING ERRCODE = 'LL141';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM ledger.processors p
                       WHERE p.id = NEW.processor_id AND p.integration_id = NEW.integration_id) THEN
            RAISE EXCEPTION 'processor % does not belong to integration %', NEW.processor_id,
                NEW.integration_id USING ERRCODE = 'LL141';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'CLOSED' THEN
        RAISE EXCEPTION 'settlement batch % is closed and immutable', OLD.id USING ERRCODE = 'LL141';
    END IF;
    IF (to_jsonb(NEW) - keep) IS DISTINCT FROM (to_jsonb(OLD) - keep) THEN
        RAISE EXCEPTION 'settlement batch %: identity columns are immutable', OLD.id
            USING ERRCODE = 'LL141';
    END IF;
    IF NOT ((OLD.status = 'OPEN' AND NEW.status = 'CLOSING')
            OR (OLD.status = 'CLOSING' AND NEW.status = 'CLOSED')) THEN
        RAISE EXCEPTION 'settlement batch %: % -> % is not a legal transition', OLD.id, OLD.status,
            NEW.status USING ERRCODE = 'LL141';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER settlement_batches_guard
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.settlement_batches
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_batch();
CREATE TRIGGER settlement_batches_no_truncate
    BEFORE TRUNCATE ON ledger.settlement_batches
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- An item enters only an OPEN batch, which it holds with FOR SHARE until it commits, so a close
-- (FOR UPDATE on the batch) waits for in-flight items and then sees them in its totals; an item
-- arriving after the close finds the batch CLOSED. The source must be a confirmed card capture or
-- successful refund of the batch's processor, in the batch's ledger and currency, of an
-- integration with settlement terms for that currency.
CREATE FUNCTION ledger.check_settlement_item() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    b   record;
    src record;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'settlement items are immutable; % rejected', TG_OP USING ERRCODE = 'LL142';
    END IF;
    SELECT id, status, integration_id, ledger_id, processor_id, currency INTO b
    FROM ledger.settlement_batches WHERE id = NEW.batch_id FOR SHARE;
    IF b.status <> 'OPEN' THEN
        RAISE EXCEPTION 'settlement batch % is %; items enter only OPEN batches', b.id, b.status
            USING ERRCODE = 'LL142';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM ledger.settlement_terms t
                   WHERE t.integration_id = b.integration_id AND t.currency = b.currency) THEN
        RAISE EXCEPTION 'integration % has no settlement terms for %', b.integration_id, b.currency
            USING ERRCODE = 'LL142';
    END IF;
    IF NEW.kind = 'CAPTURE' THEN
        SELECT p.method, p.processor_id, p.ledger_id, p.currency, p.captured_amount_minor AS amount,
               p.capture_transaction_id AS transaction_id, t.effective_at, t.status AS txn_status
        INTO src
        FROM ledger.payment_intents p
        JOIN ledger.ledger_transactions t ON t.id = p.capture_transaction_id
        WHERE p.id = NEW.payment_id;
    ELSE
        SELECT p.method, p.processor_id, p.ledger_id, p.currency, r.amount_minor AS amount,
               r.refund_transaction_id AS transaction_id, t.effective_at, t.status AS txn_status
        INTO src
        FROM ledger.payment_refunds r
        JOIN ledger.payment_intents p ON p.id = r.payment_id
        JOIN ledger.ledger_transactions t ON t.id = r.refund_transaction_id
        WHERE r.id = NEW.refund_id AND r.status = 'SUCCEEDED';
    END IF;
    IF src.transaction_id IS NULL OR src.method <> 'CARD' OR src.txn_status <> 'POSTED'
       OR src.transaction_id <> NEW.source_transaction_id
       OR src.processor_id <> b.processor_id OR src.ledger_id <> b.ledger_id
       OR src.currency <> b.currency
       OR NEW.gross_minor <> (CASE NEW.kind WHEN 'CAPTURE' THEN src.amount ELSE -src.amount END)
       OR NEW.captured_or_refunded_at <> src.effective_at THEN
        RAISE EXCEPTION 'settlement item %: transaction % is not a settleable % of batch %',
            NEW.id, NEW.source_transaction_id, NEW.kind, b.id USING ERRCODE = 'LL142';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER settlement_items_guard
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.settlement_items
    FOR EACH ROW EXECUTE FUNCTION ledger.check_settlement_item();
CREATE TRIGGER settlement_items_no_truncate
    BEFORE TRUNCATE ON ledger.settlement_items
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- A closed batch's totals are the sums of its items, and its SETTLEMENT transaction moves exactly
-- them. With G the gross, F the fee and N = G - F: the receivable is credited G (debited -G when
-- G < 0), clearing is debited N (credited -N when N < 0) and fee expense is debited F; zero lines
-- are omitted. Each line keeps its sign's direction, so the transaction balances for every sign.
CREATE FUNCTION ledger.check_settlement_batch(p_batch_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    b          record;
    sums       record;
    txn        record;
    receivable uuid;
    clearing   uuid;
    expense    uuid;
    mismatches bigint;
BEGIN
    SELECT * INTO b FROM ledger.settlement_batches WHERE id = p_batch_id;
    IF b.status = 'CLOSING' THEN
        RAISE EXCEPTION 'settlement batch % committed while CLOSING', b.id USING ERRCODE = 'LL143';
    END IF;
    IF b.status <> 'CLOSED' THEN
        RETURN;
    END IF;
    SELECT coalesce(sum(gross_minor), 0) AS gross, coalesce(sum(processor_fee_minor), 0) AS fee,
           count(*) AS items
    INTO sums
    FROM ledger.settlement_items WHERE batch_id = b.id;
    IF sums.gross <> b.gross_minor OR sums.fee <> b.fee_minor OR sums.items <> b.item_count THEN
        RAISE EXCEPTION 'settlement batch %: totals (%, %, %) differ from its items (%, %, %)', b.id,
            b.gross_minor, b.fee_minor, b.item_count, sums.gross, sums.fee, sums.items
            USING ERRCODE = 'LL143';
    END IF;
    IF b.settlement_transaction_id IS NULL THEN
        RETURN;
    END IF;
    SELECT status, kind, ledger_id INTO txn
    FROM ledger.ledger_transactions WHERE id = b.settlement_transaction_id;
    IF txn.status <> 'POSTED' OR txn.kind <> 'SETTLEMENT' OR txn.ledger_id <> b.ledger_id THEN
        RAISE EXCEPTION 'settlement batch %: transaction % is not a POSTED SETTLEMENT of its ledger',
            b.id, b.settlement_transaction_id USING ERRCODE = 'LL143';
    END IF;
    SELECT receivable_account_id INTO receivable FROM ledger.processors WHERE id = b.processor_id;
    SELECT id INTO clearing FROM ledger.accounts
    WHERE ledger_id = b.ledger_id AND currency = b.currency AND system_role = 'SETTLEMENT_CLEARING';
    SELECT id INTO expense FROM ledger.accounts
    WHERE ledger_id = b.ledger_id AND currency = b.currency AND system_role = 'PROCESSOR_FEE_EXPENSE';
    WITH expected AS (
        SELECT receivable AS account_id,
               CASE WHEN b.gross_minor > 0 THEN 'CREDIT' ELSE 'DEBIT' END AS direction,
               abs(b.gross_minor) AS amount_minor
        WHERE b.gross_minor <> 0
        UNION ALL
        SELECT clearing, CASE WHEN b.net_minor > 0 THEN 'DEBIT' ELSE 'CREDIT' END, abs(b.net_minor)
        WHERE b.net_minor <> 0
        UNION ALL
        SELECT expense, 'DEBIT', b.fee_minor
        WHERE b.fee_minor <> 0),
    actual AS (
        SELECT account_id, direction, amount_minor
        FROM ledger.entries
        WHERE transaction_id = b.settlement_transaction_id AND status = 'POSTED'
          AND currency = b.currency)
    SELECT count(*) INTO mismatches
    FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
    IF mismatches > 0 OR clearing IS NULL OR (b.fee_minor <> 0 AND expense IS NULL)
       OR (SELECT count(*) FROM ledger.entries WHERE transaction_id = b.settlement_transaction_id)
          <> (SELECT count(*) FROM ledger.entries WHERE transaction_id = b.settlement_transaction_id
                AND status = 'POSTED' AND currency = b.currency) THEN
        RAISE EXCEPTION 'settlement batch %: transaction % does not move its totals (% differences)',
            b.id, b.settlement_transaction_id, mismatches USING ERRCODE = 'LL143';
    END IF;
END;
$$;

CREATE FUNCTION ledger.check_settlement_batch_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_settlement_batch(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER settlement_batches_consistent
    AFTER UPDATE OF status ON ledger.settlement_batches
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_settlement_batch_row();

CREATE FUNCTION ledger.check_settlement_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    batch_id uuid;
BEGIN
    SELECT id INTO batch_id FROM ledger.settlement_batches
    WHERE settlement_transaction_id = p_transaction_id AND status = 'CLOSED';
    IF batch_id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT transaction % has no closed batch recording it', p_transaction_id
            USING ERRCODE = 'LL144';
    END IF;
    PERFORM ledger.check_settlement_batch(batch_id);
END;
$$;

CREATE FUNCTION ledger.check_settlement_transaction_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_settlement_transaction(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_transactions_settlement_recorded
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind = 'SETTLEMENT')
    EXECUTE FUNCTION ledger.check_settlement_transaction_row();

-- Entries appended to a SETTLEMENT transaction later are re-checked by the payment entries trigger,
-- which already looks up the kind of every entry's transaction.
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
    END IF;
    RETURN NULL;
END;
$$;

-- SettlementBatchClosed is published through the outbox, written in the closing transaction.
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
                'SettlementBatchClosed')));

CREATE CONSTRAINT TRIGGER settlement_batches_outbox_complete
    AFTER UPDATE OF status ON ledger.settlement_batches
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.status = 'CLOSED')
    EXECUTE FUNCTION ledger.require_outbox_event('settlement_batches');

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
        ELSE false
    END;
    IF NOT found THEN
        RAISE EXCEPTION 'outbox event % describes no % row %', NEW.id, NEW.source_table,
            NEW.source_id USING ERRCODE = 'LL124';
    END IF;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION ledger.guard_settlement_reference(), ledger.guard_settlement_batch(),
    ledger.check_settlement_item(), ledger.check_settlement_batch(uuid),
    ledger.check_settlement_batch_row(), ledger.check_settlement_transaction(uuid),
    ledger.check_settlement_transaction_row() FROM PUBLIC;
-- The deferred checks run with the privileges of the role whose change fired them.
GRANT EXECUTE ON FUNCTION ledger.check_settlement_batch(uuid),
    ledger.check_settlement_transaction(uuid) TO ledgerline_app;

REVOKE ALL ON ledger.business_calendars, ledger.calendar_holidays, ledger.settlement_terms,
    ledger.processor_fee_schedules, ledger.settlement_batches, ledger.settlement_items
    FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.business_calendars, ledger.calendar_holidays,
    ledger.settlement_terms, ledger.processor_fee_schedules, ledger.settlement_batches,
    ledger.settlement_items TO ledgerline_app;
GRANT DELETE ON ledger.calendar_holidays TO ledgerline_app;
GRANT UPDATE (calendar_code, cutoff_local_time, settlement_lag_business_days, updated_by_api_key_id,
              updated_at) ON ledger.settlement_terms TO ledgerline_app;
GRANT UPDATE (fee_bps, fee_fixed_minor, refund_fee_policy, updated_by_api_key_id, updated_at)
    ON ledger.processor_fee_schedules TO ledgerline_app;
GRANT UPDATE (status, gross_minor, fee_minor, net_minor, item_count, settlement_transaction_id,
              closed_by_api_key_id, closed_at) ON ledger.settlement_batches TO ledgerline_app;
