-- The runtime role may change only the running sums, the version and the update time of a balance
-- row. normal_balance and allow_negative are copies of the account's values that the no-negative
-- CHECK reads; they are bound to the account row by account_balances_account_fk, and with this
-- column-level grant the runtime role cannot even attempt to change them.
REVOKE UPDATE ON ledger.account_balances FROM ledgerline_app;
GRANT UPDATE (posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at)
    ON ledger.account_balances TO ledgerline_app;
