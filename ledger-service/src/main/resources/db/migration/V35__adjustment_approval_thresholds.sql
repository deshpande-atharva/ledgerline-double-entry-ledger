-- Every manual ADJUSTMENT needs an executed approval unless its ledger's threshold for a currency
-- exempts it. A threshold is the largest per-currency debit total an adjustment that touches no
-- protected account may post without an approval; with no threshold recorded it is 0, so every
-- adjustment needs an approval. Thresholds are set by the database owner only: the runtime role
-- can read them but never write them, so no API key can relax the control.

ALTER TABLE ledger.approval_policy
    ADD COLUMN all_adjustments_from timestamptz NOT NULL DEFAULT now();

COMMENT ON COLUMN ledger.approval_policy.all_adjustments_from IS
    'When every adjustment above its ledger''s threshold began to require an approval.';

CREATE TABLE ledger.adjustment_thresholds (
    id                         bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    ledger_id                  uuid        NOT NULL REFERENCES ledger.ledgers (id),
    currency                   char(3)     NOT NULL REFERENCES ledger.currencies (code),
    adjustment_threshold_minor bigint      NOT NULL,
    effective_from             timestamptz NOT NULL DEFAULT now(),
    reason                     text        NOT NULL,
    set_by                     text        NOT NULL DEFAULT current_user,
    CONSTRAINT adjustment_thresholds_non_negative CHECK (adjustment_threshold_minor >= 0),
    CONSTRAINT adjustment_thresholds_reason CHECK (btrim(reason) <> ''),
    CONSTRAINT adjustment_thresholds_once UNIQUE (ledger_id, currency, effective_from)
);

COMMENT ON TABLE ledger.adjustment_thresholds IS
    'Append-only history of per-ledger, per-currency adjustment approval thresholds; owner-written.';

CREATE TRIGGER adjustment_thresholds_guarded
    BEFORE UPDATE OR DELETE ON ledger.adjustment_thresholds
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();
CREATE TRIGGER adjustment_thresholds_no_truncate
    BEFORE TRUNCATE ON ledger.adjustment_thresholds
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

REVOKE ALL ON ledger.adjustment_thresholds FROM ledgerline_app;
GRANT SELECT ON ledger.adjustment_thresholds TO ledgerline_app;

CREATE OR REPLACE VIEW ledger.approval_policy_view AS
SELECT p.protected_from, p.all_adjustments_from FROM ledger.approval_policy p;

COMMENT ON VIEW ledger.approval_policy_view IS
    'Published by the approvals module: when protected adjustments, and then every adjustment above '
    'its threshold, began to require an approval.';

CREATE VIEW ledger.adjustment_thresholds_view AS
SELECT t.ledger_id, t.currency, t.adjustment_threshold_minor, t.effective_from
FROM ledger.adjustment_thresholds t;

COMMENT ON VIEW ledger.adjustment_thresholds_view IS
    'Published by the approvals module: adjustment approval thresholds and when each took effect.';

REVOKE ALL ON ledger.adjustment_thresholds_view FROM ledgerline_app;
GRANT SELECT ON ledger.adjustment_thresholds_view TO ledgerline_app;

CREATE FUNCTION ledger.adjustment_threshold_at(p_ledger uuid, p_currency char(3), p_at timestamptz)
    RETURNS bigint
    LANGUAGE sql STABLE AS
$$
SELECT coalesce((SELECT t.adjustment_threshold_minor FROM ledger.adjustment_thresholds_view t
                 WHERE t.ledger_id = p_ledger AND t.currency = p_currency
                   AND t.effective_from <= p_at
                 ORDER BY t.effective_from DESC LIMIT 1), 0);
$$;

CREATE OR REPLACE FUNCTION ledger.check_protected_adjustment() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.approval_request_id IS NOT NULL THEN
        IF NOT EXISTS (
            SELECT 1 FROM ledger.approval_requests_view r
            WHERE r.id = NEW.approval_request_id AND r.ledger_id = NEW.ledger_id
              AND r.action IN ('ADJUSTMENT', 'WRITE_OFF') AND r.status = 'EXECUTED'
              AND r.executed_transaction_id = NEW.id) THEN
            RAISE EXCEPTION 'adjustment % is not the effect of an executed approval', NEW.id
                USING ERRCODE = 'LL170';
        END IF;
        RETURN NULL;
    END IF;
    IF EXISTS (
        SELECT 1 FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id
        WHERE e.transaction_id = NEW.id
          AND (a.system_role IN ('BANK_CASH', 'SETTLEMENT_CLEARING', 'PAYOUTS_IN_TRANSIT')
               OR EXISTS (SELECT 1 FROM ledger.merchants_view m
                          WHERE m.payable_account_id = a.id))) THEN
        RAISE EXCEPTION 'adjustment % of a protected account is not the effect of an executed approval',
            NEW.id USING ERRCODE = 'LL170';
    END IF;
    IF EXISTS (
        SELECT 1 FROM ledger.entries e
        WHERE e.transaction_id = NEW.id AND e.direction = 'DEBIT'
        GROUP BY e.currency
        HAVING sum(e.amount_minor)
               > ledger.adjustment_threshold_at(NEW.ledger_id, e.currency, NEW.created_at)) THEN
        RAISE EXCEPTION 'adjustment % exceeds its ledger''s approval threshold and is not the effect of an executed approval',
            NEW.id USING ERRCODE = 'LL170';
    END IF;
    RETURN NULL;
END;
$$;
