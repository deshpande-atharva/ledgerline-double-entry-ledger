-- Reconciliation: inbound files registered once and validated whole, immutable staged lines,
-- matching of settlement reports, payout status files and bank statements, the break register,
-- and bank cash recognized only from matched statement lines.
--
-- Error codes:
--   LL160 inbound file, staged line, expectation, break, setting or event change rejected
--   LL161 bank reconciliation transaction (BANK_DEPOSIT, PAYOUT_CLEARED, BANK_FEE) inconsistent
--   LL162 reconciliation fact without its event at commit

-- ---------------------------------------------------------------------------------------------
-- Ledger: bank cash and bank fee expense system roles, and the reconciliation transaction kinds.
-- ---------------------------------------------------------------------------------------------

ALTER TABLE ledger.accounts
    DROP CONSTRAINT accounts_system_role_valid,
    ADD CONSTRAINT accounts_system_role_valid CHECK (
        system_role IN ('FX_POSITION', 'FEE_REVENUE', 'SETTLEMENT_CLEARING', 'PROCESSOR_FEE_EXPENSE',
                        'PAYOUTS_IN_TRANSIT', 'BANK_CASH', 'BANK_FEE_EXPENSE')),
    ADD CONSTRAINT accounts_bank_cash_kind CHECK (
        system_role IS DISTINCT FROM 'BANK_CASH'
        OR (type = 'ASSET' AND normal_balance = 'DEBIT' AND allow_negative)),
    ADD CONSTRAINT accounts_bank_fee_expense_kind CHECK (
        system_role IS DISTINCT FROM 'BANK_FEE_EXPENSE'
        OR (type = 'EXPENSE' AND normal_balance = 'DEBIT' AND allow_negative));

ALTER TABLE ledger.accounts DISABLE TRIGGER accounts_system_role_immutable;
UPDATE ledger.accounts a
SET system_role = 'BANK_CASH'
WHERE a.code = 'BANK_CASH' AND a.type = 'ASSET' AND a.normal_balance = 'DEBIT'
  AND a.allow_negative AND a.system_role IS NULL
  AND NOT EXISTS (SELECT 1 FROM ledger.accounts x
                  WHERE x.ledger_id = a.ledger_id AND x.currency = a.currency
                    AND x.system_role = 'BANK_CASH');
ALTER TABLE ledger.accounts ENABLE TRIGGER accounts_system_role_immutable;

-- Existing ledgers get a bank fee expense account beside each bank cash account.
WITH cash AS (
    SELECT a.ledger_id, a.currency, gen_random_uuid() AS id
    FROM ledger.accounts a
    WHERE a.system_role = 'BANK_CASH'
      AND NOT EXISTS (SELECT 1 FROM ledger.accounts x
                      WHERE x.ledger_id = a.ledger_id
                        AND (x.code = 'BANK_FEE_EXPENSE'
                             OR (x.currency = a.currency AND x.system_role = 'BANK_FEE_EXPENSE')))),
inserted AS (
    INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency,
                                 allow_negative, system_role)
    SELECT id, ledger_id, 'BANK_FEE_EXPENSE', 'Bank fee expense', 'EXPENSE', 'DEBIT', currency,
           true, 'BANK_FEE_EXPENSE'
    FROM cash
    RETURNING id, normal_balance, allow_negative)
INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)
SELECT id, normal_balance, allow_negative FROM inserted;

-- BANK_DEPOSIT: a processor deposit matched to a closed settlement batch (bank cash and settlement
-- clearing). PAYOUT_CLEARED: a payout debit matched to a PAID payout (payouts in transit and bank
-- cash). BANK_FEE: a bank fee line matched by a configured fee rule (bank fee expense and cash).
ALTER TABLE ledger.ledger_transactions
    DROP CONSTRAINT ledger_transactions_kind_valid,
    ADD CONSTRAINT ledger_transactions_kind_valid CHECK (
        kind IN ('STANDARD', 'HOLD_AUTHORIZATION', 'HOLD_CAPTURE', 'REVERSAL', 'ADJUSTMENT',
                 'FX_CONVERSION', 'PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND', 'SETTLEMENT',
                 'PAYOUT', 'PAYOUT_REVERSAL', 'BANK_DEPOSIT', 'PAYOUT_CLEARED', 'BANK_FEE'));

-- Bank reconciliation transactions are corrected through the break register, never reversed.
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
       OR target.kind IN ('REVERSAL', 'SETTLEMENT', 'PAYOUT', 'PAYOUT_REVERSAL', 'BANK_DEPOSIT',
                          'PAYOUT_CLEARED', 'BANK_FEE')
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
-- Views published to the reconciliation module by the modules it reads.
-- ---------------------------------------------------------------------------------------------

CREATE VIEW ledger.settlement_batches_view AS
SELECT b.id, b.integration_id, b.ledger_id, b.processor_id, b.currency, b.settlement_date,
       b.status, b.gross_minor, b.fee_minor, b.net_minor, b.item_count,
       b.settlement_transaction_id, b.closed_at
FROM ledger.settlement_batches b;

CREATE VIEW ledger.settlement_items_view AS
SELECT i.id, i.batch_id, i.kind, i.payment_id, i.refund_id, i.source_transaction_id,
       i.gross_minor, i.processor_fee_minor, i.net_minor
FROM ledger.settlement_items i;

COMMENT ON VIEW ledger.settlement_batches_view IS
    'Published by the settlement module: batches with their date, status and totals.';
COMMENT ON VIEW ledger.settlement_items_view IS
    'Published by the settlement module: settlement items with their source and amounts.';

CREATE VIEW ledger.processor_operation_keys_view AS
SELECT DISTINCT a.processor_idempotency_key, a.processor_id, a.payment_id, a.refund_id,
       a.operation
FROM ledger.payment_attempts a
WHERE a.outcome = 'SUCCEEDED' AND a.operation IN ('CAPTURE', 'REFUND');

COMMENT ON VIEW ledger.processor_operation_keys_view IS
    'Published by the payments module: the processor key of each confirmed capture and refund.';

CREATE VIEW ledger.payouts_view AS
SELECT p.id, p.ledger_id, p.merchant_id, p.currency, p.status, p.amount_minor, p.payout_date,
       p.payout_file_id, p.paid_at, p.returned_at, p.return_reason
FROM ledger.payouts p;

CREATE VIEW ledger.payout_files_view AS
SELECT f.id, f.ledger_id, f.currency, f.payout_date, f.payout_count, f.total_minor
FROM ledger.payout_files f;

COMMENT ON VIEW ledger.payouts_view IS
    'Published by the payouts module: payouts with their status, amount, date and file.';
COMMENT ON VIEW ledger.payout_files_view IS
    'Published by the payouts module: payout instruction files with their count and total.';

-- ---------------------------------------------------------------------------------------------
-- Reconciliation module tables.
-- ---------------------------------------------------------------------------------------------

CREATE TABLE ledger.reconciliation_settings (
    ledger_id                     uuid        PRIMARY KEY REFERENCES ledger.ledgers (id),
    require_reconciled_settlement boolean     NOT NULL DEFAULT false,
    updated_at                    timestamptz NOT NULL DEFAULT now(),
    updated_by_api_key_id         uuid        NOT NULL REFERENCES ledger.api_keys (id)
);

CREATE TABLE ledger.inbound_files (
    id                     uuid        PRIMARY KEY,
    kind                   text        NOT NULL,
    source                 text        NOT NULL,
    ledger_id              uuid        NOT NULL REFERENCES ledger.ledgers (id),
    currency               char(3)     REFERENCES ledger.currencies (code),
    business_date          date,
    format_version         text,
    sha256                 text        NOT NULL,
    file_name              text,
    size_bytes             integer     NOT NULL,
    content                bytea       NOT NULL,
    line_count             integer,
    total_minor            bigint,
    reference              text,
    payout_file_id         uuid,
    opening_balance_minor  bigint,
    closing_balance_minor  bigint,
    status                 text        NOT NULL DEFAULT 'RECEIVED',
    reject_reason          text,
    reject_detail          text,
    received_at            timestamptz NOT NULL DEFAULT now(),
    received_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    parsed_at              timestamptz,
    reconciled_at          timestamptz,
    rejected_at            timestamptz,
    CONSTRAINT inbound_files_sha256_key UNIQUE (sha256),
    CONSTRAINT inbound_files_kind_valid
        CHECK (kind IN ('SETTLEMENT_REPORT', 'PAYOUT_STATUS', 'BANK_STATEMENT')),
    CONSTRAINT inbound_files_source_valid CHECK (source ~ '^[A-Za-z0-9._-]{1,64}$'),
    CONSTRAINT inbound_files_sha256_format CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    CONSTRAINT inbound_files_size
        CHECK (size_bytes = octet_length(content) AND size_bytes BETWEEN 1 AND 10485760),
    CONSTRAINT inbound_files_file_name
        CHECK (file_name IS NULL OR length(file_name) BETWEEN 1 AND 255),
    CONSTRAINT inbound_files_reference CHECK (reference IS NULL OR length(reference) <= 64),
    CONSTRAINT inbound_files_status_valid
        CHECK (status IN ('RECEIVED', 'PARSED', 'RECONCILED', 'REJECTED')),
    CONSTRAINT inbound_files_parsed_fields CHECK (
        status NOT IN ('PARSED', 'RECONCILED')
        OR (currency IS NOT NULL AND business_date IS NOT NULL AND format_version IS NOT NULL
            AND line_count IS NOT NULL AND line_count >= 0 AND total_minor IS NOT NULL
            AND reference IS NOT NULL AND parsed_at IS NOT NULL)),
    CONSTRAINT inbound_files_payout_status_fields CHECK (
        kind <> 'PAYOUT_STATUS' OR status NOT IN ('PARSED', 'RECONCILED')
        OR payout_file_id IS NOT NULL),
    CONSTRAINT inbound_files_statement_fields CHECK (
        kind <> 'BANK_STATEMENT' OR status NOT IN ('PARSED', 'RECONCILED')
        OR (opening_balance_minor IS NOT NULL AND closing_balance_minor IS NOT NULL)),
    CONSTRAINT inbound_files_reconciled CHECK ((status = 'RECONCILED') = (reconciled_at IS NOT NULL)),
    CONSTRAINT inbound_files_rejected CHECK (
        (status = 'REJECTED') = (reject_reason IS NOT NULL AND rejected_at IS NOT NULL)),
    CONSTRAINT inbound_files_reject_reason
        CHECK (reject_reason IS NULL OR reject_reason ~ '^[A-Z_]{1,64}$'),
    CONSTRAINT inbound_files_reject_detail
        CHECK (reject_detail IS NULL OR length(reject_detail) <= 500)
);

CREATE INDEX inbound_files_ledger_received ON ledger.inbound_files (ledger_id, received_at, id);
CREATE INDEX inbound_files_kind_date
    ON ledger.inbound_files (ledger_id, kind, source, currency, business_date);

CREATE TABLE ledger.settlement_report_lines (
    id                      uuid        PRIMARY KEY,
    file_id                 uuid        NOT NULL REFERENCES ledger.inbound_files (id),
    line_no                 integer     NOT NULL,
    settlement_date         date        NOT NULL,
    batch_reference         text        NOT NULL,
    processor_reference     text        NOT NULL,
    merchant_reference      text        NOT NULL,
    authorization_reference text        NOT NULL,
    operation               text        NOT NULL,
    gross_minor             bigint      NOT NULL,
    fee_minor               bigint      NOT NULL,
    net_minor               bigint      NOT NULL,
    currency                text        NOT NULL,
    captured_at             timestamptz NOT NULL,
    classification          text,
    matched_item_id         uuid,
    classified_at           timestamptz,
    CONSTRAINT settlement_report_lines_line_key UNIQUE (file_id, line_no),
    CONSTRAINT settlement_report_lines_line_no CHECK (line_no > 0),
    CONSTRAINT settlement_report_lines_operation CHECK (operation IN ('CAPTURE', 'REFUND')),
    CONSTRAINT settlement_report_lines_net CHECK (net_minor = gross_minor - fee_minor),
    CONSTRAINT settlement_report_lines_currency CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT settlement_report_lines_texts CHECK (
        length(batch_reference) BETWEEN 1 AND 128 AND length(processor_reference) BETWEEN 1 AND 128
        AND length(merchant_reference) BETWEEN 1 AND 255
        AND length(authorization_reference) BETWEEN 1 AND 128),
    CONSTRAINT settlement_report_lines_classification CHECK (
        classification IS NULL OR classification IN (
            'MATCHED', 'UNEXPECTED_IN_REPORT', 'DUPLICATE_IN_REPORT', 'AMOUNT_MISMATCH',
            'FEE_MISMATCH', 'CURRENCY_MISMATCH', 'TIMING')),
    CONSTRAINT settlement_report_lines_classified
        CHECK ((classification IS NULL) = (classified_at IS NULL)),
    CONSTRAINT settlement_report_lines_match CHECK (
        (matched_item_id IS NOT NULL) = coalesce(classification IN (
            'MATCHED', 'AMOUNT_MISMATCH', 'FEE_MISMATCH', 'CURRENCY_MISMATCH', 'TIMING'), false))
);

CREATE UNIQUE INDEX settlement_report_lines_one_per_item
    ON ledger.settlement_report_lines (matched_item_id) WHERE matched_item_id IS NOT NULL;
CREATE INDEX settlement_report_lines_reference
    ON ledger.settlement_report_lines (merchant_reference);

CREATE TABLE ledger.payout_status_lines (
    id             uuid        PRIMARY KEY,
    file_id        uuid        NOT NULL REFERENCES ledger.inbound_files (id),
    line_no        integer     NOT NULL,
    payout_id      uuid        NOT NULL,
    status         text        NOT NULL,
    amount_minor   bigint      NOT NULL,
    return_reason  text,
    classification text,
    classified_at  timestamptz,
    CONSTRAINT payout_status_lines_line_key UNIQUE (file_id, line_no),
    CONSTRAINT payout_status_lines_line_no CHECK (line_no > 0),
    CONSTRAINT payout_status_lines_status CHECK (status IN ('PAID', 'RETURNED')),
    CONSTRAINT payout_status_lines_amount CHECK (amount_minor >= 0),
    CONSTRAINT payout_status_lines_reason CHECK (
        (status = 'RETURNED') = (return_reason IS NOT NULL)
        AND (return_reason IS NULL OR return_reason IN (
            'ACCOUNT_CLOSED', 'INVALID_DESTINATION', 'DESTINATION_FROZEN', 'OTHER'))),
    CONSTRAINT payout_status_lines_classification CHECK (
        classification IS NULL OR classification IN (
            'APPLIED', 'ALREADY_RECORDED', 'AMOUNT_MISMATCH', 'UNEXPECTED_IN_STATUS',
            'DUPLICATE_IN_STATUS', 'OUTCOME_CONFLICT')),
    CONSTRAINT payout_status_lines_classified
        CHECK ((classification IS NULL) = (classified_at IS NULL))
);

-- Within one status file, one line per payout counts; any further line for it is a duplicate.
CREATE UNIQUE INDEX payout_status_lines_one_per_payout
    ON ledger.payout_status_lines (file_id, payout_id)
    WHERE classification IN ('APPLIED', 'ALREADY_RECORDED', 'AMOUNT_MISMATCH', 'OUTCOME_CONFLICT');

CREATE TABLE ledger.bank_statement_lines (
    id                     uuid        PRIMARY KEY,
    file_id                uuid        NOT NULL REFERENCES ledger.inbound_files (id),
    line_no                integer     NOT NULL,
    value_date             date        NOT NULL,
    bank_reference         text        NOT NULL,
    description            text        NOT NULL,
    amount_minor           bigint      NOT NULL,
    counterparty_reference text        NOT NULL,
    classification         text,
    matched_batch_id       uuid,
    matched_payout_id      uuid,
    transaction_id         uuid,
    late                   boolean     NOT NULL DEFAULT false,
    classified_at          timestamptz,
    CONSTRAINT bank_statement_lines_line_key UNIQUE (file_id, line_no),
    CONSTRAINT bank_statement_lines_transaction_key UNIQUE (transaction_id),
    CONSTRAINT bank_statement_lines_line_no CHECK (line_no > 0),
    CONSTRAINT bank_statement_lines_amount CHECK (amount_minor <> 0),
    CONSTRAINT bank_statement_lines_texts CHECK (
        length(bank_reference) BETWEEN 1 AND 64 AND length(description) <= 140
        AND length(counterparty_reference) <= 64),
    CONSTRAINT bank_statement_lines_classification CHECK (
        classification IS NULL OR classification IN (
            'DEPOSIT_MATCHED', 'PAYOUT_MATCHED', 'FEE_MATCHED', 'DEPOSIT_AMOUNT_MISMATCH',
            'DEPOSIT_SPLIT', 'PAYOUT_AMOUNT_MISMATCH', 'PAYOUT_NOT_PAID', 'UNEXPECTED_CREDIT',
            'UNEXPECTED_DEBIT', 'UNEXPLAINED_FEE', 'DUPLICATE_LINE')),
    CONSTRAINT bank_statement_lines_classified
        CHECK ((classification IS NULL) = (classified_at IS NULL)),
    CONSTRAINT bank_statement_lines_deposit
        CHECK ((matched_batch_id IS NOT NULL) = coalesce(classification = 'DEPOSIT_MATCHED', false)),
    CONSTRAINT bank_statement_lines_payout
        CHECK ((matched_payout_id IS NOT NULL) = coalesce(classification = 'PAYOUT_MATCHED', false)),
    CONSTRAINT bank_statement_lines_posted CHECK (
        (transaction_id IS NOT NULL) = coalesce(
            classification IN ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED', 'FEE_MATCHED'), false)),
    CONSTRAINT bank_statement_lines_late CHECK (NOT late OR classification = 'DEPOSIT_MATCHED')
);

CREATE UNIQUE INDEX bank_statement_lines_one_deposit_per_batch
    ON ledger.bank_statement_lines (matched_batch_id) WHERE matched_batch_id IS NOT NULL;
CREATE UNIQUE INDEX bank_statement_lines_one_clearance_per_payout
    ON ledger.bank_statement_lines (matched_payout_id) WHERE matched_payout_id IS NOT NULL;
CREATE INDEX bank_statement_lines_bank_reference
    ON ledger.bank_statement_lines (bank_reference);

CREATE TABLE ledger.reconciliation_breaks (
    id                        uuid        PRIMARY KEY,
    ledger_id                 uuid        NOT NULL REFERENCES ledger.ledgers (id),
    currency                  char(3)     NOT NULL REFERENCES ledger.currencies (code),
    file_kind                 text        NOT NULL,
    kind                      text        NOT NULL,
    file_id                   uuid        REFERENCES ledger.inbound_files (id),
    line_id                   uuid,
    subject_type              text        NOT NULL,
    subject_id                uuid,
    expected_minor            bigint,
    actual_minor              bigint,
    detail                    text,
    dedupe_key                text        NOT NULL,
    status                    text        NOT NULL DEFAULT 'OPEN',
    resolution                text,
    resolution_note           text,
    adjustment_transaction_id uuid,
    opened_at                 timestamptz NOT NULL DEFAULT now(),
    resolved_at               timestamptz,
    resolved_by_api_key_id    uuid        REFERENCES ledger.api_keys (id),
    CONSTRAINT reconciliation_breaks_dedupe_key UNIQUE (dedupe_key),
    CONSTRAINT reconciliation_breaks_adjustment_key UNIQUE (adjustment_transaction_id),
    CONSTRAINT reconciliation_breaks_file_kind
        CHECK (file_kind IN ('SETTLEMENT_REPORT', 'PAYOUT_STATUS', 'BANK_STATEMENT')),
    CONSTRAINT reconciliation_breaks_kind CHECK (
        (file_kind = 'SETTLEMENT_REPORT' AND kind IN (
            'MISSING_IN_REPORT', 'UNEXPECTED_IN_REPORT', 'DUPLICATE_IN_REPORT', 'AMOUNT_MISMATCH',
            'FEE_MISMATCH', 'CURRENCY_MISMATCH', 'TIMING'))
        OR (file_kind = 'PAYOUT_STATUS' AND kind IN (
            'AMOUNT_MISMATCH', 'MISSING_IN_STATUS', 'UNEXPECTED_IN_STATUS', 'DUPLICATE_IN_STATUS',
            'OUTCOME_CONFLICT'))
        OR (file_kind = 'BANK_STATEMENT' AND kind IN (
            'MISSING_DEPOSIT', 'DEPOSIT_AMOUNT_MISMATCH', 'DEPOSIT_SPLIT', 'MISSING_PAYOUT_DEBIT',
            'PAYOUT_AMOUNT_MISMATCH', 'PAYOUT_NOT_PAID', 'UNEXPECTED_CREDIT', 'UNEXPECTED_DEBIT',
            'UNEXPLAINED_FEE', 'DUPLICATE_LINE', 'CASH_BALANCE_DIFFERENCE'))),
    CONSTRAINT reconciliation_breaks_subject_type CHECK (subject_type IN (
        'SETTLEMENT_ITEM', 'REPORT_LINE', 'PAYOUT', 'STATUS_LINE', 'SETTLEMENT_BATCH',
        'STATEMENT_LINE', 'BANK_CASH')),
    CONSTRAINT reconciliation_breaks_detail CHECK (detail IS NULL OR length(detail) <= 500),
    CONSTRAINT reconciliation_breaks_dedupe_length CHECK (length(dedupe_key) BETWEEN 1 AND 200),
    CONSTRAINT reconciliation_breaks_status CHECK (status IN ('OPEN', 'RESOLVED')),
    CONSTRAINT reconciliation_breaks_resolution CHECK (
        resolution IS NULL OR resolution IN (
            'AUTO_TIMING', 'MATCHED_LATER', 'WRITTEN_OFF', 'EXTERNAL_FIX', 'FALSE_POSITIVE')),
    CONSTRAINT reconciliation_breaks_resolved CHECK (
        (status = 'OPEN') = (resolution IS NULL AND resolved_at IS NULL
                             AND resolved_by_api_key_id IS NULL AND resolution_note IS NULL)),
    CONSTRAINT reconciliation_breaks_note
        CHECK (resolution_note IS NULL OR length(resolution_note) BETWEEN 1 AND 500),
    CONSTRAINT reconciliation_breaks_write_off CHECK (
        (resolution IS NOT DISTINCT FROM 'WRITTEN_OFF') = (adjustment_transaction_id IS NOT NULL)),
    CONSTRAINT reconciliation_breaks_write_off_cash
        CHECK (resolution IS DISTINCT FROM 'WRITTEN_OFF' OR file_kind = 'BANK_STATEMENT'),
    CONSTRAINT reconciliation_breaks_auto_timing
        CHECK (resolution IS DISTINCT FROM 'AUTO_TIMING' OR kind = 'TIMING')
);

CREATE INDEX reconciliation_breaks_ledger_opened
    ON ledger.reconciliation_breaks (ledger_id, opened_at, id);
CREATE INDEX reconciliation_breaks_open
    ON ledger.reconciliation_breaks (ledger_id, currency, kind) WHERE status = 'OPEN';
CREATE INDEX reconciliation_breaks_subject ON ledger.reconciliation_breaks (subject_id);

-- An expected settlement item, batch deposit or payout debit a reconciled file did not contain.
-- It stays PENDING until a file of the same kind for a later date has been reconciled, then
-- becomes a break unless a later line accounted for it first.
CREATE TABLE ledger.reconciliation_expectations (
    subject_type   text        NOT NULL,
    subject_id     uuid        NOT NULL,
    ledger_id      uuid        NOT NULL REFERENCES ledger.ledgers (id),
    currency       char(3)     NOT NULL REFERENCES ledger.currencies (code),
    source         text        NOT NULL,
    file_id        uuid        NOT NULL REFERENCES ledger.inbound_files (id),
    expected_on    date        NOT NULL,
    expected_minor bigint      NOT NULL,
    status         text        NOT NULL DEFAULT 'PENDING',
    break_id       uuid        REFERENCES ledger.reconciliation_breaks (id),
    created_at     timestamptz NOT NULL DEFAULT now(),
    updated_at     timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (subject_type, subject_id),
    CONSTRAINT reconciliation_expectations_subject_type
        CHECK (subject_type IN ('SETTLEMENT_ITEM', 'BATCH_DEPOSIT', 'PAYOUT_DEBIT')),
    CONSTRAINT reconciliation_expectations_status
        CHECK (status IN ('PENDING', 'BREAK', 'CLEARED')),
    CONSTRAINT reconciliation_expectations_break
        CHECK ((status = 'BREAK') = (break_id IS NOT NULL))
);

CREATE INDEX reconciliation_expectations_pending
    ON ledger.reconciliation_expectations (ledger_id, subject_type, source, currency, expected_on)
    WHERE status = 'PENDING';

CREATE TABLE ledger.reconciliation_events (
    id          uuid        PRIMARY KEY,
    ledger_id   uuid        NOT NULL REFERENCES ledger.ledgers (id),
    kind        text        NOT NULL,
    file_id     uuid        REFERENCES ledger.inbound_files (id),
    break_id    uuid        REFERENCES ledger.reconciliation_breaks (id),
    occurred_at timestamptz NOT NULL,
    CONSTRAINT reconciliation_events_kind
        CHECK (kind IN ('FILE_INGESTED', 'BREAK_OPENED', 'BREAK_RESOLVED')),
    CONSTRAINT reconciliation_events_subject CHECK (
        (kind = 'FILE_INGESTED' AND file_id IS NOT NULL AND break_id IS NULL)
        OR (kind <> 'FILE_INGESTED' AND break_id IS NOT NULL AND file_id IS NULL))
);

CREATE UNIQUE INDEX reconciliation_events_one_per_file
    ON ledger.reconciliation_events (file_id) WHERE kind = 'FILE_INGESTED';
CREATE UNIQUE INDEX reconciliation_events_one_per_break_transition
    ON ledger.reconciliation_events (break_id, kind) WHERE break_id IS NOT NULL;

-- ---------------------------------------------------------------------------------------------
-- Views published by the reconciliation module.
-- ---------------------------------------------------------------------------------------------

CREATE VIEW ledger.settlement_deposits_view AS
SELECT l.matched_batch_id AS batch_id, l.id AS line_id, l.transaction_id, l.classified_at AS matched_at
FROM ledger.bank_statement_lines l
WHERE l.matched_batch_id IS NOT NULL;

CREATE VIEW ledger.cleared_payouts_view AS
SELECT l.matched_payout_id AS payout_id, l.id AS line_id, l.transaction_id,
       l.classified_at AS cleared_at, -l.amount_minor AS amount_minor
FROM ledger.bank_statement_lines l
WHERE l.matched_payout_id IS NOT NULL;

CREATE VIEW ledger.reconciliation_settings_view AS
SELECT s.ledger_id, s.require_reconciled_settlement FROM ledger.reconciliation_settings s;

COMMENT ON VIEW ledger.settlement_deposits_view IS
    'Published by the reconciliation module: settlement batches whose bank deposit is matched.';
COMMENT ON VIEW ledger.cleared_payouts_view IS
    'Published by the reconciliation module: payouts whose bank debit is matched.';
COMMENT ON VIEW ledger.reconciliation_settings_view IS
    'Published by the reconciliation module: per-ledger reconciliation settings.';

-- ---------------------------------------------------------------------------------------------
-- Guards.
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ledger.guard_inbound_file() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'inbound files are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'RECEIVED' THEN
            RAISE EXCEPTION 'an inbound file is registered RECEIVED' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.kind, NEW.source, NEW.ledger_id, NEW.sha256, NEW.file_name, NEW.size_bytes,
        NEW.content, NEW.received_at, NEW.received_by_api_key_id)
       IS DISTINCT FROM (OLD.id, OLD.kind, OLD.source, OLD.ledger_id, OLD.sha256, OLD.file_name,
                         OLD.size_bytes, OLD.content, OLD.received_at, OLD.received_by_api_key_id) THEN
        RAISE EXCEPTION 'inbound file %: identity and content are immutable', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF NEW.status = OLD.status THEN
        IF to_jsonb(NEW) IS DISTINCT FROM to_jsonb(OLD) THEN
            RAISE EXCEPTION 'inbound file % changes only with its status', OLD.id
                USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.status = 'RECEIVED' AND NEW.status IN ('PARSED', 'REJECTED'))
            OR (OLD.status = 'PARSED' AND NEW.status = 'RECONCILED')) THEN
        RAISE EXCEPTION 'inbound file %: % to % is not allowed', OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL160';
    END IF;
    IF OLD.status = 'PARSED'
       AND (to_jsonb(NEW) - ARRAY['status', 'reconciled_at'])
           IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'reconciled_at']) THEN
        RAISE EXCEPTION 'inbound file %: parsed fields are immutable', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER inbound_files_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.inbound_files
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_inbound_file();
CREATE TRIGGER inbound_files_no_truncate
    BEFORE TRUNCATE ON ledger.inbound_files
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Staged lines enter while their file is RECEIVED (in the transaction that parses it) and change
-- only once afterwards, when their file is PARSED: from unclassified to classified.
CREATE FUNCTION ledger.guard_staged_line() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    file_status text;
    mutable     text[] := TG_ARGV::text[];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'staged lines are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    SELECT status INTO file_status FROM ledger.inbound_files WHERE id = NEW.file_id;
    IF TG_OP = 'INSERT' THEN
        IF file_status IS DISTINCT FROM 'RECEIVED' OR NEW.classification IS NOT NULL THEN
            RAISE EXCEPTION 'line %: lines are staged unclassified while their file is RECEIVED',
                NEW.id USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.classification IS NOT NULL OR NEW.classification IS NULL
       OR file_status IS DISTINCT FROM 'PARSED'
       OR (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'line %: a staged line is classified once, while its file is PARSED',
            OLD.id USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER settlement_report_lines_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.settlement_report_lines
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line(
        'classification', 'matched_item_id', 'classified_at');
CREATE TRIGGER payout_status_lines_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.payout_status_lines
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line('classification', 'classified_at');
CREATE TRIGGER bank_statement_lines_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.bank_statement_lines
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line(
        'classification', 'matched_batch_id', 'matched_payout_id', 'transaction_id', 'late',
        'classified_at');
CREATE TRIGGER settlement_report_lines_no_truncate
    BEFORE TRUNCATE ON ledger.settlement_report_lines
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER payout_status_lines_no_truncate
    BEFORE TRUNCATE ON ledger.payout_status_lines
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER bank_statement_lines_no_truncate
    BEFORE TRUNCATE ON ledger.bank_statement_lines
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Breaks are retained; an OPEN break is resolved once and is then final.
CREATE FUNCTION ledger.guard_reconciliation_break() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'reconciliation breaks are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'OPEN' THEN
            RAISE EXCEPTION 'a break is opened OPEN' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'OPEN' OR NEW.status <> 'RESOLVED'
       OR (to_jsonb(NEW) - ARRAY['status', 'resolution', 'resolution_note',
                                 'adjustment_transaction_id', 'resolved_at',
                                 'resolved_by_api_key_id'])
          IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'resolution', 'resolution_note',
                                                   'adjustment_transaction_id', 'resolved_at',
                                                   'resolved_by_api_key_id']) THEN
        RAISE EXCEPTION 'break %: only an OPEN break is resolved, once', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER reconciliation_breaks_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.reconciliation_breaks
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_break();
CREATE TRIGGER reconciliation_breaks_no_truncate
    BEFORE TRUNCATE ON ledger.reconciliation_breaks
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- A written-off break names a POSTED ADJUSTMENT of its ledger that moved bank cash.
CREATE FUNCTION ledger.check_break_write_off() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.adjustment_transaction_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM ledger.transaction_entries_view v
        JOIN ledger.account_balances_view a ON a.account_id = v.account_id
        WHERE v.transaction_id = NEW.adjustment_transaction_id AND v.ledger_id = NEW.ledger_id
          AND v.kind = 'ADJUSTMENT' AND v.transaction_status = 'POSTED'
          AND a.system_role = 'BANK_CASH' AND a.currency = NEW.currency) THEN
        RAISE EXCEPTION 'break %: transaction % is not a posted adjustment of bank cash in %',
            NEW.id, NEW.adjustment_transaction_id, NEW.currency USING ERRCODE = 'LL160';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER reconciliation_breaks_write_off_checked
    AFTER UPDATE OF adjustment_transaction_id ON ledger.reconciliation_breaks
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_break_write_off();

CREATE FUNCTION ledger.guard_reconciliation_expectation() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'expectations are retained; delete rejected' USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' THEN
            RAISE EXCEPTION 'an expectation is recorded PENDING' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'PENDING' OR NEW.status NOT IN ('BREAK', 'CLEARED')
       OR (to_jsonb(NEW) - ARRAY['status', 'break_id', 'updated_at'])
          IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'break_id', 'updated_at']) THEN
        RAISE EXCEPTION 'expectation %/%: only PENDING becomes BREAK or CLEARED, once',
            OLD.subject_type, OLD.subject_id USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER reconciliation_expectations_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.reconciliation_expectations
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_expectation();
CREATE TRIGGER reconciliation_expectations_no_truncate
    BEFORE TRUNCATE ON ledger.reconciliation_expectations
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE FUNCTION ledger.guard_reconciliation_record() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_TABLE_NAME = 'reconciliation_settings' AND TG_OP = 'UPDATE'
       AND NEW.ledger_id = OLD.ledger_id THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION '% rows are retained unchanged; % rejected', TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'LL160';
END;
$$;

CREATE TRIGGER reconciliation_events_immutable
    BEFORE UPDATE OR DELETE ON ledger.reconciliation_events
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();
CREATE TRIGGER reconciliation_events_no_truncate
    BEFORE TRUNCATE ON ledger.reconciliation_events
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER reconciliation_settings_guarded
    BEFORE UPDATE OR DELETE ON ledger.reconciliation_settings
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();
CREATE TRIGGER reconciliation_settings_no_truncate
    BEFORE TRUNCATE ON ledger.reconciliation_settings
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- ---------------------------------------------------------------------------------------------
-- Bank reconciliation transactions: each belongs to exactly one matched statement line and moves
-- exactly that line's amount between the right system-role accounts.
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ledger.check_bank_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    txn      record;
    line     record;
    lines    bigint;
    cash     uuid;
    other    uuid;
    expected text;
    amount   bigint;
    diffs    bigint;
BEGIN
    SELECT DISTINCT transaction_id, ledger_id, kind, transaction_status INTO txn
    FROM ledger.transaction_entries_view WHERE transaction_id = p_transaction_id;
    SELECT count(*) INTO lines FROM ledger.bank_statement_lines WHERE transaction_id = p_transaction_id;
    IF lines <> 1 THEN
        RAISE EXCEPTION 'transaction % belongs to % statement lines', p_transaction_id, lines
            USING ERRCODE = 'LL161';
    END IF;
    SELECT l.*, f.ledger_id, f.currency INTO line
    FROM ledger.bank_statement_lines l JOIN ledger.inbound_files f ON f.id = l.file_id
    WHERE l.transaction_id = p_transaction_id;
    expected := CASE line.classification
        WHEN 'DEPOSIT_MATCHED' THEN 'BANK_DEPOSIT'
        WHEN 'PAYOUT_MATCHED' THEN 'PAYOUT_CLEARED'
        WHEN 'FEE_MATCHED' THEN 'BANK_FEE' END;
    IF txn.kind IS DISTINCT FROM expected OR txn.transaction_status IS DISTINCT FROM 'POSTED'
       OR txn.ledger_id IS DISTINCT FROM line.ledger_id THEN
        RAISE EXCEPTION 'transaction % is not the POSTED % of statement line % in its ledger',
            p_transaction_id, expected, line.id USING ERRCODE = 'LL161';
    END IF;
    IF line.classification = 'DEPOSIT_MATCHED' AND NOT EXISTS (
        SELECT 1 FROM ledger.settlement_batches_view b
        WHERE b.id = line.matched_batch_id AND b.status = 'CLOSED' AND b.ledger_id = line.ledger_id
          AND b.currency = line.currency AND b.net_minor = line.amount_minor) THEN
        RAISE EXCEPTION 'statement line % does not deposit the net of closed batch %', line.id,
            line.matched_batch_id USING ERRCODE = 'LL161';
    END IF;
    IF line.classification = 'PAYOUT_MATCHED' AND NOT EXISTS (
        SELECT 1 FROM ledger.payouts_view p
        WHERE p.id = line.matched_payout_id AND p.status = 'PAID' AND p.ledger_id = line.ledger_id
          AND p.currency = line.currency AND p.amount_minor = -line.amount_minor) THEN
        RAISE EXCEPTION 'statement line % does not debit PAID payout %', line.id,
            line.matched_payout_id USING ERRCODE = 'LL161';
    END IF;
    IF line.classification = 'FEE_MATCHED' AND line.amount_minor >= 0 THEN
        RAISE EXCEPTION 'statement line % is a fee and must be a debit', line.id
            USING ERRCODE = 'LL161';
    END IF;

    SELECT account_id INTO cash FROM ledger.account_balances_view
    WHERE ledger_id = line.ledger_id AND currency = line.currency AND system_role = 'BANK_CASH';
    SELECT account_id INTO other FROM ledger.account_balances_view
    WHERE ledger_id = line.ledger_id AND currency = line.currency
      AND system_role = CASE line.classification
          WHEN 'DEPOSIT_MATCHED' THEN 'SETTLEMENT_CLEARING'
          WHEN 'PAYOUT_MATCHED' THEN 'PAYOUTS_IN_TRANSIT'
          ELSE 'BANK_FEE_EXPENSE' END;
    amount := abs(line.amount_minor);
    WITH expected_entries AS (
        SELECT cash AS account_id,
               CASE WHEN line.amount_minor > 0 THEN 'DEBIT' ELSE 'CREDIT' END AS direction,
               amount AS amount_minor, line.currency::text AS currency
        UNION ALL
        SELECT other, CASE WHEN line.amount_minor > 0 THEN 'CREDIT' ELSE 'DEBIT' END, amount,
               line.currency::text),
    actual AS (
        SELECT account_id, direction, amount_minor, currency::text
        FROM ledger.transaction_entries_view
        WHERE transaction_id = p_transaction_id AND entry_status = 'POSTED')
    SELECT count(*) INTO diffs
    FROM ((SELECT * FROM expected_entries EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected_entries)) d;
    IF cash IS NULL OR other IS NULL OR diffs > 0 THEN
        RAISE EXCEPTION 'transaction % does not move % between bank cash and its counter account',
            p_transaction_id, amount USING ERRCODE = 'LL161';
    END IF;
END;
$$;

CREATE FUNCTION ledger.check_bank_transaction_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_TABLE_NAME = 'ledger_transactions' THEN
        PERFORM ledger.check_bank_transaction(NEW.id);
    ELSIF NEW.transaction_id IS NOT NULL THEN
        PERFORM ledger.check_bank_transaction(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_transactions_bank_line_recorded
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind IN ('BANK_DEPOSIT', 'PAYOUT_CLEARED', 'BANK_FEE'))
    EXECUTE FUNCTION ledger.check_bank_transaction_row();
CREATE CONSTRAINT TRIGGER bank_statement_lines_transaction_consistent
    AFTER UPDATE OF transaction_id ON ledger.bank_statement_lines
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_bank_transaction_row();

-- ---------------------------------------------------------------------------------------------
-- Events: a file reaching RECONCILED or REJECTED, and every break opened or resolved, is recorded
-- as a reconciliation event with its outbox event in the same transaction.
-- ---------------------------------------------------------------------------------------------

CREATE FUNCTION ledger.check_reconciliation_event() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    wanted text;
BEGIN
    IF TG_TABLE_NAME = 'inbound_files' THEN
        IF NEW.status IN ('RECONCILED', 'REJECTED') AND NOT EXISTS (
            SELECT 1 FROM ledger.reconciliation_events e
            WHERE e.file_id = NEW.id AND e.kind = 'FILE_INGESTED') THEN
            RAISE EXCEPTION 'inbound file % reached % without its event', NEW.id, NEW.status
                USING ERRCODE = 'LL162';
        END IF;
        RETURN NULL;
    END IF;
    wanted := CASE NEW.status WHEN 'OPEN' THEN 'BREAK_OPENED' ELSE 'BREAK_RESOLVED' END;
    IF NOT EXISTS (SELECT 1 FROM ledger.reconciliation_events e
                   WHERE e.break_id = NEW.id AND e.kind = wanted) THEN
        RAISE EXCEPTION 'break % is % without its event', NEW.id, NEW.status
            USING ERRCODE = 'LL162';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER inbound_files_event_recorded
    AFTER UPDATE OF status ON ledger.inbound_files
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_reconciliation_event();
CREATE CONSTRAINT TRIGGER reconciliation_breaks_event_recorded
    AFTER INSERT OR UPDATE OF status ON ledger.reconciliation_breaks
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_reconciliation_event();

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
            ('PAYOUT', 'payout_events', 'ledgerline.payouts', 'PayoutCanceled'),
            ('INBOUND_FILE', 'reconciliation_events', 'ledgerline.reconciliation',
                'InboundFileIngested'),
            ('RECONCILIATION_BREAK', 'reconciliation_events', 'ledgerline.reconciliation',
                'ReconciliationBreakOpened'),
            ('RECONCILIATION_BREAK', 'reconciliation_events', 'ledgerline.reconciliation',
                'ReconciliationBreakResolved')));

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
    ELSIF source = 'reconciliation_events' THEN
        aggregate := coalesce(NEW.break_id, NEW.file_id);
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

CREATE CONSTRAINT TRIGGER reconciliation_events_outbox_complete
    AFTER INSERT ON ledger.reconciliation_events
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('reconciliation_events');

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
        WHEN 'reconciliation_events' THEN EXISTS (
            SELECT 1 FROM ledger.reconciliation_events e
            WHERE e.id = NEW.source_id AND coalesce(e.break_id, e.file_id) = NEW.aggregate_id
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

-- ---------------------------------------------------------------------------------------------
-- Payout eligibility: with require_reconciled_settlement, a card item becomes payable only once
-- its settlement batch's bank deposit is matched.
-- ---------------------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION ledger.guard_payout_item() RETURNS trigger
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
        IF EXISTS (SELECT 1 FROM ledger.reconciliation_settings_view r
                   WHERE r.ledger_id = p.ledger_id AND r.require_reconciled_settlement)
           AND NOT EXISTS (SELECT 1 FROM ledger.settled_items_view s
                           JOIN ledger.settlement_deposits_view d ON d.batch_id = s.batch_id
                           WHERE s.source_transaction_id = NEW.source_transaction_id) THEN
            RAISE EXCEPTION 'payout item %: the deposit of the batch settling card transaction % is not matched',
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

-- ---------------------------------------------------------------------------------------------
-- Privileges.
-- ---------------------------------------------------------------------------------------------

REVOKE ALL ON FUNCTION ledger.guard_inbound_file(), ledger.guard_staged_line(),
    ledger.guard_reconciliation_break(), ledger.check_break_write_off(),
    ledger.guard_reconciliation_expectation(), ledger.guard_reconciliation_record(),
    ledger.check_bank_transaction(uuid), ledger.check_bank_transaction_row(),
    ledger.check_reconciliation_event() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ledger.check_bank_transaction(uuid) TO ledgerline_app;

REVOKE ALL ON ledger.settlement_batches_view, ledger.settlement_items_view,
    ledger.processor_operation_keys_view, ledger.payouts_view, ledger.payout_files_view,
    ledger.settlement_deposits_view, ledger.cleared_payouts_view,
    ledger.reconciliation_settings_view FROM ledgerline_app;
GRANT SELECT ON ledger.settlement_batches_view, ledger.settlement_items_view,
    ledger.processor_operation_keys_view, ledger.payouts_view, ledger.payout_files_view,
    ledger.settlement_deposits_view, ledger.cleared_payouts_view,
    ledger.reconciliation_settings_view TO ledgerline_app;

REVOKE ALL ON ledger.reconciliation_settings, ledger.inbound_files,
    ledger.settlement_report_lines, ledger.payout_status_lines, ledger.bank_statement_lines,
    ledger.reconciliation_breaks, ledger.reconciliation_expectations,
    ledger.reconciliation_events FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.reconciliation_settings, ledger.inbound_files,
    ledger.settlement_report_lines, ledger.payout_status_lines, ledger.bank_statement_lines,
    ledger.reconciliation_breaks, ledger.reconciliation_expectations,
    ledger.reconciliation_events TO ledgerline_app;
GRANT UPDATE (require_reconciled_settlement, updated_at, updated_by_api_key_id)
    ON ledger.reconciliation_settings TO ledgerline_app;
GRANT UPDATE (currency, business_date, format_version, line_count, total_minor, reference,
              payout_file_id, opening_balance_minor, closing_balance_minor, status, reject_reason,
              reject_detail, parsed_at, reconciled_at, rejected_at)
    ON ledger.inbound_files TO ledgerline_app;
GRANT UPDATE (classification, matched_item_id, classified_at)
    ON ledger.settlement_report_lines TO ledgerline_app;
GRANT UPDATE (classification, classified_at) ON ledger.payout_status_lines TO ledgerline_app;
GRANT UPDATE (classification, matched_batch_id, matched_payout_id, transaction_id, late,
              classified_at)
    ON ledger.bank_statement_lines TO ledgerline_app;
GRANT UPDATE (status, resolution, resolution_note, adjustment_transaction_id, resolved_at,
              resolved_by_api_key_id)
    ON ledger.reconciliation_breaks TO ledgerline_app;
GRANT UPDATE (status, break_id, updated_at) ON ledger.reconciliation_expectations TO ledgerline_app;
