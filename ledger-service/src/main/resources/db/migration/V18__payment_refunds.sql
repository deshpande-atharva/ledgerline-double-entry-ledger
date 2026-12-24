-- Refunds of captured payments: several partial refunds per payment, each a row in payment_refunds.
-- A refund reserves its amount while it is PROCESSING or UNKNOWN; at commit the refunds that are
-- not FAILED never exceed the captured amount. Money moves only for a SUCCEEDED refund, as one
-- POSTED REFUND transaction: CARD debits the merchant payable and credits the processor
-- receivable; WALLET debits the merchant payable and credits the customer wallet. Fees are not
-- refunded. The payment's status follows the SUCCEEDED total: CAPTURED, PARTIALLY_REFUNDED, then
-- REFUNDED once it equals the captured amount.

ALTER TABLE ledger.ledger_transactions DROP CONSTRAINT ledger_transactions_refund_reserved;

-- Statuses -------------------------------------------------------------------------------------

ALTER TABLE ledger.payment_intents
    DROP CONSTRAINT payment_intents_status_valid,
    ADD CONSTRAINT payment_intents_status_valid CHECK (status IN (
        'CREATED', 'AUTHORIZING', 'AUTHORIZED', 'DECLINED', 'FAILED', 'AUTH_UNKNOWN',
        'CAPTURING', 'CAPTURED', 'CAPTURE_UNKNOWN', 'CANCELING', 'CANCELED', 'CANCEL_UNKNOWN',
        'PARTIALLY_REFUNDED', 'REFUNDED')),
    DROP CONSTRAINT payment_intents_wallet_hold,
    ADD CONSTRAINT payment_intents_wallet_hold CHECK (
        method <> 'WALLET' OR (hold_id IS NOT NULL) = (status IN (
            'AUTHORIZED', 'CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED', 'CANCELED'))),
    DROP CONSTRAINT payment_intents_capture_recorded,
    ADD CONSTRAINT payment_intents_capture_recorded CHECK (
        (status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')) = (captured_amount_minor IS NOT NULL)
        AND (status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')) = (fee_minor IS NOT NULL)
        AND (status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')) = (fee_account_id IS NOT NULL)),
    DROP CONSTRAINT payment_intents_card_capture_transaction,
    ADD CONSTRAINT payment_intents_card_capture_transaction CHECK (
        (capture_transaction_id IS NOT NULL)
        = (method = 'CARD' AND status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED'))),
    DROP CONSTRAINT payment_intents_wallet_fee_transaction,
    ADD CONSTRAINT payment_intents_wallet_fee_transaction CHECK (
        (fee_transaction_id IS NOT NULL)
        = (method = 'WALLET' AND status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')
           AND fee_minor > 0));

CREATE OR REPLACE FUNCTION ledger.payment_transition_allowed(p_method text, p_from text, p_to text)
    RETURNS boolean
    LANGUAGE sql IMMUTABLE AS
$$
    SELECT EXISTS (
        SELECT 1 FROM (VALUES
            ('CARD',   'CREATED',            'AUTHORIZING'),
            ('CARD',   'CREATED',            'FAILED'),
            ('CARD',   'AUTHORIZING',        'AUTHORIZED'),
            ('CARD',   'AUTHORIZING',        'DECLINED'),
            ('CARD',   'AUTHORIZING',        'FAILED'),
            ('CARD',   'AUTHORIZING',        'AUTH_UNKNOWN'),
            ('CARD',   'AUTH_UNKNOWN',       'AUTHORIZED'),
            ('CARD',   'AUTH_UNKNOWN',       'DECLINED'),
            ('CARD',   'AUTH_UNKNOWN',       'FAILED'),
            ('CARD',   'AUTHORIZED',         'CAPTURING'),
            ('CARD',   'AUTHORIZED',         'CANCELING'),
            ('CARD',   'CAPTURING',          'CAPTURED'),
            ('CARD',   'CAPTURING',          'CAPTURE_UNKNOWN'),
            ('CARD',   'CAPTURING',          'AUTHORIZED'),
            ('CARD',   'CAPTURE_UNKNOWN',    'CAPTURED'),
            ('CARD',   'CAPTURE_UNKNOWN',    'AUTHORIZED'),
            ('CARD',   'CANCELING',          'CANCELED'),
            ('CARD',   'CANCELING',          'CANCEL_UNKNOWN'),
            ('CARD',   'CANCELING',          'AUTHORIZED'),
            ('CARD',   'CANCEL_UNKNOWN',     'CANCELED'),
            ('CARD',   'CANCEL_UNKNOWN',     'AUTHORIZED'),
            ('CARD',   'CAPTURED',           'PARTIALLY_REFUNDED'),
            ('CARD',   'CAPTURED',           'REFUNDED'),
            ('CARD',   'PARTIALLY_REFUNDED', 'REFUNDED'),
            ('WALLET', 'CREATED',            'AUTHORIZED'),
            ('WALLET', 'CREATED',            'DECLINED'),
            ('WALLET', 'AUTHORIZED',         'CAPTURED'),
            ('WALLET', 'AUTHORIZED',         'CANCELED'),
            ('WALLET', 'CAPTURED',           'PARTIALLY_REFUNDED'),
            ('WALLET', 'CAPTURED',           'REFUNDED'),
            ('WALLET', 'PARTIALLY_REFUNDED', 'REFUNDED')
        ) AS t (method, from_status, to_status)
        WHERE t.method = p_method AND t.from_status = p_from AND t.to_status = p_to);
$$;

-- Refunds --------------------------------------------------------------------------------------

CREATE TABLE ledger.payment_refunds (
    id                    uuid        NOT NULL PRIMARY KEY,
    payment_id            uuid        NOT NULL,
    ledger_id             uuid        NOT NULL,
    amount_minor          bigint      NOT NULL,
    reason                text        NOT NULL,
    status                text        NOT NULL,
    refund_transaction_id uuid,
    next_resolution_at    timestamptz,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    completed_at          timestamptz,
    updated_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT payment_refunds_id_payment_key UNIQUE (id, payment_id),
    CONSTRAINT payment_refunds_transaction_key UNIQUE (refund_transaction_id),
    CONSTRAINT payment_refunds_payment_fk FOREIGN KEY (payment_id, ledger_id)
        REFERENCES ledger.payment_intents (id, ledger_id),
    CONSTRAINT payment_refunds_transaction_fk FOREIGN KEY (refund_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT payment_refunds_amount_positive CHECK (amount_minor > 0),
    CONSTRAINT payment_refunds_reason_valid CHECK (length(btrim(reason)) BETWEEN 1 AND 500),
    CONSTRAINT payment_refunds_status_valid CHECK (
        status IN ('PROCESSING', 'SUCCEEDED', 'FAILED', 'UNKNOWN')),
    CONSTRAINT payment_refunds_transaction_on_success CHECK (
        (refund_transaction_id IS NOT NULL) = (status = 'SUCCEEDED')),
    CONSTRAINT payment_refunds_completion CHECK (
        (completed_at IS NOT NULL) = (status IN ('SUCCEEDED', 'FAILED')))
);

COMMENT ON TABLE ledger.payment_refunds IS
    'Refunds of a captured payment. PROCESSING and UNKNOWN refunds reserve their amount; the'
    ' refunds that are not FAILED never exceed the captured amount. A SUCCEEDED refund has exactly'
    ' one POSTED REFUND transaction; no other status has a ledger effect.';

CREATE INDEX payment_refunds_payment_idx ON ledger.payment_refunds (payment_id, created_at);
-- The resolver scans refunds whose outcome is unknown, by next resolution time.
CREATE INDEX payment_refunds_unknown_idx ON ledger.payment_refunds (next_resolution_at)
    WHERE status = 'UNKNOWN';

CREATE FUNCTION ledger.guard_payment_refund() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    mutable text[] := ARRAY['status', 'refund_transaction_id', 'next_resolution_at', 'completed_at',
                            'updated_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'refunds are retained; delete of refund % rejected', OLD.id
            USING ERRCODE = 'LL109';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PROCESSING' OR NEW.refund_transaction_id IS NOT NULL THEN
            RAISE EXCEPTION 'refunds are created PROCESSING with no outcome recorded'
                USING ERRCODE = 'LL109';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) <> (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'the identity of refund % is immutable', OLD.id USING ERRCODE = 'LL109';
    END IF;
    IF OLD.refund_transaction_id IS NOT NULL
       AND NEW.refund_transaction_id IS DISTINCT FROM OLD.refund_transaction_id THEN
        RAISE EXCEPTION 'refund %: the refund transaction is written once', OLD.id
            USING ERRCODE = 'LL109';
    END IF;
    IF NEW.status <> OLD.status
       AND NOT ((OLD.status = 'PROCESSING' AND NEW.status IN ('SUCCEEDED', 'FAILED', 'UNKNOWN'))
                OR (OLD.status = 'UNKNOWN' AND NEW.status IN ('SUCCEEDED', 'FAILED'))) THEN
        RAISE EXCEPTION 'refund % may not move from % to %', OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL109';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER payment_refunds_lifecycle
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.payment_refunds
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_refund();

CREATE TRIGGER payment_refunds_no_truncate
    BEFORE TRUNCATE ON ledger.payment_refunds
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Refund attempts and idempotency ---------------------------------------------------------------

ALTER TABLE ledger.payment_attempts
    ADD COLUMN refund_id uuid,
    ADD CONSTRAINT payment_attempts_refund_fk FOREIGN KEY (refund_id, payment_id)
        REFERENCES ledger.payment_refunds (id, payment_id),
    DROP CONSTRAINT payment_attempts_operation_valid,
    ADD CONSTRAINT payment_attempts_operation_valid
        CHECK (operation IN ('AUTHORIZE', 'CAPTURE', 'CANCEL', 'FENCE', 'REFUND')),
    ADD CONSTRAINT payment_attempts_refund_operation CHECK (
        (refund_id IS NOT NULL) = (operation = 'REFUND'));

-- One request in flight per payment for its own operations, and one per refund: refunds of one
-- payment proceed independently.
DROP INDEX ledger.payment_attempts_one_pending_key;
CREATE UNIQUE INDEX payment_attempts_one_pending_key
    ON ledger.payment_attempts (payment_id) WHERE outcome = 'PENDING' AND refund_id IS NULL;
CREATE UNIQUE INDEX payment_attempts_one_pending_refund_key
    ON ledger.payment_attempts (refund_id) WHERE outcome = 'PENDING' AND refund_id IS NOT NULL;

ALTER TABLE ledger.payment_idempotency_keys
    ADD COLUMN refund_id uuid,
    ADD CONSTRAINT payment_idempotency_keys_refund_fk FOREIGN KEY (refund_id, payment_id)
        REFERENCES ledger.payment_refunds (id, payment_id) DEFERRABLE INITIALLY DEFERRED,
    DROP CONSTRAINT payment_idempotency_keys_operation_valid,
    ADD CONSTRAINT payment_idempotency_keys_operation_valid CHECK (
        operation IN ('CREATE_PAYMENT', 'CAPTURE_PAYMENT', 'CANCEL_PAYMENT', 'REFUND_PAYMENT')),
    ADD CONSTRAINT payment_idempotency_keys_refund_operation CHECK (
        (refund_id IS NOT NULL) = (operation = 'REFUND_PAYMENT'));

-- Payment consistency, now including refunds ----------------------------------------------------

-- At commit, a payment and its ledger effects agree:
--   CARD captured (CAPTURED, PARTIALLY_REFUNDED, REFUNDED): exactly the POSTED PAYMENT_CAPTURE
--                    transaction recorded on the payment, moving gross, net and fee;
--   WALLET with a hold: the hold moves the payment amount from the wallet to the merchant's
--                    payable; AUTHORIZED payment <-> AUTHORIZED (or since EXPIRED) hold, captured
--                    <-> CAPTURED for the captured amount, CANCELED <-> RELEASED;
--   WALLET captured with a fee: the POSTED PAYMENT_FEE transaction moves the fee;
--   refunds: only a captured payment has any; those not FAILED total at most the captured amount;
--                    the status is CAPTURED, PARTIALLY_REFUNDED or REFUNDED as the SUCCEEDED total
--                    is zero, below or equal to the captured amount; every SUCCEEDED refund has a
--                    POSTED REFUND transaction moving exactly its amount from the merchant payable
--                    to the processor receivable (CARD) or the customer wallet (WALLET).
CREATE OR REPLACE FUNCTION ledger.check_payment(p_payment_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    p          record;
    m          record;
    h          record;
    txn        record;
    r          record;
    receivable uuid;
    fee_role   text;
    mismatches bigint;
    reserved   bigint;
    refunded   bigint;
    captured   boolean;
    derived    text;
BEGIN
    SELECT * INTO p FROM ledger.payment_intents WHERE id = p_payment_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT * INTO m FROM ledger.merchants WHERE id = p.merchant_id;
    captured := p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED');
    IF p.method = 'CARD' THEN
        SELECT receivable_account_id INTO receivable FROM ledger.processors WHERE id = p.processor_id;
    END IF;

    IF p.fee_account_id IS NOT NULL THEN
        SELECT system_role INTO fee_role FROM ledger.accounts WHERE id = p.fee_account_id;
        IF fee_role IS DISTINCT FROM 'FEE_REVENUE' THEN
            RAISE EXCEPTION 'payment %: fee account % is not a fee revenue account',
                p.id, p.fee_account_id
                USING ERRCODE = 'LL100';
        END IF;
    END IF;

    IF p.method = 'CARD' AND captured THEN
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
                   OR (captured AND h.state = 'CAPTURED'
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

    SELECT coalesce(sum(amount_minor) FILTER (WHERE status <> 'FAILED'), 0),
           coalesce(sum(amount_minor) FILTER (WHERE status = 'SUCCEEDED'), 0)
    INTO reserved, refunded
    FROM ledger.payment_refunds WHERE payment_id = p.id;
    IF NOT captured THEN
        IF EXISTS (SELECT 1 FROM ledger.payment_refunds WHERE payment_id = p.id) THEN
            RAISE EXCEPTION 'payment % (%) has refunds but was never captured', p.id, p.status
                USING ERRCODE = 'LL110';
        END IF;
        RETURN;
    END IF;
    IF reserved > p.captured_amount_minor THEN
        RAISE EXCEPTION 'payment %: refunds of % exceed the captured amount %',
            p.id, reserved, p.captured_amount_minor
            USING ERRCODE = 'LL111';
    END IF;
    derived := CASE WHEN refunded = 0 THEN 'CAPTURED'
                    WHEN refunded < p.captured_amount_minor THEN 'PARTIALLY_REFUNDED'
                    ELSE 'REFUNDED' END;
    IF p.status <> derived THEN
        RAISE EXCEPTION 'payment % is % but % of % is refunded',
            p.id, p.status, refunded, p.captured_amount_minor
            USING ERRCODE = 'LL110';
    END IF;
    FOR r IN SELECT * FROM ledger.payment_refunds WHERE payment_id = p.id AND status = 'SUCCEEDED'
    LOOP
        SELECT status, kind INTO txn FROM ledger.ledger_transactions WHERE id = r.refund_transaction_id;
        IF txn.status <> 'POSTED' OR txn.kind <> 'REFUND' THEN
            RAISE EXCEPTION 'refund %: transaction % is % (kind %)',
                r.id, r.refund_transaction_id, txn.status, txn.kind
                USING ERRCODE = 'LL110';
        END IF;
        WITH expected (account_id, currency, direction, amount_minor, status) AS (
            VALUES (m.payable_account_id, p.currency, 'DEBIT'::text, r.amount_minor, 'POSTED'::text),
                   (CASE WHEN p.method = 'CARD' THEN receivable ELSE p.wallet_account_id END,
                    p.currency, 'CREDIT'::text, r.amount_minor, 'POSTED'::text)),
        actual AS (
            SELECT account_id, currency, direction, amount_minor, status
            FROM ledger.entries WHERE transaction_id = r.refund_transaction_id)
        SELECT count(*) INTO mismatches
        FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
              UNION ALL
              (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
        IF mismatches > 0 THEN
            RAISE EXCEPTION 'refund %: transaction % does not move the refund amount',
                r.id, r.refund_transaction_id
                USING ERRCODE = 'LL110';
        END IF;
    END LOOP;
END;
$$;

-- A refund change is checked against its payment at commit. The payment row is locked first, so
-- concurrent refunds of one payment are checked one after the other, each seeing the refunds the
-- other committed: the limit cannot be exceeded by two transactions that each stay within it.
-- FOR NO KEY UPDATE rather than FOR UPDATE: it serializes these checks with each other and with
-- payment updates, but not with the key-share locks that inserting a refund row takes on its
-- payment through the foreign key, which would make two uncommitted refunds wait on each other.
CREATE FUNCTION ledger.check_payment_refund_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM 1 FROM ledger.payment_intents WHERE id = NEW.payment_id FOR NO KEY UPDATE;
    PERFORM ledger.check_payment(NEW.payment_id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER payment_refunds_consistent_with_payment
    AFTER INSERT OR UPDATE ON ledger.payment_refunds
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_refund_row();

-- A payment ledger transaction exists only together with the payment or refund that records it.
CREATE OR REPLACE FUNCTION ledger.check_payment_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
DECLARE
    txn_kind   text;
    payment_id uuid;
BEGIN
    SELECT kind INTO txn_kind FROM ledger.ledger_transactions WHERE id = p_transaction_id;
    IF txn_kind = 'REFUND' THEN
        SELECT r.payment_id INTO payment_id FROM ledger.payment_refunds r
        WHERE r.refund_transaction_id = p_transaction_id;
    ELSE
        SELECT id INTO payment_id FROM ledger.payment_intents
        WHERE (txn_kind = 'PAYMENT_CAPTURE' AND capture_transaction_id = p_transaction_id)
           OR (txn_kind = 'PAYMENT_FEE' AND fee_transaction_id = p_transaction_id);
    END IF;
    IF payment_id IS NULL THEN
        RAISE EXCEPTION '% transaction % has no payment recording it', txn_kind, p_transaction_id
            USING ERRCODE = 'LL102';
    END IF;
    PERFORM ledger.check_payment(payment_id);
END;
$$;

DROP TRIGGER ledger_transactions_payment_recorded ON ledger.ledger_transactions;
CREATE CONSTRAINT TRIGGER ledger_transactions_payment_recorded
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND'))
    EXECUTE FUNCTION ledger.check_payment_transaction_row();

CREATE OR REPLACE FUNCTION ledger.check_payment_entry() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF (SELECT kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id)
       IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND') THEN
        PERFORM ledger.check_payment_transaction(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION ledger.guard_payment_refund(), ledger.check_payment_refund_row()
    FROM PUBLIC;

REVOKE ALL ON ledger.payment_refunds FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.payment_refunds TO ledgerline_app;
GRANT UPDATE (status, refund_transaction_id, next_resolution_at, completed_at, updated_at)
    ON ledger.payment_refunds TO ledgerline_app;
