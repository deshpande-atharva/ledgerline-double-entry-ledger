-- Read-only views through which the settlement and payments modules read the ledger and payment
-- tables they do not own: the settlement reader of captured and refunded card movements, and the
-- payments and settlement verifier queries. Each view projects the columns those readers use, one
-- row per row of its table, so that query plans are unchanged.

CREATE VIEW ledger.ledger_transactions_view AS
SELECT t.id, t.ledger_id, t.kind, t.status, t.effective_at
FROM ledger.ledger_transactions t;

CREATE VIEW ledger.entries_view AS
SELECT e.id, e.transaction_id, e.account_id, e.currency, e.direction, e.amount_minor, e.status
FROM ledger.entries e;

CREATE VIEW ledger.holds_view AS
SELECT h.id, h.ledger_id, h.state, h.currency, h.source_account_id, h.destination_account_id,
       h.authorized_amount_minor, h.captured_amount_minor, h.managed_by
FROM ledger.holds h;

CREATE VIEW ledger.accounts_view AS
SELECT a.id, a.ledger_id, a.code, a.type, a.normal_balance, a.currency, a.system_role
FROM ledger.accounts a;

COMMENT ON VIEW ledger.ledger_transactions_view IS
    'Published by the ledger module: transaction identity, kind, status and effective time.';
COMMENT ON VIEW ledger.entries_view IS
    'Published by the ledger module: entries with their account, side, amount and status.';
COMMENT ON VIEW ledger.holds_view IS
    'Published by the ledger module: holds with their state, accounts, amounts and manager.';
COMMENT ON VIEW ledger.accounts_view IS
    'Published by the ledger module: account identity, type, currency and system role.';

CREATE VIEW ledger.payment_intents_view AS
SELECT p.id, p.ledger_id, p.processor_id, p.method, p.captured_amount_minor,
       p.capture_transaction_id
FROM ledger.payment_intents p;

CREATE VIEW ledger.payment_refunds_view AS
SELECT r.id, r.payment_id, r.amount_minor, r.status, r.refund_transaction_id
FROM ledger.payment_refunds r;

CREATE VIEW ledger.processors_view AS
SELECT p.id, p.ledger_id, p.code, p.integration_id, p.receivable_account_id
FROM ledger.processors p;

CREATE VIEW ledger.processor_integrations_view AS
SELECT i.id, i.code
FROM ledger.processor_integrations i;

COMMENT ON VIEW ledger.payment_intents_view IS
    'Published by the payments module: payment method, processor and capture.';
COMMENT ON VIEW ledger.payment_refunds_view IS
    'Published by the payments module: refunds with their status and refund transaction.';
COMMENT ON VIEW ledger.processors_view IS
    'Published by the payments module: per-ledger processors and their receivable accounts.';
COMMENT ON VIEW ledger.processor_integrations_view IS
    'Published by the payments module: processor integration codes.';

-- Default privileges grant INSERT on every new relation, and a view over one table is
-- automatically updatable: the published views are made read-only explicitly.
REVOKE ALL ON ledger.ledger_transactions_view, ledger.entries_view, ledger.holds_view,
    ledger.accounts_view, ledger.payment_intents_view, ledger.payment_refunds_view,
    ledger.processors_view, ledger.processor_integrations_view FROM ledgerline_app;
GRANT SELECT ON ledger.ledger_transactions_view, ledger.entries_view, ledger.holds_view,
    ledger.accounts_view, ledger.payment_intents_view, ledger.payment_refunds_view,
    ledger.processors_view, ledger.processor_integrations_view TO ledgerline_app;
