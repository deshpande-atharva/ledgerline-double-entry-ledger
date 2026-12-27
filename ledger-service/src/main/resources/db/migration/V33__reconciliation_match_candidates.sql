-- Matching of lines whose reference leads nowhere: a line with candidates that cannot be matched
-- automatically is classified AMBIGUOUS_MATCH and opens an AMBIGUOUS_MATCH break, and the
-- candidates are stored with the break.

ALTER TABLE ledger.bank_statement_lines
    DROP CONSTRAINT bank_statement_lines_classification,
    ADD CONSTRAINT bank_statement_lines_classification CHECK (
        classification IS NULL OR classification IN (
            'DEPOSIT_MATCHED', 'PAYOUT_MATCHED', 'FEE_MATCHED', 'DEPOSIT_AMOUNT_MISMATCH',
            'DEPOSIT_SPLIT', 'PAYOUT_AMOUNT_MISMATCH', 'PAYOUT_NOT_PAID', 'UNEXPECTED_CREDIT',
            'UNEXPECTED_DEBIT', 'UNEXPLAINED_FEE', 'DUPLICATE_LINE', 'AMBIGUOUS_MATCH'));

ALTER TABLE ledger.settlement_report_lines
    DROP CONSTRAINT settlement_report_lines_classification,
    ADD CONSTRAINT settlement_report_lines_classification CHECK (
        classification IS NULL OR classification IN (
            'MATCHED', 'UNEXPECTED_IN_REPORT', 'DUPLICATE_IN_REPORT', 'AMOUNT_MISMATCH',
            'FEE_MISMATCH', 'CURRENCY_MISMATCH', 'TIMING', 'AMBIGUOUS_MATCH'));

ALTER TABLE ledger.reconciliation_breaks
    DROP CONSTRAINT reconciliation_breaks_kind,
    ADD CONSTRAINT reconciliation_breaks_kind CHECK (
        (file_kind = 'SETTLEMENT_REPORT' AND kind IN (
            'MISSING_IN_REPORT', 'UNEXPECTED_IN_REPORT', 'DUPLICATE_IN_REPORT', 'AMOUNT_MISMATCH',
            'FEE_MISMATCH', 'CURRENCY_MISMATCH', 'TIMING', 'AMBIGUOUS_MATCH'))
        OR (file_kind = 'PAYOUT_STATUS' AND kind IN (
            'AMOUNT_MISMATCH', 'MISSING_IN_STATUS', 'UNEXPECTED_IN_STATUS', 'DUPLICATE_IN_STATUS',
            'OUTCOME_CONFLICT'))
        OR (file_kind = 'BANK_STATEMENT' AND kind IN (
            'MISSING_DEPOSIT', 'DEPOSIT_AMOUNT_MISMATCH', 'DEPOSIT_SPLIT', 'MISSING_PAYOUT_DEBIT',
            'PAYOUT_AMOUNT_MISMATCH', 'PAYOUT_NOT_PAID', 'UNEXPECTED_CREDIT', 'UNEXPECTED_DEBIT',
            'UNEXPLAINED_FEE', 'DUPLICATE_LINE', 'CASH_BALANCE_DIFFERENCE', 'AMBIGUOUS_MATCH'))),
    ADD CONSTRAINT reconciliation_breaks_ambiguous CHECK (
        kind <> 'AMBIGUOUS_MATCH'
        OR (subject_type IN ('STATEMENT_LINE', 'REPORT_LINE') AND line_id IS NOT NULL
            AND subject_id = line_id));

CREATE TABLE ledger.reconciliation_match_candidates (
    id               uuid        PRIMARY KEY,
    break_id         uuid        NOT NULL REFERENCES ledger.reconciliation_breaks (id),
    rank             smallint    NOT NULL,
    pass             text        NOT NULL,
    subject_type     text        NOT NULL,
    subject_ids      uuid[]      NOT NULL,
    amount_minor     bigint      NOT NULL,
    score            jsonb       NOT NULL,
    rule_set_version text        NOT NULL,
    created_at       timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT reconciliation_match_candidates_rank_key UNIQUE (break_id, rank),
    CONSTRAINT reconciliation_match_candidates_rank CHECK (rank BETWEEN 1 AND 100),
    CONSTRAINT reconciliation_match_candidates_pass CHECK (pass IN ('COMPOSITE', 'MANY_TO_ONE')),
    CONSTRAINT reconciliation_match_candidates_subject_type
        CHECK (subject_type IN ('SETTLEMENT_ITEM', 'SETTLEMENT_BATCH', 'PAYOUT')),
    CONSTRAINT reconciliation_match_candidates_subjects CHECK (
        cardinality(subject_ids) BETWEEN 1 AND 3 AND array_position(subject_ids, NULL) IS NULL
        AND (pass = 'COMPOSITE') = (cardinality(subject_ids) = 1)),
    CONSTRAINT reconciliation_match_candidates_score CHECK (jsonb_typeof(score) = 'object'),
    CONSTRAINT reconciliation_match_candidates_rule_set_version
        CHECK (rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$')
);

CREATE INDEX reconciliation_match_candidates_subjects
    ON ledger.reconciliation_match_candidates USING gin (subject_ids);

COMMENT ON TABLE ledger.reconciliation_match_candidates IS
    'Candidates of an AMBIGUOUS_MATCH break, ranked; append-only.';

-- A candidate belongs to an open AMBIGUOUS_MATCH break of the same rule set, names distinct
-- subjects, and never changes.
CREATE FUNCTION ledger.guard_match_candidate() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    brk ledger.reconciliation_breaks%ROWTYPE;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'match candidates are retained unchanged; % rejected', TG_OP
            USING ERRCODE = 'LL160';
    END IF;
    SELECT * INTO brk FROM ledger.reconciliation_breaks WHERE id = NEW.break_id;
    IF brk.kind IS DISTINCT FROM 'AMBIGUOUS_MATCH' OR brk.status <> 'OPEN'
       OR brk.rule_set_version <> NEW.rule_set_version THEN
        RAISE EXCEPTION 'candidate %: break % is not an open AMBIGUOUS_MATCH break of rule set %',
            NEW.id, NEW.break_id, NEW.rule_set_version USING ERRCODE = 'LL160';
    END IF;
    IF (SELECT count(DISTINCT s) FROM unnest(NEW.subject_ids) s) <> cardinality(NEW.subject_ids)
    THEN
        RAISE EXCEPTION 'candidate %: subjects repeat', NEW.id USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER reconciliation_match_candidates_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.reconciliation_match_candidates
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_match_candidate();
CREATE TRIGGER reconciliation_match_candidates_no_truncate
    BEFORE TRUNCATE ON ledger.reconciliation_match_candidates
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- An AMBIGUOUS_MATCH break commits with at least one stored candidate.
CREATE FUNCTION ledger.check_ambiguous_break_candidates() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM ledger.reconciliation_match_candidates c
                   WHERE c.break_id = NEW.id) THEN
        RAISE EXCEPTION 'AMBIGUOUS_MATCH break % has no stored candidate', NEW.id
            USING ERRCODE = 'LL160';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER reconciliation_breaks_ambiguous_candidates
    AFTER INSERT ON ledger.reconciliation_breaks
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind = 'AMBIGUOUS_MATCH')
    EXECUTE FUNCTION ledger.check_ambiguous_break_candidates();

REVOKE ALL ON FUNCTION ledger.guard_match_candidate(), ledger.check_ambiguous_break_candidates()
    FROM PUBLIC;
GRANT SELECT, INSERT ON ledger.reconciliation_match_candidates TO ledgerline_app;
