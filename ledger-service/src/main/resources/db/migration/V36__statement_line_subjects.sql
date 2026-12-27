-- A matched deposit or payout-debit statement line may stand for several settlement batches or
-- several payouts whose amounts sum to the line. Every subject a line is matched to is recorded
-- here, for single and multi-subject matches alike, and a subject is recorded at most once, so no
-- batch or payout is matched by two lines. Bank cash is still posted once per line.

CREATE TABLE ledger.bank_statement_line_subjects (
    line_id      uuid   NOT NULL REFERENCES ledger.bank_statement_lines (id),
    subject_type text   NOT NULL,
    subject_id   uuid   NOT NULL,
    amount_minor bigint NOT NULL,
    CONSTRAINT bank_statement_line_subjects_key PRIMARY KEY (subject_type, subject_id),
    CONSTRAINT bank_statement_line_subjects_type CHECK (subject_type IN ('SETTLEMENT_BATCH', 'PAYOUT')),
    CONSTRAINT bank_statement_line_subjects_amount CHECK (amount_minor <> 0)
);

CREATE INDEX bank_statement_line_subjects_line ON ledger.bank_statement_line_subjects (line_id);

COMMENT ON TABLE ledger.bank_statement_line_subjects IS
    'The settlement batches or payouts each matched statement line stands for; each at most once.';

-- The retention guard read NEW.ledger_id in the same condition as its table-name test, which
-- PL/pgSQL does not short-circuit: on a guarded table without a ledger_id column an update or
-- delete failed with an undefined-column error instead of LL160. The table is tested first now.
CREATE OR REPLACE FUNCTION ledger.guard_reconciliation_record() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF TG_TABLE_NAME = 'reconciliation_settings' AND TG_OP = 'UPDATE' THEN
        IF NEW.ledger_id = OLD.ledger_id THEN
            RETURN NEW;
        END IF;
    END IF;
    RAISE EXCEPTION '% rows are retained unchanged; % rejected', TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'LL160';
END;
$$;

CREATE TRIGGER bank_statement_line_subjects_guarded
    BEFORE UPDATE OR DELETE ON ledger.bank_statement_line_subjects
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();
CREATE TRIGGER bank_statement_line_subjects_no_truncate
    BEFORE TRUNCATE ON ledger.bank_statement_line_subjects
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

INSERT INTO ledger.bank_statement_line_subjects (line_id, subject_type, subject_id, amount_minor)
SELECT l.id, 'SETTLEMENT_BATCH', l.matched_batch_id, l.amount_minor
FROM ledger.bank_statement_lines l WHERE l.matched_batch_id IS NOT NULL
UNION ALL
SELECT l.id, 'PAYOUT', l.matched_payout_id, l.amount_minor
FROM ledger.bank_statement_lines l WHERE l.matched_payout_id IS NOT NULL;

-- A line matched to a single subject names it in matched_batch_id or matched_payout_id; that
-- subject is recorded with the line's amount as soon as it is named. A multi-subject line names
-- none, and its subjects are recorded explicitly.
CREATE FUNCTION ledger.record_statement_line_subject() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    subject_kind text := CASE WHEN NEW.matched_batch_id IS NOT NULL THEN 'SETTLEMENT_BATCH' ELSE 'PAYOUT' END;
    subject      uuid := coalesce(NEW.matched_batch_id, NEW.matched_payout_id);
BEGIN
    IF NOT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects s
                   WHERE s.subject_type = subject_kind AND s.subject_id = subject AND s.line_id = NEW.id) THEN
        INSERT INTO ledger.bank_statement_line_subjects (line_id, subject_type, subject_id, amount_minor)
        VALUES (NEW.id, subject_kind, subject, NEW.amount_minor);
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER bank_statement_lines_subject_recorded
    AFTER INSERT OR UPDATE OF matched_batch_id, matched_payout_id ON ledger.bank_statement_lines
    FOR EACH ROW WHEN (NEW.matched_batch_id IS NOT NULL OR NEW.matched_payout_id IS NOT NULL)
    EXECUTE FUNCTION ledger.record_statement_line_subject();

ALTER TABLE ledger.bank_statement_lines
    DROP CONSTRAINT bank_statement_lines_deposit,
    DROP CONSTRAINT bank_statement_lines_payout,
    ADD CONSTRAINT bank_statement_lines_deposit
        CHECK (matched_batch_id IS NULL OR classification = 'DEPOSIT_MATCHED'),
    ADD CONSTRAINT bank_statement_lines_payout
        CHECK (matched_payout_id IS NULL OR classification = 'PAYOUT_MATCHED');

-- A bank reconciliation transaction belongs to exactly one matched line and moves exactly that
-- line's amount; a matched deposit or payout-debit line stands for subjects of its kind whose
-- amounts sum to the line, each a closed batch's net or a paid payout's amount.
CREATE OR REPLACE FUNCTION ledger.check_bank_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    txn       record;
    line      record;
    lines     bigint;
    cash      uuid;
    other     uuid;
    expected  text;
    line_kind text;
    subjects  bigint;
    foreign_  bigint;
    total     bigint;
    amount    bigint;
    diffs     bigint;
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
    IF line.classification IN ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED') THEN
        line_kind := CASE line.classification WHEN 'DEPOSIT_MATCHED' THEN 'SETTLEMENT_BATCH' ELSE 'PAYOUT' END;
        SELECT count(*), count(*) FILTER (WHERE s.subject_type <> line_kind), coalesce(sum(s.amount_minor), 0)
        INTO subjects, foreign_, total
        FROM ledger.bank_statement_line_subjects s WHERE s.line_id = line.id;
        IF subjects = 0 OR foreign_ > 0 OR total <> line.amount_minor THEN
            RAISE EXCEPTION 'statement line % is not matched to % subjects summing to its amount',
                line.id, line_kind USING ERRCODE = 'LL161';
        END IF;
        IF coalesce(line.matched_batch_id, line.matched_payout_id) IS NOT NULL AND (
               subjects <> 1 OR NOT EXISTS (
                   SELECT 1 FROM ledger.bank_statement_line_subjects s
                   WHERE s.line_id = line.id
                     AND s.subject_id = coalesce(line.matched_batch_id, line.matched_payout_id))) THEN
            RAISE EXCEPTION 'statement line % names a subject that is not its only subject', line.id
                USING ERRCODE = 'LL161';
        END IF;
    END IF;
    IF line.classification = 'DEPOSIT_MATCHED' AND EXISTS (
        SELECT 1 FROM ledger.bank_statement_line_subjects s
        WHERE s.line_id = line.id AND NOT EXISTS (
            SELECT 1 FROM ledger.settlement_batches_view b
            WHERE b.id = s.subject_id AND b.status = 'CLOSED' AND b.ledger_id = line.ledger_id
              AND b.currency = line.currency AND b.net_minor = s.amount_minor)) THEN
        RAISE EXCEPTION 'statement line % does not deposit the net of closed batches it names', line.id
            USING ERRCODE = 'LL161';
    END IF;
    IF line.classification = 'PAYOUT_MATCHED' AND EXISTS (
        SELECT 1 FROM ledger.bank_statement_line_subjects s
        WHERE s.line_id = line.id AND NOT EXISTS (
            SELECT 1 FROM ledger.payouts_view p
            WHERE p.id = s.subject_id AND p.status = 'PAID' AND p.ledger_id = line.ledger_id
              AND p.currency = line.currency AND p.amount_minor = -s.amount_minor)) THEN
        RAISE EXCEPTION 'statement line % does not debit PAID payouts it names', line.id
            USING ERRCODE = 'LL161';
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

-- A recorded subject belongs to a line matched, by the end of the transaction, to a bank
-- transaction that the check above accepts.
CREATE FUNCTION ledger.check_statement_line_subject() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    txn uuid;
BEGIN
    SELECT l.transaction_id INTO txn FROM ledger.bank_statement_lines l
    WHERE l.id = NEW.line_id
      AND l.classification = CASE NEW.subject_type
          WHEN 'SETTLEMENT_BATCH' THEN 'DEPOSIT_MATCHED' ELSE 'PAYOUT_MATCHED' END;
    IF txn IS NULL THEN
        RAISE EXCEPTION 'subject % of statement line % is recorded for a line not matched to it',
            NEW.subject_id, NEW.line_id USING ERRCODE = 'LL161';
    END IF;
    PERFORM ledger.check_bank_transaction(txn);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER bank_statement_line_subjects_consistent
    AFTER INSERT ON ledger.bank_statement_line_subjects
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_statement_line_subject();

REVOKE ALL ON FUNCTION ledger.record_statement_line_subject(),
    ledger.check_statement_line_subject() FROM PUBLIC;

REVOKE ALL ON ledger.bank_statement_line_subjects FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.bank_statement_line_subjects TO ledgerline_app;
