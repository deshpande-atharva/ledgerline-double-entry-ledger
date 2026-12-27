-- Every classification, expectation and break produced by reconciliation records the version of
-- the matching rule set that produced it, so that the same inputs and the same version always give
-- the same classifications. Rows recorded before versioning were produced by the first rule set,
-- 'recon-1'.

ALTER TABLE ledger.settlement_report_lines ADD COLUMN rule_set_version text;
ALTER TABLE ledger.payout_status_lines ADD COLUMN rule_set_version text;
ALTER TABLE ledger.bank_statement_lines ADD COLUMN rule_set_version text;

ALTER TABLE ledger.settlement_report_lines DISABLE TRIGGER settlement_report_lines_guarded;
ALTER TABLE ledger.payout_status_lines DISABLE TRIGGER payout_status_lines_guarded;
ALTER TABLE ledger.bank_statement_lines DISABLE TRIGGER bank_statement_lines_guarded;
UPDATE ledger.settlement_report_lines SET rule_set_version = 'recon-1'
    WHERE classification IS NOT NULL;
UPDATE ledger.payout_status_lines SET rule_set_version = 'recon-1'
    WHERE classification IS NOT NULL;
UPDATE ledger.bank_statement_lines SET rule_set_version = 'recon-1'
    WHERE classification IS NOT NULL;
ALTER TABLE ledger.settlement_report_lines ENABLE TRIGGER settlement_report_lines_guarded;
ALTER TABLE ledger.payout_status_lines ENABLE TRIGGER payout_status_lines_guarded;
ALTER TABLE ledger.bank_statement_lines ENABLE TRIGGER bank_statement_lines_guarded;

-- A staged line is unclassified until its file is reconciled, so its rule set version is set
-- exactly when its classification is.
ALTER TABLE ledger.settlement_report_lines ADD CONSTRAINT settlement_report_lines_rule_set
    CHECK ((classification IS NULL) = (rule_set_version IS NULL)
           AND rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$');
ALTER TABLE ledger.payout_status_lines ADD CONSTRAINT payout_status_lines_rule_set
    CHECK ((classification IS NULL) = (rule_set_version IS NULL)
           AND rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$');
ALTER TABLE ledger.bank_statement_lines ADD CONSTRAINT bank_statement_lines_rule_set
    CHECK ((classification IS NULL) = (rule_set_version IS NULL)
           AND rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$');

DROP TRIGGER settlement_report_lines_guarded ON ledger.settlement_report_lines;
DROP TRIGGER payout_status_lines_guarded ON ledger.payout_status_lines;
DROP TRIGGER bank_statement_lines_guarded ON ledger.bank_statement_lines;
CREATE TRIGGER settlement_report_lines_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.settlement_report_lines
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line(
        'classification', 'matched_item_id', 'classified_at', 'rule_set_version');
CREATE TRIGGER payout_status_lines_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.payout_status_lines
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line(
        'classification', 'classified_at', 'rule_set_version');
CREATE TRIGGER bank_statement_lines_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.bank_statement_lines
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line(
        'classification', 'matched_batch_id', 'matched_payout_id', 'transaction_id', 'late',
        'classified_at', 'rule_set_version');

ALTER TABLE ledger.reconciliation_breaks
    ADD COLUMN rule_set_version text NOT NULL DEFAULT 'recon-1'
        CHECK (rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$');
ALTER TABLE ledger.reconciliation_breaks ALTER COLUMN rule_set_version DROP DEFAULT;
ALTER TABLE ledger.reconciliation_expectations
    ADD COLUMN rule_set_version text NOT NULL DEFAULT 'recon-1'
        CHECK (rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$');
ALTER TABLE ledger.reconciliation_expectations ALTER COLUMN rule_set_version DROP DEFAULT;

COMMENT ON COLUMN ledger.settlement_report_lines.rule_set_version IS
    'The reconciliation rule set that classified the line; NULL while unclassified.';
COMMENT ON COLUMN ledger.payout_status_lines.rule_set_version IS
    'The reconciliation rule set that classified the line; NULL while unclassified.';
COMMENT ON COLUMN ledger.bank_statement_lines.rule_set_version IS
    'The reconciliation rule set that classified the line; NULL while unclassified.';
COMMENT ON COLUMN ledger.reconciliation_breaks.rule_set_version IS
    'The reconciliation rule set that opened the break; immutable.';
COMMENT ON COLUMN ledger.reconciliation_expectations.rule_set_version IS
    'The reconciliation rule set that recorded the expectation; immutable.';

GRANT UPDATE (rule_set_version) ON ledger.settlement_report_lines, ledger.payout_status_lines,
    ledger.bank_statement_lines TO ledgerline_app;
