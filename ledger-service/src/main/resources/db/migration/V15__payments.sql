-- Payments: merchants, processors, payment intents with their processor attempts, an append-only
-- event timeline, and idempotency keys for payment operations.
--
-- Error codes raised here (SQLSTATE class LL):
--   LL090 merchant payable or processor receivable account of the wrong kind
--   LL091 merchant or processor update or delete rejected
--   LL100 payment inconsistent with its ledger effects at commit
--   LL101 payment insert, update or delete rejected (illegal transition, changed identity, rewritten
--         write-once column, processor reassigned)
--   LL102 payment ledger transaction (PAYMENT_CAPTURE, PAYMENT_FEE) without its payment
--   LL104 payment attempt update or delete rejected
--   LL105 payment event update or delete rejected
--   LL106 payment idempotency key update or delete rejected

-- Fee revenue accounts are identified by a system role, like FX position accounts.
ALTER TABLE ledger.accounts
    DROP CONSTRAINT accounts_system_role_valid,
    ADD CONSTRAINT accounts_system_role_valid CHECK (system_role IN ('FX_POSITION', 'FEE_REVENUE')),
    ADD CONSTRAINT accounts_fee_revenue_kind CHECK (
        system_role IS DISTINCT FROM 'FEE_REVENUE'
        OR (type = 'REVENUE' AND normal_balance = 'CREDIT'));

-- The system role is immutable once set; the backfill of existing template accounts runs with that
-- guard suspended inside this migration's transaction.
ALTER TABLE ledger.accounts DISABLE TRIGGER accounts_system_role_immutable;
UPDATE ledger.accounts
SET system_role = 'FEE_REVENUE'
WHERE code = 'FEE_REVENUE' AND type = 'REVENUE' AND normal_balance = 'CREDIT'
  AND system_role IS NULL;
ALTER TABLE ledger.accounts ENABLE TRIGGER accounts_system_role_immutable;

-- PAYMENT_CAPTURE: a card capture (processor receivable to merchant payable and fee revenue).
-- PAYMENT_FEE: the fee of a wallet capture (merchant payable to fee revenue).
-- REFUND is reserved for refunds and rejected until they are implemented.
ALTER TABLE ledger.ledger_transactions
    DROP CONSTRAINT ledger_transactions_kind_valid,
    ADD CONSTRAINT ledger_transactions_kind_valid CHECK (
        kind IN ('STANDARD', 'HOLD_AUTHORIZATION', 'HOLD_CAPTURE', 'REVERSAL', 'ADJUSTMENT',
                 'FX_CONVERSION', 'PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND')),
    ADD CONSTRAINT ledger_transactions_refund_reserved CHECK (kind <> 'REFUND');

CREATE TABLE ledger.merchants (
    id                    uuid        PRIMARY KEY,
    ledger_id             uuid        NOT NULL REFERENCES ledger.ledgers (id),
    code                  text        NOT NULL,
    name                  text        NOT NULL,
    currency              char(3)     NOT NULL REFERENCES ledger.currencies (code),
    payable_account_id    uuid        NOT NULL,
    fee_bps               integer     NOT NULL,
    fee_fixed_minor       bigint      NOT NULL,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT merchants_ledger_code_key UNIQUE (ledger_id, code),
    CONSTRAINT merchants_id_ledger_currency_key UNIQUE (id, ledger_id, currency),
    CONSTRAINT merchants_payable_account_key UNIQUE (payable_account_id),
    CONSTRAINT merchants_payable_account_fk FOREIGN KEY (payable_account_id, ledger_id, currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT merchants_code_format CHECK (code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'),
    CONSTRAINT merchants_name_valid CHECK (length(btrim(name)) BETWEEN 1 AND 200),
    CONSTRAINT merchants_fee_bps_range CHECK (fee_bps BETWEEN 0 AND 10000),
    CONSTRAINT merchants_fee_fixed_non_negative CHECK (fee_fixed_minor >= 0)
);

CREATE TABLE ledger.processors (
    id                    uuid        PRIMARY KEY,
    ledger_id             uuid        NOT NULL REFERENCES ledger.ledgers (id),
    code                  text        NOT NULL,
    base_url              text        NOT NULL,
    currency              char(3)     NOT NULL REFERENCES ledger.currencies (code),
    receivable_account_id uuid        NOT NULL,
    priority              integer     NOT NULL,
    enabled               boolean     NOT NULL,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT processors_ledger_code_key UNIQUE (ledger_id, code),
    CONSTRAINT processors_id_ledger_currency_key UNIQUE (id, ledger_id, currency),
    CONSTRAINT processors_receivable_account_key UNIQUE (receivable_account_id),
    CONSTRAINT processors_receivable_account_fk FOREIGN KEY (receivable_account_id, ledger_id, currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT processors_code_format CHECK (code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'),
    CONSTRAINT processors_base_url_format CHECK (
        base_url ~ '^https?://[^\s/?#]+(/[^\s?#]*)?$' AND length(base_url) <= 2048),
    CONSTRAINT processors_priority_non_negative CHECK (priority >= 0)
);

-- A merchant's payable account is a credit-normal liability that may go negative (after refunds or
-- chargebacks a merchant can owe the platform); a processor's receivable is a debit-normal asset.
CREATE FUNCTION ledger.check_payment_party_account() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    a record;
BEGIN
    IF TG_TABLE_NAME = 'merchants' THEN
        SELECT type, normal_balance, allow_negative INTO a
        FROM ledger.accounts WHERE id = NEW.payable_account_id;
        IF a.type <> 'LIABILITY' OR a.normal_balance <> 'CREDIT' OR NOT a.allow_negative THEN
            RAISE EXCEPTION 'merchant payable account % must be a credit-normal liability that allows a negative balance',
                NEW.payable_account_id
                USING ERRCODE = 'LL090';
        END IF;
    ELSE
        SELECT type, normal_balance INTO a
        FROM ledger.accounts WHERE id = NEW.receivable_account_id;
        IF a.type <> 'ASSET' OR a.normal_balance <> 'DEBIT' THEN
            RAISE EXCEPTION 'processor receivable account % must be a debit-normal asset',
                NEW.receivable_account_id
                USING ERRCODE = 'LL090';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION ledger.guard_payment_party() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION '% rows are immutable; % of % rejected', TG_TABLE_NAME, TG_OP, OLD.id
        USING ERRCODE = 'LL091';
END;
$$;

CREATE TRIGGER merchants_payable_account_kind
    BEFORE INSERT ON ledger.merchants
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_party_account();
CREATE TRIGGER processors_receivable_account_kind
    BEFORE INSERT ON ledger.processors
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_party_account();
CREATE TRIGGER merchants_immutable
    BEFORE UPDATE OR DELETE ON ledger.merchants
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_party();
CREATE TRIGGER processors_immutable
    BEFORE UPDATE OR DELETE ON ledger.processors
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_party();
CREATE TRIGGER merchants_no_truncate
    BEFORE TRUNCATE ON ledger.merchants
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();
CREATE TRIGGER processors_no_truncate
    BEFORE TRUNCATE ON ledger.processors
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE TABLE ledger.payment_intents (
    id                     uuid        PRIMARY KEY,
    ledger_id              uuid        NOT NULL REFERENCES ledger.ledgers (id),
    merchant_id            uuid        NOT NULL,
    method                 text        NOT NULL,
    amount_minor           bigint      NOT NULL,
    currency               char(3)     NOT NULL,
    capture_mode           text        NOT NULL,
    card_token             text,
    wallet_account_id      uuid,
    hold_id                uuid        REFERENCES ledger.holds (id),
    processor_id           uuid,
    processor_reference    text,
    status                 text        NOT NULL,
    failure_code           text,
    fee_bps                integer     NOT NULL,
    fee_fixed_minor        bigint      NOT NULL,
    captured_amount_minor  bigint,
    fee_minor              bigint,
    fee_account_id         uuid,
    capture_transaction_id uuid,
    fee_transaction_id     uuid,
    description            text,
    external_reference     text,
    next_resolution_at     timestamptz,
    created_by_api_key_id  uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at             timestamptz NOT NULL DEFAULT now(),
    updated_at             timestamptz NOT NULL DEFAULT now(),
    version                bigint      NOT NULL DEFAULT 0,
    CONSTRAINT payment_intents_id_ledger_key UNIQUE (id, ledger_id),
    CONSTRAINT payment_intents_id_processor_key UNIQUE (id, processor_id),
    CONSTRAINT payment_intents_hold_key UNIQUE (hold_id),
    CONSTRAINT payment_intents_capture_transaction_key UNIQUE (capture_transaction_id),
    CONSTRAINT payment_intents_fee_transaction_key UNIQUE (fee_transaction_id),
    CONSTRAINT payment_intents_merchant_fk FOREIGN KEY (merchant_id, ledger_id, currency)
        REFERENCES ledger.merchants (id, ledger_id, currency),
    CONSTRAINT payment_intents_processor_fk FOREIGN KEY (processor_id, ledger_id, currency)
        REFERENCES ledger.processors (id, ledger_id, currency),
    CONSTRAINT payment_intents_wallet_fk FOREIGN KEY (wallet_account_id, ledger_id, currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT payment_intents_fee_account_fk FOREIGN KEY (fee_account_id, ledger_id, currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT payment_intents_capture_transaction_fk FOREIGN KEY (capture_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT payment_intents_fee_transaction_fk FOREIGN KEY (fee_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT payment_intents_method_valid CHECK (method IN ('CARD', 'WALLET')),
    CONSTRAINT payment_intents_capture_mode_valid CHECK (capture_mode IN ('AUTOMATIC', 'MANUAL')),
    CONSTRAINT payment_intents_status_valid CHECK (status IN (
        'CREATED', 'AUTHORIZING', 'AUTHORIZED', 'DECLINED', 'FAILED', 'AUTH_UNKNOWN',
        'CAPTURING', 'CAPTURED', 'CAPTURE_UNKNOWN', 'CANCELING', 'CANCELED', 'CANCEL_UNKNOWN')),
    CONSTRAINT payment_intents_amount_positive CHECK (amount_minor > 0),
    CONSTRAINT payment_intents_fee_schedule_valid CHECK (
        fee_bps BETWEEN 0 AND 10000 AND fee_fixed_minor >= 0),
    -- Simulated card tokens only: never a primary account number.
    CONSTRAINT payment_intents_card_token_simulated CHECK (
        card_token IS NULL
        OR (card_token ~ '^tok_[A-Za-z0-9_]{1,124}$' AND card_token !~ '[0-9]{12,}')),
    CONSTRAINT payment_intents_method_columns CHECK (
        (method = 'CARD' AND card_token IS NOT NULL AND wallet_account_id IS NULL
            AND hold_id IS NULL AND fee_transaction_id IS NULL)
        OR (method = 'WALLET' AND card_token IS NULL AND wallet_account_id IS NOT NULL
            AND processor_id IS NULL AND processor_reference IS NULL
            AND capture_transaction_id IS NULL)),
    CONSTRAINT payment_intents_processor_assigned CHECK (
        method <> 'CARD' OR status IN ('CREATED', 'FAILED') OR processor_id IS NOT NULL),
    CONSTRAINT payment_intents_wallet_hold CHECK (
        method <> 'WALLET' OR (hold_id IS NOT NULL) = (status IN ('AUTHORIZED', 'CAPTURED', 'CANCELED'))),
    CONSTRAINT payment_intents_failure_code CHECK (
        (failure_code IS NOT NULL) = (status IN ('DECLINED', 'FAILED'))
        AND (failure_code IS NULL OR failure_code ~ '^[A-Z0-9_]{1,64}$')),
    CONSTRAINT payment_intents_capture_recorded CHECK (
        (status = 'CAPTURED') = (captured_amount_minor IS NOT NULL)
        AND (status = 'CAPTURED') = (fee_minor IS NOT NULL)
        AND (status = 'CAPTURED') = (fee_account_id IS NOT NULL)),
    CONSTRAINT payment_intents_captured_within_authorized CHECK (
        captured_amount_minor IS NULL
        OR (captured_amount_minor > 0 AND captured_amount_minor <= amount_minor)),
    CONSTRAINT payment_intents_fee_within_captured CHECK (
        fee_minor IS NULL OR (fee_minor >= 0 AND fee_minor <= captured_amount_minor)),
    CONSTRAINT payment_intents_card_capture_transaction CHECK (
        (capture_transaction_id IS NOT NULL) = (method = 'CARD' AND status = 'CAPTURED')),
    CONSTRAINT payment_intents_wallet_fee_transaction CHECK (
        (fee_transaction_id IS NOT NULL) = (method = 'WALLET' AND status = 'CAPTURED' AND fee_minor > 0)),
    CONSTRAINT payment_intents_text_lengths CHECK (
        (description IS NULL OR length(description) <= 500)
        AND (external_reference IS NULL OR length(external_reference) <= 128)
        AND (processor_reference IS NULL OR length(processor_reference) BETWEEN 1 AND 128)),
    CONSTRAINT payment_intents_version_non_negative CHECK (version >= 0)
);

COMMENT ON TABLE ledger.payment_intents IS
    'A payment and its state machine. Ledger effects exist only for confirmed outcomes: a CARD'
    ' capture posts PAYMENT_CAPTURE; a WALLET authorization is a hold, its capture a hold capture'
    ' plus a PAYMENT_FEE posting when the fee is positive.';

CREATE INDEX payment_intents_ledger_idx ON ledger.payment_intents (ledger_id, created_at);
-- The resolver scans payments whose outcome is unknown, by next resolution time.
CREATE INDEX payment_intents_unknown_idx ON ledger.payment_intents (next_resolution_at)
    WHERE status IN ('AUTH_UNKNOWN', 'CAPTURE_UNKNOWN', 'CANCEL_UNKNOWN');

-- Legal status transitions. WALLET payments are authorized, captured and canceled inside one
-- database transaction each and skip the in-flight and unknown states; CARD payments go through
-- them. CAPTURING and CANCELING return to AUTHORIZED when the processor definitively did not apply
-- the operation.
CREATE FUNCTION ledger.payment_transition_allowed(p_method text, p_from text, p_to text)
    RETURNS boolean
    LANGUAGE sql IMMUTABLE AS
$$
    SELECT EXISTS (
        SELECT 1 FROM (VALUES
            ('CARD',   'CREATED',         'AUTHORIZING'),
            ('CARD',   'CREATED',         'FAILED'),
            ('CARD',   'AUTHORIZING',     'AUTHORIZED'),
            ('CARD',   'AUTHORIZING',     'DECLINED'),
            ('CARD',   'AUTHORIZING',     'FAILED'),
            ('CARD',   'AUTHORIZING',     'AUTH_UNKNOWN'),
            ('CARD',   'AUTH_UNKNOWN',    'AUTHORIZED'),
            ('CARD',   'AUTH_UNKNOWN',    'DECLINED'),
            ('CARD',   'AUTH_UNKNOWN',    'FAILED'),
            ('CARD',   'AUTHORIZED',      'CAPTURING'),
            ('CARD',   'AUTHORIZED',      'CANCELING'),
            ('CARD',   'CAPTURING',       'CAPTURED'),
            ('CARD',   'CAPTURING',       'CAPTURE_UNKNOWN'),
            ('CARD',   'CAPTURING',       'AUTHORIZED'),
            ('CARD',   'CAPTURE_UNKNOWN', 'CAPTURED'),
            ('CARD',   'CAPTURE_UNKNOWN', 'AUTHORIZED'),
            ('CARD',   'CANCELING',       'CANCELED'),
            ('CARD',   'CANCELING',       'CANCEL_UNKNOWN'),
            ('CARD',   'CANCELING',       'AUTHORIZED'),
            ('CARD',   'CANCEL_UNKNOWN',  'CANCELED'),
            ('CARD',   'CANCEL_UNKNOWN',  'AUTHORIZED'),
            ('WALLET', 'CREATED',         'AUTHORIZED'),
            ('WALLET', 'CREATED',         'DECLINED'),
            ('WALLET', 'AUTHORIZED',      'CAPTURED'),
            ('WALLET', 'AUTHORIZED',      'CANCELED')
        ) AS t (method, from_status, to_status)
        WHERE t.method = p_method AND t.from_status = p_from AND t.to_status = p_to);
$$;

CREATE FUNCTION ledger.guard_payment_intent() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    mutable text[] := ARRAY['status', 'failure_code', 'processor_id', 'processor_reference',
                            'hold_id', 'captured_amount_minor', 'fee_minor', 'fee_account_id',
                            'capture_transaction_id', 'fee_transaction_id', 'next_resolution_at',
                            'updated_at', 'version'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payments are retained; delete of payment % rejected', OLD.id
            USING ERRCODE = 'LL101';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'CREATED' OR NEW.version <> 0 OR NEW.processor_id IS NOT NULL
           OR NEW.hold_id IS NOT NULL OR NEW.processor_reference IS NOT NULL
           OR NEW.captured_amount_minor IS NOT NULL OR NEW.capture_transaction_id IS NOT NULL
           OR NEW.fee_transaction_id IS NOT NULL THEN
            RAISE EXCEPTION 'payments are created in status CREATED with no outcome recorded'
                USING ERRCODE = 'LL101';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) <> (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'the identity of payment % is immutable', OLD.id USING ERRCODE = 'LL101';
    END IF;
    IF NEW.version <> OLD.version + 1 THEN
        RAISE EXCEPTION 'payment % update must increment its version (% -> %)',
            OLD.id, OLD.version, NEW.version
            USING ERRCODE = 'LL101';
    END IF;
    IF (OLD.processor_id IS NOT NULL AND NEW.processor_id IS DISTINCT FROM OLD.processor_id)
       OR (OLD.processor_reference IS NOT NULL
           AND NEW.processor_reference IS DISTINCT FROM OLD.processor_reference)
       OR (OLD.hold_id IS NOT NULL AND NEW.hold_id IS DISTINCT FROM OLD.hold_id)
       OR (OLD.captured_amount_minor IS NOT NULL
           AND NEW.captured_amount_minor IS DISTINCT FROM OLD.captured_amount_minor)
       OR (OLD.fee_minor IS NOT NULL AND NEW.fee_minor IS DISTINCT FROM OLD.fee_minor)
       OR (OLD.capture_transaction_id IS NOT NULL
           AND NEW.capture_transaction_id IS DISTINCT FROM OLD.capture_transaction_id)
       OR (OLD.fee_transaction_id IS NOT NULL
           AND NEW.fee_transaction_id IS DISTINCT FROM OLD.fee_transaction_id) THEN
        RAISE EXCEPTION 'payment %: processor, references and recorded outcomes are written once',
            OLD.id
            USING ERRCODE = 'LL101';
    END IF;
    IF NEW.status <> OLD.status
       AND NOT ledger.payment_transition_allowed(OLD.method, OLD.status, NEW.status) THEN
        RAISE EXCEPTION 'payment % (%) may not move from % to %',
            OLD.id, OLD.method, OLD.status, NEW.status
            USING ERRCODE = 'LL101';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER payment_intents_lifecycle
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.payment_intents
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_intent();

CREATE TRIGGER payment_intents_no_truncate
    BEFORE TRUNCATE ON ledger.payment_intents
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE TABLE ledger.payment_attempts (
    id                        uuid        PRIMARY KEY,
    payment_id                uuid        NOT NULL,
    processor_id              uuid        NOT NULL,
    operation                 text        NOT NULL,
    request_kind              text        NOT NULL,
    processor_idempotency_key text        NOT NULL,
    attempt_no                integer     NOT NULL,
    amount_minor              bigint,
    sent_at                   timestamptz NOT NULL,
    completed_at              timestamptz,
    outcome                   text        NOT NULL,
    http_status               integer,
    error_class               text,
    latency_ms                bigint,
    created_at                timestamptz NOT NULL DEFAULT now(),
    -- An attempt goes to the payment's own processor: the composite key also blocks reassigning
    -- the payment's processor once an attempt exists.
    CONSTRAINT payment_attempts_payment_processor_fk FOREIGN KEY (payment_id, processor_id)
        REFERENCES ledger.payment_intents (id, processor_id),
    CONSTRAINT payment_attempts_number_key UNIQUE (payment_id, attempt_no),
    CONSTRAINT payment_attempts_operation_valid CHECK (operation IN ('AUTHORIZE', 'CAPTURE', 'CANCEL')),
    CONSTRAINT payment_attempts_request_kind_valid CHECK (request_kind IN ('SEND', 'INQUIRY')),
    CONSTRAINT payment_attempts_outcome_valid CHECK (outcome IN (
        'PENDING', 'SUCCEEDED', 'DECLINED', 'FAILED_NOT_SENT', 'FAILED_DEFINITE', 'UNKNOWN',
        'NOT_FOUND')),
    CONSTRAINT payment_attempts_not_found_inquiry_only CHECK (
        outcome <> 'NOT_FOUND' OR request_kind = 'INQUIRY'),
    CONSTRAINT payment_attempts_completion CHECK ((outcome = 'PENDING') = (completed_at IS NULL)),
    CONSTRAINT payment_attempts_key_format CHECK (
        processor_idempotency_key ~ '^[A-Za-z0-9:_-]{1,255}$'),
    CONSTRAINT payment_attempts_number_positive CHECK (attempt_no > 0),
    CONSTRAINT payment_attempts_amount CHECK (
        (amount_minor IS NULL) = (operation = 'CANCEL') AND (amount_minor IS NULL OR amount_minor > 0)),
    CONSTRAINT payment_attempts_latency_non_negative CHECK (latency_ms IS NULL OR latency_ms >= 0),
    CONSTRAINT payment_attempts_error_class_length CHECK (
        error_class IS NULL OR length(error_class) <= 64)
);

-- At most one request in flight per payment.
CREATE UNIQUE INDEX payment_attempts_one_pending_key
    ON ledger.payment_attempts (payment_id) WHERE outcome = 'PENDING';
-- Crash recovery scans pending attempts by send time.
CREATE INDEX payment_attempts_pending_idx
    ON ledger.payment_attempts (sent_at) WHERE outcome = 'PENDING';

CREATE FUNCTION ledger.guard_payment_attempt() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    completion text[] := ARRAY['completed_at', 'outcome', 'http_status', 'error_class', 'latency_ms'];
BEGIN
    IF TG_OP = 'UPDATE' AND OLD.outcome = 'PENDING' AND NEW.outcome <> 'PENDING'
       AND (to_jsonb(NEW) - completion) = (to_jsonb(OLD) - completion) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'payment attempts are append-only and completed once; % of % rejected',
        TG_OP, OLD.id
        USING ERRCODE = 'LL104';
END;
$$;

CREATE TRIGGER payment_attempts_append_only
    BEFORE UPDATE OR DELETE ON ledger.payment_attempts
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_attempt();

CREATE TRIGGER payment_attempts_no_truncate
    BEFORE TRUNCATE ON ledger.payment_attempts
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE TABLE ledger.payment_events (
    id                    uuid        NOT NULL,
    payment_id            uuid        NOT NULL,
    ledger_id             uuid        NOT NULL,
    seq                   integer     NOT NULL,
    from_status           text,
    to_status             text        NOT NULL,
    cause                 text        NOT NULL,
    attempt_id            uuid        REFERENCES ledger.payment_attempts (id),
    principal_api_key_id  uuid        NOT NULL REFERENCES ledger.api_keys (id),
    recorded_at           timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT payment_events_pkey PRIMARY KEY (payment_id, seq),
    CONSTRAINT payment_events_id_key UNIQUE (id),
    CONSTRAINT payment_events_payment_fk FOREIGN KEY (payment_id, ledger_id)
        REFERENCES ledger.payment_intents (id, ledger_id),
    CONSTRAINT payment_events_seq_positive CHECK (seq > 0),
    CONSTRAINT payment_events_cause_format CHECK (cause ~ '^[A-Z0-9_]{1,64}$')
);

COMMENT ON TABLE ledger.payment_events IS
    'Append-only timeline of every payment status change, numbered per payment, with the principal'
    ' and the attempt that caused it.';

CREATE FUNCTION ledger.guard_payment_event() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION 'payment events are append-only; % rejected', TG_OP USING ERRCODE = 'LL105';
END;
$$;

CREATE TRIGGER payment_events_append_only
    BEFORE UPDATE OR DELETE ON ledger.payment_events
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_event();

CREATE TRIGGER payment_events_no_truncate
    BEFORE TRUNCATE ON ledger.payment_events
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- An idempotency key of a payment operation is bound to its payment when it is claimed, in the
-- same transaction that starts the operation.
CREATE TABLE ledger.payment_idempotency_keys (
    api_key_id          uuid        NOT NULL REFERENCES ledger.api_keys (id),
    idempotency_key     text        NOT NULL,
    operation           text        NOT NULL,
    payment_id          uuid        NOT NULL,
    request_fingerprint bytea       NOT NULL,
    created_at          timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT payment_idempotency_keys_pkey PRIMARY KEY (api_key_id, idempotency_key),
    CONSTRAINT payment_idempotency_keys_payment_fk FOREIGN KEY (payment_id)
        REFERENCES ledger.payment_intents (id) DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT payment_idempotency_keys_operation_valid CHECK (
        operation IN ('CREATE_PAYMENT', 'CAPTURE_PAYMENT', 'CANCEL_PAYMENT')),
    CONSTRAINT payment_idempotency_keys_key_format CHECK (idempotency_key ~ '^[\x21-\x7E]{1,255}$'),
    CONSTRAINT payment_idempotency_keys_fingerprint_sha256 CHECK (
        octet_length(request_fingerprint) = 32)
);

CREATE INDEX payment_idempotency_keys_payment_idx ON ledger.payment_idempotency_keys (payment_id);

CREATE FUNCTION ledger.guard_payment_idempotency_key() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION 'payment idempotency keys are retained; % rejected', TG_OP
        USING ERRCODE = 'LL106';
END;
$$;

CREATE TRIGGER payment_idempotency_keys_immutable
    BEFORE UPDATE OR DELETE ON ledger.payment_idempotency_keys
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_idempotency_key();

CREATE TRIGGER payment_idempotency_keys_no_truncate
    BEFORE TRUNCATE ON ledger.payment_idempotency_keys
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- At commit, a payment and its ledger effects agree:
--   CARD CAPTURED:   exactly the POSTED PAYMENT_CAPTURE transaction recorded on the payment, with a
--                    debit of the processor's receivable for the captured amount, a credit of the
--                    merchant's payable for the captured amount less the fee, and a credit of the
--                    fee revenue account for the fee (no fee line when the fee is zero);
--   WALLET with a hold: the hold moves the payment amount from the wallet to the merchant's
--                    payable; AUTHORIZED payment <-> AUTHORIZED (or since EXPIRED) hold, CAPTURED <->
--                    CAPTURED for the captured amount, CANCELED <-> RELEASED;
--   WALLET CAPTURED with a fee: the POSTED PAYMENT_FEE transaction debits the merchant's payable and
--                    credits the fee revenue account for the fee.
-- The CHECK constraints already exclude ledger effects for payments in any other status.
CREATE FUNCTION ledger.check_payment(p_payment_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    p          record;
    m          record;
    h          record;
    txn        record;
    receivable uuid;
    fee_role   text;
    mismatches bigint;
BEGIN
    SELECT * INTO p FROM ledger.payment_intents WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT * INTO m FROM ledger.merchants WHERE id = p.merchant_id;

    IF p.fee_account_id IS NOT NULL THEN
        SELECT system_role INTO fee_role FROM ledger.accounts WHERE id = p.fee_account_id;
        IF fee_role IS DISTINCT FROM 'FEE_REVENUE' THEN
            RAISE EXCEPTION 'payment %: fee account % is not a fee revenue account',
                p.id, p.fee_account_id
                USING ERRCODE = 'LL100';
        END IF;
    END IF;

    IF p.method = 'CARD' AND p.status = 'CAPTURED' THEN
        SELECT receivable_account_id INTO receivable FROM ledger.processors WHERE id = p.processor_id;
        SELECT status, kind INTO txn FROM ledger.ledger_transactions WHERE id = p.capture_transaction_id;
        IF txn.status <> 'POSTED' OR txn.kind <> 'PAYMENT_CAPTURE' THEN
            RAISE EXCEPTION 'payment %: capture transaction % is % (kind %)',
                p.id, p.capture_transaction_id, txn.status, txn.kind
                USING ERRCODE = 'LL100';
        END IF;
        WITH expected (account_id, currency, direction, amount_minor, status) AS (
            SELECT * FROM (VALUES
                (receivable, p.currency, 'DEBIT'::text, p.captured_amount_minor, 'POSTED'::text),
                (m.payable_account_id, p.currency, 'CREDIT'::text,
                    p.captured_amount_minor - p.fee_minor, 'POSTED'::text),
                (p.fee_account_id, p.currency, 'CREDIT'::text, p.fee_minor, 'POSTED'::text)) v
            WHERE v.column4 > 0),
        actual AS (
            SELECT account_id, currency, direction, amount_minor, status
            FROM ledger.entries WHERE transaction_id = p.capture_transaction_id)
        SELECT count(*) INTO mismatches
        FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
              UNION ALL
              (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
        IF mismatches > 0 THEN
            RAISE EXCEPTION 'payment %: capture transaction % does not move gross, net and fee',
                p.id, p.capture_transaction_id
                USING ERRCODE = 'LL100';
        END IF;
    END IF;

    IF p.method = 'WALLET' AND p.hold_id IS NOT NULL THEN
        SELECT * INTO h FROM ledger.holds WHERE id = p.hold_id;
        IF h.source_account_id <> p.wallet_account_id
           OR h.destination_account_id <> m.payable_account_id
           OR h.authorized_amount_minor <> p.amount_minor OR h.currency <> p.currency
           OR h.ledger_id <> p.ledger_id
           OR NOT ((p.status = 'AUTHORIZED' AND h.state IN ('AUTHORIZED', 'EXPIRED'))
                   OR (p.status = 'CAPTURED' AND h.state = 'CAPTURED'
                       AND h.captured_amount_minor = p.captured_amount_minor)
                   OR (p.status = 'CANCELED' AND h.state = 'RELEASED')) THEN
            RAISE EXCEPTION 'payment % (%) does not match hold % (%)', p.id, p.status, h.id, h.state
                USING ERRCODE = 'LL100';
        END IF;
    END IF;

    IF p.fee_transaction_id IS NOT NULL THEN
        SELECT status, kind INTO txn FROM ledger.ledger_transactions WHERE id = p.fee_transaction_id;
        IF txn.status <> 'POSTED' OR txn.kind <> 'PAYMENT_FEE' THEN
            RAISE EXCEPTION 'payment %: fee transaction % is % (kind %)',
                p.id, p.fee_transaction_id, txn.status, txn.kind
                USING ERRCODE = 'LL100';
        END IF;
        WITH expected (account_id, currency, direction, amount_minor, status) AS (
            VALUES (m.payable_account_id, p.currency, 'DEBIT'::text, p.fee_minor, 'POSTED'::text),
                   (p.fee_account_id, p.currency, 'CREDIT'::text, p.fee_minor, 'POSTED'::text)),
        actual AS (
            SELECT account_id, currency, direction, amount_minor, status
            FROM ledger.entries WHERE transaction_id = p.fee_transaction_id)
        SELECT count(*) INTO mismatches
        FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
              UNION ALL
              (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
        IF mismatches > 0 THEN
            RAISE EXCEPTION 'payment %: fee transaction % does not move the fee', p.id, p.fee_transaction_id
                USING ERRCODE = 'LL100';
        END IF;
    END IF;
END;
$$;

CREATE FUNCTION ledger.check_payment_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_payment(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER payment_intents_consistent_with_ledger
    AFTER INSERT OR UPDATE ON ledger.payment_intents
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_row();

-- A payment ledger transaction exists only together with the payment that records it.
CREATE FUNCTION ledger.check_payment_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    txn_kind   text;
    payment_id uuid;
BEGIN
    SELECT kind INTO txn_kind FROM ledger.ledger_transactions WHERE id = p_transaction_id;
    SELECT id INTO payment_id FROM ledger.payment_intents
    WHERE (txn_kind = 'PAYMENT_CAPTURE' AND capture_transaction_id = p_transaction_id)
       OR (txn_kind = 'PAYMENT_FEE' AND fee_transaction_id = p_transaction_id);
    IF NOT FOUND THEN
        RAISE EXCEPTION '% transaction % has no payment recording it', txn_kind, p_transaction_id
            USING ERRCODE = 'LL102';
    END IF;
    PERFORM ledger.check_payment(payment_id);
END;
$$;

CREATE FUNCTION ledger.check_payment_transaction_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_payment_transaction(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_transactions_payment_recorded
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE'))
    EXECUTE FUNCTION ledger.check_payment_transaction_row();

-- Entries appended to a payment transaction later, in another database transaction, are re-checked.
-- This is a trigger of its own rather than a branch of the shared linked-transaction entries
-- trigger: hold operations switch that one to IMMEDIATE, and a wallet capture writes its fee
-- posting after the hold capture but before the payment row records the fee transaction.
-- Inserts only: payment transactions are posted, and posted entries admit no update.
CREATE FUNCTION ledger.check_payment_entry() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF (SELECT kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id)
       IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE') THEN
        PERFORM ledger.check_payment_transaction(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER entries_payment_transaction_consistent
    AFTER INSERT ON ledger.entries
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_entry();

-- Verification runs also record warnings: conditions worth attention that are not invariant
-- violations, such as payments in flight for longer than the recovery threshold.
ALTER TABLE ledger.verification_runs
    ADD COLUMN warnings jsonb NOT NULL DEFAULT '[]'::jsonb,
    ADD CONSTRAINT verification_runs_warnings_array CHECK (jsonb_typeof(warnings) = 'array');

REVOKE ALL ON FUNCTION ledger.check_payment_party_account(), ledger.guard_payment_party(),
    ledger.payment_transition_allowed(text, text, text), ledger.guard_payment_intent(),
    ledger.guard_payment_attempt(), ledger.guard_payment_event(),
    ledger.guard_payment_idempotency_key(), ledger.check_payment(uuid), ledger.check_payment_row(),
    ledger.check_payment_transaction(uuid), ledger.check_payment_transaction_row(),
    ledger.check_payment_entry() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ledger.payment_transition_allowed(text, text, text),
    ledger.check_payment(uuid), ledger.check_payment_transaction(uuid) TO ledgerline_app;

REVOKE ALL ON ledger.merchants, ledger.processors, ledger.payment_intents, ledger.payment_attempts,
    ledger.payment_events, ledger.payment_idempotency_keys FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.merchants, ledger.processors, ledger.payment_intents,
    ledger.payment_attempts, ledger.payment_events, ledger.payment_idempotency_keys
    TO ledgerline_app;
GRANT UPDATE (status, failure_code, processor_id, processor_reference, hold_id,
              captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id,
              fee_transaction_id, next_resolution_at, updated_at, version)
    ON ledger.payment_intents TO ledgerline_app;
GRANT UPDATE (completed_at, outcome, http_status, error_class, latency_ms)
    ON ledger.payment_attempts TO ledgerline_app;
