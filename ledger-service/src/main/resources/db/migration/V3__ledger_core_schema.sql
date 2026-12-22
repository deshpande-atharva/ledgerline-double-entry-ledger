CREATE TABLE ledger.ledgers (
    id               uuid        PRIMARY KEY,
    name             text        NOT NULL,
    default_currency char(3)     NOT NULL REFERENCES ledger.currencies (code),
    created_at       timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT ledgers_name_not_blank CHECK (length(btrim(name)) > 0)
);

CREATE TABLE ledger.accounts (
    id             uuid        PRIMARY KEY,
    ledger_id      uuid        NOT NULL REFERENCES ledger.ledgers (id),
    code           text        NOT NULL,
    name           text        NOT NULL,
    type           text        NOT NULL,
    normal_balance text        NOT NULL,
    currency       char(3)     NOT NULL REFERENCES ledger.currencies (code),
    allow_negative boolean     NOT NULL,
    created_at     timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT accounts_code_format CHECK (code ~ '^[A-Z0-9][A-Z0-9_.-]{0,63}$'),
    CONSTRAINT accounts_name_not_blank CHECK (length(btrim(name)) > 0),
    CONSTRAINT accounts_type_valid CHECK (type IN ('ASSET', 'LIABILITY', 'EQUITY', 'REVENUE', 'EXPENSE')),
    CONSTRAINT accounts_normal_balance_valid CHECK (normal_balance IN ('DEBIT', 'CREDIT')),
    CONSTRAINT accounts_ledger_code_key UNIQUE (ledger_id, code),
    -- Composite targets: entries reference (id, ledger_id, currency) so that an entry can only
    -- book to an account of the same ledger and currency; balances reference
    -- (id, normal_balance, allow_negative) so the no-negative check can be declarative.
    CONSTRAINT accounts_id_ledger_currency_key UNIQUE (id, ledger_id, currency),
    CONSTRAINT accounts_id_normal_allow_negative_key UNIQUE (id, normal_balance, allow_negative)
);

CREATE TABLE ledger.ledger_transactions (
    id           uuid        PRIMARY KEY,
    ledger_id    uuid        NOT NULL REFERENCES ledger.ledgers (id),
    status       text        NOT NULL,
    description  text,
    effective_at timestamptz NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    booking_seq  bigint      GENERATED ALWAYS AS IDENTITY,
    CONSTRAINT ledger_transactions_status_valid CHECK (status IN ('PENDING', 'POSTED', 'ARCHIVED')),
    CONSTRAINT ledger_transactions_booking_seq_key UNIQUE (booking_seq),
    -- Composite target so each entry carries its transaction's ledger and effective time.
    CONSTRAINT ledger_transactions_id_ledger_effective_key UNIQUE (id, ledger_id, effective_at)
);

COMMENT ON COLUMN ledger.ledger_transactions.booking_seq IS
    'Booking order. Not commit order: values can commit out of order and have gaps. Never use as a commit watermark.';

CREATE TABLE ledger.entries (
    id              uuid        PRIMARY KEY,
    transaction_id  uuid        NOT NULL,
    ledger_id       uuid        NOT NULL,
    account_id      uuid        NOT NULL,
    currency        char(3)     NOT NULL,
    direction       text        NOT NULL,
    amount_minor    bigint      NOT NULL,
    status          text        NOT NULL,
    effective_at    timestamptz NOT NULL,
    account_version bigint      NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT entries_direction_valid CHECK (direction IN ('DEBIT', 'CREDIT')),
    CONSTRAINT entries_amount_positive CHECK (amount_minor > 0),
    CONSTRAINT entries_status_valid CHECK (status IN ('PENDING', 'POSTED', 'DISCARDED')),
    CONSTRAINT entries_account_version_positive CHECK (account_version > 0),
    CONSTRAINT entries_transaction_fk FOREIGN KEY (transaction_id, ledger_id, effective_at)
        REFERENCES ledger.ledger_transactions (id, ledger_id, effective_at),
    CONSTRAINT entries_account_fk FOREIGN KEY (account_id, ledger_id, currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT entries_account_version_key UNIQUE (account_id, account_version)
);

CREATE INDEX entries_transaction_id_idx ON ledger.entries (transaction_id);
CREATE INDEX entries_account_effective_idx ON ledger.entries (account_id, effective_at);

CREATE TABLE ledger.account_balances (
    account_id      uuid        PRIMARY KEY,
    normal_balance  text        NOT NULL,
    allow_negative  boolean     NOT NULL,
    posted_debits   bigint      NOT NULL DEFAULT 0,
    posted_credits  bigint      NOT NULL DEFAULT 0,
    pending_debits  bigint      NOT NULL DEFAULT 0,
    pending_credits bigint      NOT NULL DEFAULT 0,
    version         bigint      NOT NULL DEFAULT 0,
    updated_at      timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT account_balances_account_fk FOREIGN KEY (account_id, normal_balance, allow_negative)
        REFERENCES ledger.accounts (id, normal_balance, allow_negative),
    CONSTRAINT account_balances_sums_non_negative CHECK (
        posted_debits >= 0 AND posted_credits >= 0 AND pending_debits >= 0 AND pending_credits >= 0),
    CONSTRAINT account_balances_version_non_negative CHECK (version >= 0),
    CONSTRAINT account_balances_available_non_negative CHECK (
        allow_negative
        OR CASE normal_balance
               WHEN 'CREDIT' THEN posted_credits - posted_debits - pending_debits
               ELSE posted_debits - posted_credits - pending_credits
           END >= 0)
);

REVOKE ALL ON ledger.ledgers, ledger.accounts, ledger.ledger_transactions, ledger.entries,
    ledger.account_balances FROM ledgerline_app;

GRANT SELECT, INSERT ON ledger.ledgers TO ledgerline_app;
GRANT SELECT, INSERT ON ledger.accounts TO ledgerline_app;
GRANT SELECT, INSERT ON ledger.ledger_transactions TO ledgerline_app;
GRANT SELECT, INSERT ON ledger.entries TO ledgerline_app;
GRANT SELECT, INSERT, UPDATE ON ledger.account_balances TO ledgerline_app;

-- Default privileges gave the runtime role INSERT on the migration history; it only needs to read it.
REVOKE ALL ON ledger.flyway_schema_history FROM ledgerline_app;
GRANT SELECT ON ledger.flyway_schema_history TO ledgerline_app;
