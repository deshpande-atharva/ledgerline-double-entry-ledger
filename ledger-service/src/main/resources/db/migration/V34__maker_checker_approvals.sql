-- Maker-checker approvals. An adjustment of a protected account, the write-off of a bank statement
-- break and the manual match of an ambiguous statement line take effect only through an approval
-- request that one API key proposes and a different key approves. Approving executes the action in
-- the approval's own transaction, so an approval is never left APPROVED without its effect.

ALTER TABLE ledger.api_keys
    DROP CONSTRAINT api_keys_scopes_valid,
    ADD CONSTRAINT api_keys_scopes_valid CHECK (
        cardinality(scopes) > 0
        AND scopes <@ ARRAY['ledger:read', 'ledger:post', 'ledger:admin', 'ledger:approve']::text[]);

CREATE TABLE ledger.approval_requests (
    id                      uuid        PRIMARY KEY,
    ledger_id               uuid        NOT NULL REFERENCES ledger.ledgers (id),
    action                  text        NOT NULL,
    payload                 jsonb       NOT NULL,
    reason                  text        NOT NULL,
    break_id                uuid        REFERENCES ledger.reconciliation_breaks (id),
    candidate_id            uuid        REFERENCES ledger.reconciliation_match_candidates (id),
    rule_set_version        text,
    requested_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    status                  text        NOT NULL DEFAULT 'PROPOSED',
    expires_at              timestamptz NOT NULL,
    decided_by_api_key_id   uuid        REFERENCES ledger.api_keys (id),
    decided_at              timestamptz,
    decision_note           text,
    executed_transaction_id uuid,
    executed_match_id       uuid,
    executed_at             timestamptz,
    created_at              timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT approval_requests_action
        CHECK (action IN ('ADJUSTMENT', 'WRITE_OFF', 'MANUAL_MATCH')),
    CONSTRAINT approval_requests_status
        CHECK (status IN ('PROPOSED', 'APPROVED', 'REJECTED', 'EXPIRED', 'EXECUTED')),
    CONSTRAINT approval_requests_payload CHECK (
        jsonb_typeof(payload) = 'object' AND octet_length(payload::text) <= 16384),
    CONSTRAINT approval_requests_reason CHECK (length(reason) BETWEEN 1 AND 500),
    CONSTRAINT approval_requests_subject CHECK (
        (action = 'ADJUSTMENT' AND break_id IS NULL AND candidate_id IS NULL)
        OR (action = 'WRITE_OFF' AND break_id IS NOT NULL AND candidate_id IS NULL)
        OR (action = 'MANUAL_MATCH' AND break_id IS NOT NULL AND candidate_id IS NOT NULL)),
    CONSTRAINT approval_requests_rule_set_version CHECK (
        (rule_set_version IS NOT NULL) = (action = 'MANUAL_MATCH')
        AND rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'),
    CONSTRAINT approval_requests_separation CHECK (
        decided_by_api_key_id IS NULL OR decided_by_api_key_id <> requested_by_api_key_id),
    CONSTRAINT approval_requests_expiry CHECK (expires_at > created_at),
    CONSTRAINT approval_requests_decided CHECK (
        (status = 'PROPOSED' AND decided_at IS NULL AND decided_by_api_key_id IS NULL
            AND decision_note IS NULL)
        OR (status = 'EXPIRED' AND decided_at IS NOT NULL AND decided_by_api_key_id IS NULL)
        OR (status IN ('APPROVED', 'REJECTED', 'EXECUTED') AND decided_at IS NOT NULL
            AND decided_by_api_key_id IS NOT NULL)),
    CONSTRAINT approval_requests_note
        CHECK (decision_note IS NULL OR length(decision_note) BETWEEN 1 AND 500),
    CONSTRAINT approval_requests_executed CHECK (
        (status = 'EXECUTED') = (executed_at IS NOT NULL)
        AND (status = 'EXECUTED' OR (executed_transaction_id IS NULL AND executed_match_id IS NULL))
        AND (status <> 'EXECUTED' OR executed_transaction_id IS NOT NULL)
        AND (status <> 'EXECUTED' OR (executed_match_id IS NOT NULL) = (action = 'MANUAL_MATCH'))),
    CONSTRAINT approval_requests_transaction_key UNIQUE (executed_transaction_id),
    CONSTRAINT approval_requests_match_key UNIQUE (executed_match_id)
);

CREATE UNIQUE INDEX approval_requests_one_live_per_break
    ON ledger.approval_requests (break_id)
    WHERE break_id IS NOT NULL AND status IN ('PROPOSED', 'APPROVED', 'EXECUTED');
CREATE INDEX approval_requests_ledger_created
    ON ledger.approval_requests (ledger_id, created_at, id);
CREATE INDEX approval_requests_proposed
    ON ledger.approval_requests (expires_at) WHERE status = 'PROPOSED';

-- Proposed requests are decided once: approved (and then executed in the same transaction),
-- rejected before they expire, or expired after. Executed, rejected and expired requests are final.
CREATE FUNCTION ledger.guard_approval_request() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    mutable text[] := ARRAY['status', 'decided_by_api_key_id', 'decided_at', 'decision_note',
                            'executed_transaction_id', 'executed_match_id', 'executed_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'approval requests are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL171';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PROPOSED' THEN
            RAISE EXCEPTION 'an approval request is created PROPOSED' USING ERRCODE = 'LL171';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'approval request %: only its decision and execution change', OLD.id
            USING ERRCODE = 'LL171';
    END IF;
    IF OLD.status = 'PROPOSED' AND NEW.status IN ('APPROVED', 'REJECTED')
       AND NEW.decided_at < OLD.expires_at AND NEW.executed_at IS NULL THEN
        RETURN NEW;
    END IF;
    IF OLD.status = 'PROPOSED' AND NEW.status = 'EXPIRED' AND NEW.decided_at >= OLD.expires_at THEN
        RETURN NEW;
    END IF;
    IF OLD.status = 'APPROVED' AND NEW.status = 'EXECUTED'
       AND NEW.decided_at = OLD.decided_at
       AND NEW.decided_by_api_key_id = OLD.decided_by_api_key_id
       AND NEW.decision_note IS NOT DISTINCT FROM OLD.decision_note THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'approval request %: % -> % is not allowed', OLD.id, OLD.status, NEW.status
        USING ERRCODE = 'LL171';
END;
$$;

CREATE TRIGGER approval_requests_guarded
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.approval_requests
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_approval_request();
CREATE TRIGGER approval_requests_no_truncate
    BEFORE TRUNCATE ON ledger.approval_requests
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- At commit an approval is never APPROVED (approving executes it), and an executed approval's
-- effect names it: its adjustment transaction, or its manually matched statement line.
CREATE FUNCTION ledger.check_approval_request() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    r record;
BEGIN
    SELECT * INTO r FROM ledger.approval_requests WHERE id = NEW.id;
    IF r.status = 'APPROVED' THEN
        RAISE EXCEPTION 'approval request % was approved without being executed', r.id
            USING ERRCODE = 'LL171';
    END IF;
    IF r.status = 'EXECUTED' AND r.action IN ('ADJUSTMENT', 'WRITE_OFF') AND NOT EXISTS (
        SELECT 1 FROM ledger.ledger_transactions_view t
        WHERE t.id = r.executed_transaction_id AND t.approval_request_id = r.id
          AND t.ledger_id = r.ledger_id AND t.kind = 'ADJUSTMENT' AND t.status = 'POSTED') THEN
        RAISE EXCEPTION 'approval request % names transaction %, which is not its adjustment',
            r.id, r.executed_transaction_id USING ERRCODE = 'LL171';
    END IF;
    IF r.status = 'EXECUTED' AND r.action = 'WRITE_OFF' AND NOT EXISTS (
        SELECT 1 FROM ledger.approved_resolutions_view b
        WHERE b.break_id = r.break_id AND b.resolution = 'WRITTEN_OFF'
          AND b.approval_request_id = r.id
          AND b.adjustment_transaction_id = r.executed_transaction_id) THEN
        RAISE EXCEPTION 'approval request % executed without writing off break %', r.id, r.break_id
            USING ERRCODE = 'LL171';
    END IF;
    IF r.status = 'EXECUTED' AND r.action = 'MANUAL_MATCH' AND NOT EXISTS (
        SELECT 1 FROM ledger.approved_resolutions_view b
        WHERE b.break_id = r.break_id AND b.resolution = 'MATCHED_MANUALLY'
          AND b.approval_request_id = r.id AND b.line_id = r.executed_match_id
          AND b.line_manual_approval_id = r.id
          AND b.line_transaction_id = r.executed_transaction_id) THEN
        RAISE EXCEPTION 'approval request % executed without matching the line of break %', r.id,
            r.break_id USING ERRCODE = 'LL171';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER approval_requests_consistent
    AFTER INSERT OR UPDATE OF status ON ledger.approval_requests
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_approval_request();

CREATE TABLE ledger.approval_events (
    id                  uuid        PRIMARY KEY,
    ledger_id           uuid        NOT NULL REFERENCES ledger.ledgers (id),
    approval_request_id uuid        NOT NULL REFERENCES ledger.approval_requests (id),
    kind                text        NOT NULL,
    status              text        NOT NULL,
    occurred_at         timestamptz NOT NULL,
    CONSTRAINT approval_events_kind CHECK (kind IN ('APPROVAL_REQUESTED', 'APPROVAL_DECIDED')),
    CONSTRAINT approval_events_status CHECK (
        (kind = 'APPROVAL_REQUESTED' AND status = 'PROPOSED')
        OR (kind = 'APPROVAL_DECIDED' AND status IN ('APPROVED', 'REJECTED', 'EXPIRED'))),
    CONSTRAINT approval_events_one_per_status UNIQUE (approval_request_id, status)
);

CREATE TRIGGER approval_events_guarded
    BEFORE UPDATE OR DELETE ON ledger.approval_events
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();
CREATE TRIGGER approval_events_no_truncate
    BEFORE TRUNCATE ON ledger.approval_events
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Every request is published when proposed and when decided.
CREATE FUNCTION ledger.check_approval_event() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    wanted text;
BEGIN
    wanted := CASE WHEN NEW.status = 'EXECUTED' THEN 'APPROVED' ELSE NEW.status END;
    IF NOT EXISTS (SELECT 1 FROM ledger.approval_events e
                   WHERE e.approval_request_id = NEW.id AND e.status = wanted) THEN
        RAISE EXCEPTION 'approval request % is % without its event', NEW.id, NEW.status
            USING ERRCODE = 'LL162';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER approval_requests_event_recorded
    AFTER INSERT OR UPDATE OF status ON ledger.approval_requests
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_approval_event();

-- When protection took effect. Protected adjustments and write-offs recorded before it predate the
-- approval requirement; the verifier checks only those recorded since.
CREATE TABLE ledger.approval_policy (
    id             smallint    PRIMARY KEY CHECK (id = 1),
    protected_from timestamptz NOT NULL
);
INSERT INTO ledger.approval_policy (id, protected_from) VALUES (1, now());
CREATE TRIGGER approval_policy_guarded
    BEFORE UPDATE OR DELETE ON ledger.approval_policy
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();
CREATE TRIGGER approval_policy_no_truncate
    BEFORE TRUNCATE ON ledger.approval_policy
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE VIEW ledger.approval_requests_view AS
SELECT r.id, r.ledger_id, r.action, r.status, r.break_id, r.candidate_id,
       r.requested_by_api_key_id, r.decided_by_api_key_id, r.executed_transaction_id,
       r.executed_match_id
FROM ledger.approval_requests r;

COMMENT ON VIEW ledger.approval_requests_view IS
    'Published by the approvals module: request identity, action, status, subject and effect.';

CREATE VIEW ledger.approval_policy_view AS
SELECT p.protected_from FROM ledger.approval_policy p;

COMMENT ON VIEW ledger.approval_policy_view IS
    'Published by the approvals module: when protected adjustments began to require an approval.';

-- ---------------------------------------------------------------------------------------------
-- Ledger: an ADJUSTMENT that touches bank cash, settlement clearing, payouts in transit or a
-- merchant payable commits only as the effect of an executed approval.
-- ---------------------------------------------------------------------------------------------

ALTER TABLE ledger.ledger_transactions
    ADD COLUMN approval_request_id uuid,
    ADD CONSTRAINT ledger_transactions_approval_kind
        CHECK (approval_request_id IS NULL OR kind = 'ADJUSTMENT'),
    ADD CONSTRAINT ledger_transactions_approval_key UNIQUE (approval_request_id);

CREATE FUNCTION ledger.check_protected_adjustment() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.approval_request_id IS NULL AND NOT EXISTS (
        SELECT 1 FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id
        WHERE e.transaction_id = NEW.id
          AND (a.system_role IN ('BANK_CASH', 'SETTLEMENT_CLEARING', 'PAYOUTS_IN_TRANSIT')
               OR EXISTS (SELECT 1 FROM ledger.merchants_view m
                          WHERE m.payable_account_id = a.id))) THEN
        RETURN NULL;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.approval_request_id AND r.ledger_id = NEW.ledger_id
          AND r.action IN ('ADJUSTMENT', 'WRITE_OFF') AND r.status = 'EXECUTED'
          AND r.executed_transaction_id = NEW.id) THEN
        RAISE EXCEPTION 'adjustment % of a protected account is not the effect of an executed approval',
            NEW.id USING ERRCODE = 'LL170';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_transactions_protected_adjustment
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind = 'ADJUSTMENT')
    EXECUTE FUNCTION ledger.check_protected_adjustment();

CREATE OR REPLACE VIEW ledger.ledger_transactions_view AS
SELECT t.id, t.ledger_id, t.kind, t.status, t.effective_at, t.created_at, t.approval_request_id
FROM ledger.ledger_transactions t;

-- ---------------------------------------------------------------------------------------------
-- Reconciliation: a write-off and a manual match name the executed approval that made them.
-- ---------------------------------------------------------------------------------------------

ALTER TABLE ledger.reconciliation_breaks
    ADD COLUMN approval_request_id uuid,
    DROP CONSTRAINT reconciliation_breaks_resolution,
    ADD CONSTRAINT reconciliation_breaks_resolution CHECK (
        resolution IS NULL OR resolution IN (
            'AUTO_TIMING', 'MATCHED_LATER', 'WRITTEN_OFF', 'EXTERNAL_FIX', 'FALSE_POSITIVE',
            'MATCHED_MANUALLY')),
    ADD CONSTRAINT reconciliation_breaks_matched_manually CHECK (
        resolution IS DISTINCT FROM 'MATCHED_MANUALLY'
        OR (kind = 'AMBIGUOUS_MATCH' AND file_kind = 'BANK_STATEMENT')),
    ADD CONSTRAINT reconciliation_breaks_approval_key UNIQUE (approval_request_id);
ALTER TABLE ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_approved CHECK (
        (approval_request_id IS NOT NULL)
            = coalesce(resolution IN ('WRITTEN_OFF', 'MATCHED_MANUALLY'), false)) NOT VALID;

CREATE OR REPLACE FUNCTION ledger.guard_reconciliation_break() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    mutable text[] := ARRAY['status', 'resolution', 'resolution_note', 'adjustment_transaction_id',
                            'resolved_at', 'resolved_by_api_key_id', 'approval_request_id'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'reconciliation breaks are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'OPEN' OR NEW.approval_request_id IS NOT NULL THEN
            RAISE EXCEPTION 'a break is opened OPEN' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'OPEN' OR NEW.status <> 'RESOLVED'
       OR (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'break %: only an OPEN break is resolved, once', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION ledger.check_break_approval() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.resolution = 'WRITTEN_OFF' AND NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.approval_request_id AND r.action = 'WRITE_OFF' AND r.status = 'EXECUTED'
          AND r.break_id = NEW.id AND r.ledger_id = NEW.ledger_id
          AND r.executed_transaction_id = NEW.adjustment_transaction_id) THEN
        RAISE EXCEPTION 'break % is written off without an executed write-off approval', NEW.id
            USING ERRCODE = 'LL170';
    END IF;
    IF NEW.resolution = 'MATCHED_MANUALLY' AND NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.approval_request_id AND r.action = 'MANUAL_MATCH'
          AND r.status = 'EXECUTED' AND r.break_id = NEW.id AND r.ledger_id = NEW.ledger_id
          AND r.executed_match_id = NEW.line_id) THEN
        RAISE EXCEPTION 'break % is matched manually without an executed manual-match approval',
            NEW.id USING ERRCODE = 'LL170';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER reconciliation_breaks_approval_checked
    AFTER UPDATE OF status ON ledger.reconciliation_breaks
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_break_approval();

-- A statement line classified AMBIGUOUS_MATCH is matched manually once, through an approval, to a
-- deposit or payout; every check of an automatic match applies to it.
ALTER TABLE ledger.bank_statement_lines
    ADD COLUMN manual_approval_id uuid,
    ADD CONSTRAINT bank_statement_lines_manual_match CHECK (
        manual_approval_id IS NULL OR classification IN ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED')),
    ADD CONSTRAINT bank_statement_lines_manual_approval_key UNIQUE (manual_approval_id);

CREATE OR REPLACE FUNCTION ledger.guard_staged_line() RETURNS trigger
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
    IF TG_TABLE_NAME = 'bank_statement_lines' THEN
        IF to_jsonb(OLD) ->> 'classification' = 'AMBIGUOUS_MATCH'
           AND to_jsonb(OLD) ->> 'manual_approval_id' IS NULL
           AND to_jsonb(NEW) ->> 'manual_approval_id' IS NOT NULL
           AND to_jsonb(NEW) ->> 'classification' IN ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED')
           AND file_status = 'RECONCILED'
           AND (to_jsonb(NEW) - mutable - 'manual_approval_id')
               IS NOT DISTINCT FROM (to_jsonb(OLD) - mutable - 'manual_approval_id') THEN
            RETURN NEW;
        END IF;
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

CREATE FUNCTION ledger.check_manual_match_line() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.manual_approval_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.manual_approval_id AND r.action = 'MANUAL_MATCH'
          AND r.status = 'EXECUTED' AND r.executed_match_id = NEW.id
          AND r.executed_transaction_id = NEW.transaction_id) THEN
        RAISE EXCEPTION 'statement line % is matched manually without an executed approval', NEW.id
            USING ERRCODE = 'LL170';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER bank_statement_lines_manual_match_approved
    AFTER UPDATE OF manual_approval_id ON ledger.bank_statement_lines
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_manual_match_line();

CREATE VIEW ledger.approved_resolutions_view AS
SELECT b.id AS break_id, b.ledger_id, b.resolution, b.approval_request_id,
       b.adjustment_transaction_id, b.line_id, l.manual_approval_id AS line_manual_approval_id,
       l.transaction_id AS line_transaction_id
FROM ledger.reconciliation_breaks b
LEFT JOIN ledger.bank_statement_lines l ON l.id = b.line_id
WHERE b.approval_request_id IS NOT NULL;

COMMENT ON VIEW ledger.approved_resolutions_view IS
    'Published by the reconciliation module: breaks resolved through an approval, with the line a manual match classified.';

-- ---------------------------------------------------------------------------------------------
-- Idempotency: proposing and deciding requests are idempotent operations; neither need create a
-- transaction.
-- ---------------------------------------------------------------------------------------------

ALTER TABLE ledger.idempotency_keys
    DROP CONSTRAINT idempotency_keys_operation_valid,
    ADD CONSTRAINT idempotency_keys_operation_valid CHECK (
        operation IN ('POST_TRANSACTION', 'REVERSE_TRANSACTION', 'AUTHORIZE_HOLD', 'CAPTURE_HOLD',
                      'RELEASE_HOLD', 'CONVERT_FX', 'PROPOSE_APPROVAL', 'DECIDE_APPROVAL')),
    DROP CONSTRAINT idempotency_keys_resource_type_valid,
    ADD CONSTRAINT idempotency_keys_resource_type_valid CHECK (
        resource_type IS NULL
        OR resource_type IN ('TRANSACTION', 'HOLD', 'FX_CONVERSION', 'APPROVAL_REQUEST')),
    DROP CONSTRAINT idempotency_keys_completion_consistent,
    ADD CONSTRAINT idempotency_keys_completion_consistent CHECK (
        (completed_at IS NULL AND transaction_id IS NULL AND response_status IS NULL
            AND response_body IS NULL AND resource_type IS NULL AND resource_id IS NULL
            AND response_location IS NULL)
        OR (completed_at IS NOT NULL AND response_status IS NOT NULL AND response_body IS NOT NULL
            AND resource_type IS NOT NULL AND resource_id IS NOT NULL
            AND response_location IS NOT NULL
            AND (transaction_id IS NOT NULL
                 OR operation IN ('RELEASE_HOLD', 'PROPOSE_APPROVAL', 'DECIDE_APPROVAL'))));

-- ---------------------------------------------------------------------------------------------
-- Outbox: ApprovalRequested and ApprovalDecided on ledgerline.approvals.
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
            ('PAYOUT', 'payout_events', 'ledgerline.payouts', 'PayoutCanceled'),
            ('INBOUND_FILE', 'reconciliation_events', 'ledgerline.reconciliation',
                'InboundFileIngested'),
            ('RECONCILIATION_BREAK', 'reconciliation_events', 'ledgerline.reconciliation',
                'ReconciliationBreakOpened'),
            ('RECONCILIATION_BREAK', 'reconciliation_events', 'ledgerline.reconciliation',
                'ReconciliationBreakResolved'),
            ('APPROVAL_REQUEST', 'approval_events', 'ledgerline.approvals', 'ApprovalRequested'),
            ('APPROVAL_REQUEST', 'approval_events', 'ledgerline.approvals', 'ApprovalDecided')));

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
    ELSIF source = 'approval_events' THEN
        aggregate := NEW.approval_request_id;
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

CREATE CONSTRAINT TRIGGER approval_events_outbox_complete
    AFTER INSERT ON ledger.approval_events
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('approval_events');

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
        WHEN 'approval_events' THEN EXISTS (
            SELECT 1 FROM ledger.approval_events e
            WHERE e.id = NEW.source_id AND e.approval_request_id = NEW.aggregate_id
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
-- Privileges.
-- ---------------------------------------------------------------------------------------------

REVOKE ALL ON FUNCTION ledger.guard_approval_request(), ledger.check_approval_request(),
    ledger.check_approval_event(), ledger.check_protected_adjustment(),
    ledger.check_break_approval(), ledger.check_manual_match_line() FROM PUBLIC;

REVOKE ALL ON ledger.approval_requests_view, ledger.approval_policy_view,
    ledger.approved_resolutions_view FROM ledgerline_app;
GRANT SELECT ON ledger.approval_requests_view, ledger.approval_policy_view,
    ledger.approved_resolutions_view TO ledgerline_app;

REVOKE ALL ON ledger.approval_requests, ledger.approval_events, ledger.approval_policy
    FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.approval_requests, ledger.approval_events TO ledgerline_app;
GRANT SELECT ON ledger.approval_policy TO ledgerline_app;
GRANT UPDATE (status, decided_by_api_key_id, decided_at, decision_note, executed_transaction_id,
              executed_match_id, executed_at)
    ON ledger.approval_requests TO ledgerline_app;
GRANT UPDATE (approval_request_id) ON ledger.reconciliation_breaks TO ledgerline_app;
GRANT UPDATE (manual_approval_id) ON ledger.bank_statement_lines TO ledgerline_app;
