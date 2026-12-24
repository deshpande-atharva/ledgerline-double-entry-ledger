--
-- PostgreSQL database dump
--

\restrict klvJBwBOwVgiEYbP13KjkiC1WvJiCvZrnWcACBCOUzJMrb0WfiwsnLDnXXzLrSj

-- Dumped from database version 18.7 (Debian 18.7-1.pgdg13+5)
-- Dumped by pg_dump version 18.7 (Debian 18.7-1.pgdg13+5)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: ledger; Type: SCHEMA; Schema: -; Owner: ledgerline_owner
--

CREATE SCHEMA ledger;


ALTER SCHEMA ledger OWNER TO ledgerline_owner;

--
-- Name: btree_gist; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA ledger;


--
-- Name: EXTENSION btree_gist; Type: COMMENT; Schema: -; Owner: 
--

COMMENT ON EXTENSION btree_gist IS 'support for indexing common datatypes in GiST';


--
-- Name: archive_hold_authorization(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.archive_hold_authorization(p_transaction_id uuid) RETURNS TABLE(discarded_account_id uuid, discarded_direction text, discarded_amount_minor bigint)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
BEGIN
    UPDATE ledger.ledger_transactions SET status = 'ARCHIVED'
    WHERE id = p_transaction_id AND status = 'PENDING' AND kind = 'HOLD_AUTHORIZATION';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'transaction % is not a pending hold authorization', p_transaction_id
            USING ERRCODE = 'LL064';
    END IF;
    RETURN QUERY
        UPDATE ledger.entries SET status = 'DISCARDED'
        WHERE transaction_id = p_transaction_id AND status = 'PENDING'
        RETURNING account_id, direction, amount_minor;
END;
$$;


ALTER FUNCTION ledger.archive_hold_authorization(p_transaction_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_fence_attempt(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_fence_attempt() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.operation <> 'FENCE' THEN
        RETURN NEW;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM ledger.payment_intents p
        WHERE p.id = NEW.payment_id AND p.method = 'CARD' AND p.status = 'FAILED'
          AND p.fence_state = 'PENDING') THEN
        RAISE EXCEPTION 'payment % has no pending fence', NEW.payment_id USING ERRCODE = 'LL108';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM ledger.payment_attempts a
        WHERE a.payment_id = NEW.payment_id AND a.operation = 'AUTHORIZE'
          AND a.request_kind = 'SEND' AND a.processor_idempotency_key = NEW.processor_idempotency_key) THEN
        RAISE EXCEPTION 'a fence of payment % must reuse an authorization key', NEW.payment_id
            USING ERRCODE = 'LL108';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.check_fence_attempt() OWNER TO ledgerline_owner;

--
-- Name: check_fx_conversion(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_fx_conversion(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    txn        record;
    conv       record;
    records    integer;
    source_fx  uuid;
    target_fx  uuid;
    entry_rows integer;
    posted     integer;
    source_exp smallint;
    target_exp smallint;
    expected   numeric;
    floored    numeric;
    fraction   numeric;
    rounded    numeric;
BEGIN
    SELECT id, ledger_id, kind, status INTO txn
    FROM ledger.ledger_transactions WHERE id = p_transaction_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT count(*) INTO records FROM ledger.fx_conversions WHERE transaction_id = p_transaction_id;
    IF txn.kind <> 'FX_CONVERSION' THEN
        IF records > 0 THEN
            RAISE EXCEPTION 'transaction % of kind % has an FX conversion record', txn.id, txn.kind
                USING ERRCODE = 'LL080';
        END IF;
        RETURN;
    END IF;
    IF records <> 1 THEN
        RAISE EXCEPTION 'FX conversion transaction % has % conversion records', txn.id, records
            USING ERRCODE = 'LL080';
    END IF;
    SELECT * INTO conv FROM ledger.fx_conversions WHERE transaction_id = p_transaction_id;

    SELECT id INTO source_fx FROM ledger.accounts
    WHERE ledger_id = conv.ledger_id AND currency = conv.source_currency
      AND system_role = 'FX_POSITION';
    SELECT id INTO target_fx FROM ledger.accounts
    WHERE ledger_id = conv.ledger_id AND currency = conv.target_currency
      AND system_role = 'FX_POSITION';
    IF source_fx IS NULL OR target_fx IS NULL THEN
        RAISE EXCEPTION 'ledger % has no FX position account for % or %',
            conv.ledger_id, conv.source_currency, conv.target_currency
            USING ERRCODE = 'LL082';
    END IF;

    SELECT count(*), count(*) FILTER (WHERE status = 'POSTED') INTO entry_rows, posted
    FROM ledger.entries WHERE transaction_id = p_transaction_id;
    IF txn.status <> 'POSTED' OR entry_rows <> 4 OR posted <> 4 OR EXISTS (
        (SELECT * FROM (VALUES
            (conv.source_account_id, conv.source_currency, 'DEBIT', conv.source_amount_minor),
            (source_fx, conv.source_currency, 'CREDIT', conv.source_amount_minor),
            (target_fx, conv.target_currency, 'DEBIT', conv.target_amount_minor),
            (conv.target_account_id, conv.target_currency, 'CREDIT', conv.target_amount_minor))
            AS expected_legs (account_id, currency, direction, amount_minor)
         EXCEPT ALL
         SELECT account_id, currency, direction, amount_minor
         FROM ledger.entries WHERE transaction_id = p_transaction_id)
        UNION ALL
        (SELECT account_id, currency, direction, amount_minor
         FROM ledger.entries WHERE transaction_id = p_transaction_id
         EXCEPT ALL
         SELECT * FROM (VALUES
            (conv.source_account_id, conv.source_currency, 'DEBIT', conv.source_amount_minor),
            (source_fx, conv.source_currency, 'CREDIT', conv.source_amount_minor),
            (target_fx, conv.target_currency, 'DEBIT', conv.target_amount_minor),
            (conv.target_account_id, conv.target_currency, 'CREDIT', conv.target_amount_minor))
            AS expected_legs (account_id, currency, direction, amount_minor))) THEN
        RAISE EXCEPTION 'entries of FX conversion transaction % are not its four posted legs', txn.id
            USING ERRCODE = 'LL081';
    END IF;

    SELECT minor_unit_exponent INTO source_exp FROM ledger.currencies
    WHERE code = conv.source_currency;
    SELECT minor_unit_exponent INTO target_exp FROM ledger.currencies
    WHERE code = conv.target_currency;
    expected := conv.source_amount_minor * conv.rate * ('1e' || (target_exp - source_exp))::numeric;
    IF conv.unrounded_target_minor <> expected THEN
        RAISE EXCEPTION 'FX conversion %: unrounded target % differs from %',
            conv.id, conv.unrounded_target_minor, expected
            USING ERRCODE = 'LL083';
    END IF;
    IF conv.target_amount_minor + conv.residual_minor <> conv.unrounded_target_minor
       OR abs(conv.residual_minor) > 0.5 THEN
        RAISE EXCEPTION 'FX conversion %: target % and residual % do not account for %',
            conv.id, conv.target_amount_minor, conv.residual_minor, conv.unrounded_target_minor
            USING ERRCODE = 'LL084';
    END IF;
    floored := floor(conv.unrounded_target_minor);
    fraction := conv.unrounded_target_minor - floored;
    rounded := CASE
        WHEN fraction > 0.5 THEN floored + 1
        WHEN fraction < 0.5 THEN floored
        WHEN mod(floored, 2) = 0 THEN floored
        ELSE floored + 1
    END;
    IF conv.target_amount_minor <> rounded THEN
        RAISE EXCEPTION 'FX conversion %: target % is not the HALF_EVEN rounding % of %',
            conv.id, conv.target_amount_minor, rounded, conv.unrounded_target_minor
            USING ERRCODE = 'LL085';
    END IF;
END;
$$;


ALTER FUNCTION ledger.check_fx_conversion(p_transaction_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_fx_conversion_record_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_fx_conversion_record_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_fx_conversion(NEW.transaction_id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_fx_conversion_record_row() OWNER TO ledgerline_owner;

--
-- Name: check_fx_conversion_transaction_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_fx_conversion_transaction_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_fx_conversion(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_fx_conversion_transaction_row() OWNER TO ledgerline_owner;

--
-- Name: check_hold(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_hold(p_hold_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    h          record;
    auth       record;
    capture    record;
    mismatches bigint;
    entry_status text;
BEGIN
    SELECT * INTO h FROM ledger.holds WHERE id = p_hold_id;
    SELECT id, status, kind INTO auth
    FROM ledger.ledger_transactions WHERE id = h.authorization_transaction_id;

    entry_status := CASE WHEN h.state = 'AUTHORIZED' THEN 'PENDING' ELSE 'DISCARDED' END;
    IF auth.kind <> 'HOLD_AUTHORIZATION'
       OR auth.status <> (CASE WHEN h.state = 'AUTHORIZED' THEN 'PENDING' ELSE 'ARCHIVED' END) THEN
        RAISE EXCEPTION 'hold % is % but its authorization transaction % is % (kind %)',
            h.id, h.state, auth.id, auth.status, auth.kind
            USING ERRCODE = 'LL062';
    END IF;

    WITH expected (account_id, currency, direction, amount_minor, status) AS (
        VALUES (h.source_account_id, h.currency, 'DEBIT'::text, h.authorized_amount_minor, entry_status),
               (h.destination_account_id, h.currency, 'CREDIT'::text, h.authorized_amount_minor, entry_status)),
    actual AS (
        SELECT account_id, currency, direction, amount_minor, status
        FROM ledger.entries WHERE transaction_id = auth.id)
    SELECT count(*) INTO mismatches
    FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
    IF mismatches > 0 THEN
        RAISE EXCEPTION 'hold % does not match the entries of its authorization transaction %',
            h.id, auth.id
            USING ERRCODE = 'LL062';
    END IF;

    IF h.state = 'CAPTURED' THEN
        SELECT id, status, kind INTO capture
        FROM ledger.ledger_transactions WHERE id = h.capture_transaction_id;
        IF capture.kind <> 'HOLD_CAPTURE' OR capture.status <> 'POSTED' THEN
            RAISE EXCEPTION 'capture transaction % of hold % is % (kind %)',
                capture.id, h.id, capture.status, capture.kind
                USING ERRCODE = 'LL062';
        END IF;
        WITH expected (account_id, currency, direction, amount_minor, status) AS (
            VALUES (h.source_account_id, h.currency, 'DEBIT'::text, h.captured_amount_minor, 'POSTED'::text),
                   (h.destination_account_id, h.currency, 'CREDIT'::text, h.captured_amount_minor, 'POSTED'::text)),
        actual AS (
            SELECT account_id, currency, direction, amount_minor, status
            FROM ledger.entries WHERE transaction_id = capture.id)
        SELECT count(*) INTO mismatches
        FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
              UNION ALL
              (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
        IF mismatches > 0 THEN
            RAISE EXCEPTION 'capture transaction % does not move the captured amount of hold %',
                capture.id, h.id
                USING ERRCODE = 'LL062';
        END IF;
    END IF;
END;
$$;


ALTER FUNCTION ledger.check_hold(p_hold_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_hold_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_hold_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_hold(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_hold_row() OWNER TO ledgerline_owner;

--
-- Name: check_hold_transaction(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_hold_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    hold_id uuid;
BEGIN
    SELECT id INTO hold_id FROM ledger.holds
    WHERE authorization_transaction_id = p_transaction_id
       OR capture_transaction_id = p_transaction_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'hold transaction % has no hold referencing it', p_transaction_id
            USING ERRCODE = 'LL063';
    END IF;
    PERFORM ledger.check_hold(hold_id);
END;
$$;


ALTER FUNCTION ledger.check_hold_transaction(p_transaction_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_hold_transaction_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_hold_transaction_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_hold_transaction(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_hold_transaction_row() OWNER TO ledgerline_owner;

--
-- Name: check_idempotency_key_completed(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_idempotency_key_completed() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    completed boolean;
BEGIN
    SELECT k.completed_at IS NOT NULL INTO completed
    FROM ledger.idempotency_keys k
    WHERE k.api_key_id = NEW.api_key_id AND k.idempotency_key = NEW.idempotency_key;

    IF completed IS FALSE THEN
        RAISE EXCEPTION 'idempotency key % was claimed but no completed response was recorded',
            NEW.idempotency_key
            USING ERRCODE = 'LL030';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_idempotency_key_completed() OWNER TO ledgerline_owner;

--
-- Name: check_linked_transaction_entry(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_linked_transaction_entry() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    txn_kind text;
BEGIN
    SELECT kind INTO txn_kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id;
    IF txn_kind = 'REVERSAL' THEN
        PERFORM ledger.check_reversal(NEW.transaction_id);
    ELSIF txn_kind IN ('HOLD_AUTHORIZATION', 'HOLD_CAPTURE') THEN
        PERFORM ledger.check_hold_transaction(NEW.transaction_id);
    ELSIF txn_kind = 'FX_CONVERSION' THEN
        PERFORM ledger.check_fx_conversion(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_linked_transaction_entry() OWNER TO ledgerline_owner;

--
-- Name: check_managed_hold_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_managed_hold_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    owner_payment uuid;
BEGIN
    SELECT id INTO owner_payment FROM ledger.payment_intents WHERE hold_id = NEW.id;
    IF owner_payment IS NULL THEN
        RAISE EXCEPTION 'hold % is managed by payments but no payment owns it', NEW.id
            USING ERRCODE = 'LL100';
    END IF;
    PERFORM ledger.check_payment(owner_payment);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_managed_hold_row() OWNER TO ledgerline_owner;

--
-- Name: check_payment(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payment(p_payment_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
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
           OR h.managed_by IS DISTINCT FROM 'PAYMENTS'
           OR NOT ((p.status = 'AUTHORIZED' AND h.state = 'AUTHORIZED')
                   OR (p.status = 'EXPIRED' AND h.state = 'EXPIRED')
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


ALTER FUNCTION ledger.check_payment(p_payment_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_payment_entry(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payment_entry() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF (SELECT kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id)
       IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND') THEN
        PERFORM ledger.check_payment_transaction(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payment_entry() OWNER TO ledgerline_owner;

--
-- Name: check_payment_party_account(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payment_party_account() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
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


ALTER FUNCTION ledger.check_payment_party_account() OWNER TO ledgerline_owner;

--
-- Name: check_payment_refund_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payment_refund_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM 1 FROM ledger.payment_intents WHERE id = NEW.payment_id FOR NO KEY UPDATE;
    PERFORM ledger.check_payment(NEW.payment_id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payment_refund_row() OWNER TO ledgerline_owner;

--
-- Name: check_payment_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payment_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_payment(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payment_row() OWNER TO ledgerline_owner;

--
-- Name: check_payment_transaction(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payment_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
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


ALTER FUNCTION ledger.check_payment_transaction(p_transaction_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_payment_transaction_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payment_transaction_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_payment_transaction(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payment_transaction_row() OWNER TO ledgerline_owner;

--
-- Name: check_reversal(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_reversal(p_reversal_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    reversal record;
    target   record;
    mismatches bigint;
BEGIN
    SELECT id, status, effective_at, reverses_transaction_id INTO reversal
    FROM ledger.ledger_transactions WHERE id = p_reversal_id;

    SELECT id, status, kind, effective_at INTO target
    FROM ledger.ledger_transactions WHERE id = reversal.reverses_transaction_id;

    IF target.status <> 'POSTED' OR target.kind = 'REVERSAL' OR reversal.status <> 'POSTED'
       OR reversal.effective_at < target.effective_at THEN
        RAISE EXCEPTION 'transaction % cannot reverse transaction % (target status %, kind %)',
            reversal.id, target.id, target.status, target.kind
            USING ERRCODE = 'LL040';
    END IF;

    WITH expected AS (
        SELECT account_id, currency,
               CASE direction WHEN 'DEBIT' THEN 'CREDIT' ELSE 'DEBIT' END AS direction,
               amount_minor, 'POSTED'::text AS status
        FROM ledger.entries WHERE transaction_id = target.id AND status = 'POSTED'),
    actual AS (
        SELECT account_id, currency, direction, amount_minor, status
        FROM ledger.entries WHERE transaction_id = reversal.id)
    SELECT count(*) INTO mismatches
    FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;

    IF mismatches > 0 THEN
        RAISE EXCEPTION 'reversal % does not mirror the posted entries of transaction % (% differences)',
            reversal.id, target.id, mismatches
            USING ERRCODE = 'LL041';
    END IF;
END;
$$;


ALTER FUNCTION ledger.check_reversal(p_reversal_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_reversal_on_insert(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_reversal_on_insert() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_reversal(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_reversal_on_insert() OWNER TO ledgerline_owner;

--
-- Name: check_transaction_balanced(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_transaction_balanced() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    unbalanced record;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM ledger.entries
                   WHERE transaction_id = NEW.transaction_id AND direction = 'DEBIT')
       OR NOT EXISTS (SELECT 1 FROM ledger.entries
                      WHERE transaction_id = NEW.transaction_id AND direction = 'CREDIT') THEN
        RAISE EXCEPTION 'transaction % must have at least one debit and one credit entry',
            NEW.transaction_id
            USING ERRCODE = 'LL001';
    END IF;

    SELECT status, currency, net INTO unbalanced
    FROM (SELECT status, currency,
                 sum(CASE direction WHEN 'DEBIT' THEN amount_minor ELSE -amount_minor END) AS net
          FROM ledger.entries
          WHERE transaction_id = NEW.transaction_id AND status IN ('POSTED', 'PENDING')
          GROUP BY status, currency) sums
    WHERE net <> 0
    ORDER BY status, currency
    LIMIT 1;

    IF FOUND THEN
        RAISE EXCEPTION 'transaction % is unbalanced: % % entries net to % (debits minus credits)',
            NEW.transaction_id, unbalanced.status, unbalanced.currency, unbalanced.net
            USING ERRCODE = 'LL002';
    END IF;

    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_transaction_balanced() OWNER TO ledgerline_owner;

--
-- Name: check_transaction_has_entries(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_transaction_has_entries() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    entry_count bigint;
BEGIN
    SELECT count(*) INTO entry_count FROM ledger.entries WHERE transaction_id = NEW.id;
    IF entry_count < 2 THEN
        RAISE EXCEPTION 'transaction % has % entries; at least two are required', NEW.id, entry_count
            USING ERRCODE = 'LL003';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_transaction_has_entries() OWNER TO ledgerline_owner;

--
-- Name: guard_account_system_role(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_account_system_role() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.system_role IS DISTINCT FROM OLD.system_role THEN
        RAISE EXCEPTION 'the system role of account % is immutable', OLD.id
            USING ERRCODE = 'LL087';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_account_system_role() OWNER TO ledgerline_owner;

--
-- Name: guard_balance_rebuild(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_balance_rebuild() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION 'balance rebuild records are append-only; % rejected', TG_OP
        USING ERRCODE = 'LL107';
END;
$$;


ALTER FUNCTION ledger.guard_balance_rebuild() OWNER TO ledgerline_owner;

--
-- Name: guard_closing_balance(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_closing_balance() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'closing balances are retained' USING ERRCODE = 'LL075';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        RAISE EXCEPTION 'closing balances are immutable' USING ERRCODE = 'LL076';
    END IF;
    IF (SELECT status FROM ledger.accounting_periods WHERE id = NEW.period_id) <> 'CLOSED' THEN
        RAISE EXCEPTION 'closing balances may only be written for a closed period'
            USING ERRCODE = 'LL076';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_closing_balance() OWNER TO ledgerline_owner;

--
-- Name: guard_consumer_position(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_consumer_position() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.consumer_name <> OLD.consumer_name OR NEW.aggregate_type <> OLD.aggregate_type
       OR NEW.aggregate_id <> OLD.aggregate_id OR NEW.last_version <= OLD.last_version THEN
        RAISE EXCEPTION 'consumer % position of % % only moves forward', OLD.consumer_name,
            OLD.aggregate_type, OLD.aggregate_id USING ERRCODE = 'LL125';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_consumer_position() OWNER TO ledgerline_owner;

--
-- Name: guard_entry_immutability(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_entry_immutability() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'entries are append-only; delete of entry % rejected', OLD.id
            USING ERRCODE = 'LL010';
    END IF;

    IF OLD.status = 'PENDING' AND NEW.status = 'DISCARDED'
       AND (to_jsonb(NEW) - 'status') = (to_jsonb(OLD) - 'status') THEN
        RETURN NEW;
    END IF;

    RAISE EXCEPTION 'entry % is immutable; only status PENDING -> DISCARDED is allowed (attempted % -> %)',
        OLD.id, OLD.status, NEW.status
        USING ERRCODE = 'LL011';
END;
$$;


ALTER FUNCTION ledger.guard_entry_immutability() OWNER TO ledgerline_owner;

--
-- Name: guard_fx_conversion(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_fx_conversion() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION 'FX conversion records are append-only; % of % rejected', TG_OP, OLD.id
        USING ERRCODE = 'LL086';
END;
$$;


ALTER FUNCTION ledger.guard_fx_conversion() OWNER TO ledgerline_owner;

--
-- Name: guard_hold_lifecycle(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_hold_lifecycle() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'holds are retained; delete of hold % rejected', OLD.id
            USING ERRCODE = 'LL061';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.state <> 'AUTHORIZED' THEN
            RAISE EXCEPTION 'holds are created AUTHORIZED, not %', NEW.state USING ERRCODE = 'LL060';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.state = 'AUTHORIZED' AND NEW.state IN ('CAPTURED', 'RELEASED', 'EXPIRED')
       AND (to_jsonb(NEW) - ARRAY['state', 'captured_amount_minor', 'capture_transaction_id',
                                  'closed_by_api_key_id', 'closed_at'])
           = (to_jsonb(OLD) - ARRAY['state', 'captured_amount_minor', 'capture_transaction_id',
                                    'closed_by_api_key_id', 'closed_at']) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'hold % may only move from AUTHORIZED to one terminal state (attempted % -> %)',
        OLD.id, OLD.state, NEW.state
        USING ERRCODE = 'LL060';
END;
$$;


ALTER FUNCTION ledger.guard_hold_lifecycle() OWNER TO ledgerline_owner;

--
-- Name: guard_idempotency_key_immutability(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_idempotency_key_immutability() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    completion_columns text[] := ARRAY['transaction_id', 'response_status', 'response_body',
                                       'completed_at', 'resource_type', 'resource_id',
                                       'response_location'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'idempotency keys are retained; delete of key % rejected', OLD.idempotency_key
            USING ERRCODE = 'LL031';
    END IF;
    IF OLD.completed_at IS NULL
       AND (to_jsonb(NEW) - completion_columns) = (to_jsonb(OLD) - completion_columns) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'idempotency key % is already completed or the update changes its identity',
        OLD.idempotency_key
        USING ERRCODE = 'LL031';
END;
$$;


ALTER FUNCTION ledger.guard_idempotency_key_immutability() OWNER TO ledgerline_owner;

--
-- Name: guard_outbox_event(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_outbox_event() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    mutable text[] := ARRAY['published_at', 'publish_attempts', 'last_error'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'outbox events are retained; delete of event % rejected', OLD.id
            USING ERRCODE = 'LL120';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.published_at IS NOT NULL OR NEW.publish_attempts <> 0 OR NEW.last_error IS NOT NULL THEN
            RAISE EXCEPTION 'outbox events are written unpublished' USING ERRCODE = 'LL121';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'outbox event %: only its publication state may change', OLD.id
            USING ERRCODE = 'LL122';
    END IF;
    IF OLD.published_at IS NOT NULL AND NEW.published_at IS DISTINCT FROM OLD.published_at THEN
        RAISE EXCEPTION 'outbox event % is already published', OLD.id USING ERRCODE = 'LL122';
    END IF;
    IF NEW.publish_attempts < OLD.publish_attempts THEN
        RAISE EXCEPTION 'outbox event %: publish attempts never decrease', OLD.id
            USING ERRCODE = 'LL122';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_outbox_event() OWNER TO ledgerline_owner;

--
-- Name: guard_payment_attempt(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payment_attempt() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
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


ALTER FUNCTION ledger.guard_payment_attempt() OWNER TO ledgerline_owner;

--
-- Name: guard_payment_event(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payment_event() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION 'payment events are append-only; % rejected', TG_OP USING ERRCODE = 'LL105';
END;
$$;


ALTER FUNCTION ledger.guard_payment_event() OWNER TO ledgerline_owner;

--
-- Name: guard_payment_idempotency_key(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payment_idempotency_key() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION 'payment idempotency keys are retained; % rejected', TG_OP
        USING ERRCODE = 'LL106';
END;
$$;


ALTER FUNCTION ledger.guard_payment_idempotency_key() OWNER TO ledgerline_owner;

--
-- Name: guard_payment_intent(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payment_intent() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    mutable text[] := ARRAY['status', 'failure_code', 'processor_id', 'processor_reference',
                            'hold_id', 'captured_amount_minor', 'fee_minor', 'fee_account_id',
                            'capture_transaction_id', 'fee_transaction_id', 'next_resolution_at',
                            'fence_state', 'authorization_expires_at', 'updated_at', 'version'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payments are retained; delete of payment % rejected', OLD.id
            USING ERRCODE = 'LL101';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'CREATED' OR NEW.version <> 0 OR NEW.processor_id IS NOT NULL
           OR NEW.hold_id IS NOT NULL OR NEW.processor_reference IS NOT NULL
           OR NEW.captured_amount_minor IS NOT NULL OR NEW.capture_transaction_id IS NOT NULL
           OR NEW.fee_transaction_id IS NOT NULL OR NEW.fence_state IS NOT NULL
           OR NEW.authorization_expires_at IS NOT NULL THEN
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
           AND NEW.fee_transaction_id IS DISTINCT FROM OLD.fee_transaction_id)
       OR (OLD.authorization_expires_at IS NOT NULL
           AND NEW.authorization_expires_at IS DISTINCT FROM OLD.authorization_expires_at) THEN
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
    IF NEW.fence_state IS DISTINCT FROM OLD.fence_state
       AND NOT ((OLD.fence_state IS NULL AND NEW.fence_state = 'PENDING')
                OR (OLD.fence_state = 'PENDING' AND NEW.fence_state IN ('DONE', 'REJECTED'))) THEN
        RAISE EXCEPTION 'payment % fence may not move from % to %',
            OLD.id, coalesce(OLD.fence_state, 'none'), coalesce(NEW.fence_state, 'none')
            USING ERRCODE = 'LL108';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_payment_intent() OWNER TO ledgerline_owner;

--
-- Name: guard_payment_party(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payment_party() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION '% rows are immutable; % of % rejected', TG_TABLE_NAME, TG_OP, OLD.id
        USING ERRCODE = 'LL091';
END;
$$;


ALTER FUNCTION ledger.guard_payment_party() OWNER TO ledgerline_owner;

--
-- Name: guard_payment_refund(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payment_refund() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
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


ALTER FUNCTION ledger.guard_payment_refund() OWNER TO ledgerline_owner;

--
-- Name: guard_period_insert(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_period_insert() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.lock_period_administration(NEW.ledger_id);
    IF NEW.status <> 'OPEN' THEN
        RAISE EXCEPTION 'accounting periods are created OPEN' USING ERRCODE = 'LL072';
    END IF;
    IF EXISTS (SELECT 1 FROM ledger.accounting_periods
               WHERE ledger_id = NEW.ledger_id AND status = 'CLOSED' AND starts_at >= NEW.ends_at) THEN
        RAISE EXCEPTION 'accounting period [%, %) of ledger % ends before a closed period',
            NEW.starts_at, NEW.ends_at, NEW.ledger_id
            USING ERRCODE = 'LL074';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_period_insert() OWNER TO ledgerline_owner;

--
-- Name: guard_period_update(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_period_update() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'accounting periods are retained; delete of period % rejected', OLD.id
            USING ERRCODE = 'LL075';
    END IF;
    IF NOT (OLD.status = 'OPEN' AND NEW.status = 'CLOSED'
            AND (to_jsonb(NEW) - ARRAY['status', 'closed_at', 'closed_by_api_key_id'])
                = (to_jsonb(OLD) - ARRAY['status', 'closed_at', 'closed_by_api_key_id'])) THEN
        RAISE EXCEPTION 'accounting period % may only change from OPEN to CLOSED (attempted % -> %)',
            OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL072';
    END IF;
    PERFORM ledger.lock_period_administration(OLD.ledger_id);
    IF EXISTS (SELECT 1 FROM ledger.accounting_periods
               WHERE ledger_id = OLD.ledger_id AND status = 'OPEN' AND ends_at <= OLD.starts_at) THEN
        RAISE EXCEPTION 'accounting period % cannot close while an earlier period is open', OLD.id
            USING ERRCODE = 'LL073';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_period_update() OWNER TO ledgerline_owner;

--
-- Name: guard_processor_callback(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_processor_callback() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    mutable text[] := ARRAY['status', 'processor_id', 'payment_id', 'attempt_id',
                            'processing_attempts', 'next_retry_at', 'processed_at', 'note'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'processor callbacks are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL112';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status NOT IN ('PENDING', 'DUPLICATE') THEN
            RAISE EXCEPTION 'a callback is received PENDING or DUPLICATE, not %', NEW.status
                USING ERRCODE = 'LL112';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) <> (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'the delivery recorded in callback % is immutable', OLD.id
            USING ERRCODE = 'LL112';
    END IF;
    IF (OLD.processor_id IS NOT NULL AND NEW.processor_id IS DISTINCT FROM OLD.processor_id)
       OR (OLD.payment_id IS NOT NULL AND NEW.payment_id IS DISTINCT FROM OLD.payment_id)
       OR (OLD.attempt_id IS NOT NULL AND NEW.attempt_id IS DISTINCT FROM OLD.attempt_id) THEN
        RAISE EXCEPTION 'callback %: its match is written once', OLD.id USING ERRCODE = 'LL112';
    END IF;
    IF NEW.status <> OLD.status
       AND NOT ((OLD.status = 'PENDING'
                 AND NEW.status IN ('APPLIED', 'NO_OP', 'CONFLICT', 'UNMATCHED'))
                OR (OLD.status = 'UNMATCHED' AND NEW.status IN ('APPLIED', 'NO_OP', 'CONFLICT')))
    THEN
        RAISE EXCEPTION 'callback % may not move from % to %', OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL112';
    END IF;
    IF OLD.status NOT IN ('PENDING', 'UNMATCHED') AND to_jsonb(NEW) <> to_jsonb(OLD) THEN
        RAISE EXCEPTION 'callback % is settled as %', OLD.id, OLD.status USING ERRCODE = 'LL112';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_processor_callback() OWNER TO ledgerline_owner;

--
-- Name: guard_transaction_immutability(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_transaction_immutability() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'ledger transactions are append-only; delete of transaction % rejected', OLD.id
            USING ERRCODE = 'LL021';
    END IF;

    IF OLD.status = 'PENDING' AND NEW.status IN ('POSTED', 'ARCHIVED')
       AND (to_jsonb(NEW) - 'status') = (to_jsonb(OLD) - 'status') THEN
        RETURN NEW;
    END IF;

    RAISE EXCEPTION 'transaction % is immutable; only status PENDING -> POSTED or ARCHIVED is allowed (attempted % -> %)',
        OLD.id, OLD.status, NEW.status
        USING ERRCODE = 'LL020';
END;
$$;


ALTER FUNCTION ledger.guard_transaction_immutability() OWNER TO ledgerline_owner;

--
-- Name: lock_period_administration(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.lock_period_administration(p_ledger_id uuid) RETURNS void
    LANGUAGE sql
    AS $$
    SELECT pg_advisory_xact_lock(hashtextextended('ledgerline.periods:' || p_ledger_id::text, 0));
$$;


ALTER FUNCTION ledger.lock_period_administration(p_ledger_id uuid) OWNER TO ledgerline_owner;

--
-- Name: lock_period_gate(uuid, boolean); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.lock_period_gate(p_period_id uuid, p_exclusive boolean) RETURNS void
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF p_exclusive THEN
        PERFORM pg_advisory_xact_lock(hashtextextended('ledgerline.period:' || p_period_id::text, 0));
    ELSE
        PERFORM pg_advisory_xact_lock_shared(
            hashtextextended('ledgerline.period:' || p_period_id::text, 0));
    END IF;
END;
$$;


ALTER FUNCTION ledger.lock_period_gate(p_period_id uuid, p_exclusive boolean) OWNER TO ledgerline_owner;

--
-- Name: payment_transition_allowed(text, text, text); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.payment_transition_allowed(p_method text, p_from text, p_to text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    AS $$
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
            ('CARD',   'AUTHORIZED',         'EXPIRED'),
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
            ('WALLET', 'AUTHORIZED',         'EXPIRED'),
            ('WALLET', 'CAPTURED',           'PARTIALLY_REFUNDED'),
            ('WALLET', 'CAPTURED',           'REFUNDED'),
            ('WALLET', 'PARTIALLY_REFUNDED', 'REFUNDED')
        ) AS t (method, from_status, to_status)
        WHERE t.method = p_method AND t.from_status = p_from AND t.to_status = p_to);
$$;


ALTER FUNCTION ledger.payment_transition_allowed(p_method text, p_from text, p_to text) OWNER TO ledgerline_owner;

--
-- Name: reject_change(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.reject_change() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION '% rows are append-only; % rejected', TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'LL126';
END;
$$;


ALTER FUNCTION ledger.reject_change() OWNER TO ledgerline_owner;

--
-- Name: reject_truncate(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.reject_truncate() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION 'truncate of %.% rejected; the table is append-only', TG_TABLE_SCHEMA, TG_TABLE_NAME
        USING ERRCODE = 'LL012';
END;
$$;


ALTER FUNCTION ledger.reject_truncate() OWNER TO ledgerline_owner;

--
-- Name: require_open_period(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.require_open_period() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    covering_id   uuid;
    period_status text;
BEGIN
    SELECT p.id INTO covering_id
    FROM ledger.accounting_periods p
    WHERE p.ledger_id = NEW.ledger_id
      AND tstzrange(p.starts_at, p.ends_at, '[)') @> NEW.effective_at;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'no accounting period of ledger % covers %', NEW.ledger_id, NEW.effective_at
            USING ERRCODE = 'LL070';
    END IF;

    PERFORM ledger.lock_period_gate(covering_id, false);
    SELECT p.status INTO period_status
    FROM ledger.accounting_periods p
    WHERE p.id = covering_id
    FOR SHARE;

    IF period_status <> 'OPEN' THEN
        RAISE EXCEPTION 'the accounting period of ledger % covering % is closed',
            NEW.ledger_id, NEW.effective_at
            USING ERRCODE = 'LL071';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.require_open_period() OWNER TO ledgerline_owner;

--
-- Name: require_outbox_event(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.require_outbox_event() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    source     text := TG_ARGV[0];
    aggregate  uuid;
    ledger     uuid := NEW.ledger_id;
BEGIN
    IF source = 'payment_events' THEN
        aggregate := NEW.payment_id;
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


ALTER FUNCTION ledger.require_outbox_event() OWNER TO ledgerline_owner;

--
-- Name: require_outbox_source(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.require_outbox_source() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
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
        ELSE false
    END;
    IF NOT found THEN
        RAISE EXCEPTION 'outbox event % describes no % row %', NEW.id, NEW.source_table,
            NEW.source_id USING ERRCODE = 'LL124';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.require_outbox_source() OWNER TO ledgerline_owner;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: account_balances; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.account_balances (
    account_id uuid NOT NULL,
    normal_balance text NOT NULL,
    allow_negative boolean NOT NULL,
    posted_debits bigint DEFAULT 0 NOT NULL,
    posted_credits bigint DEFAULT 0 NOT NULL,
    pending_debits bigint DEFAULT 0 NOT NULL,
    pending_credits bigint DEFAULT 0 NOT NULL,
    version bigint DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT account_balances_available_non_negative CHECK ((allow_negative OR (
CASE normal_balance
    WHEN 'CREDIT'::text THEN ((posted_credits - posted_debits) - pending_debits)
    ELSE ((posted_debits - posted_credits) - pending_credits)
END >= 0))),
    CONSTRAINT account_balances_sums_non_negative CHECK (((posted_debits >= 0) AND (posted_credits >= 0) AND (pending_debits >= 0) AND (pending_credits >= 0))),
    CONSTRAINT account_balances_version_non_negative CHECK ((version >= 0))
);


ALTER TABLE ledger.account_balances OWNER TO ledgerline_owner;

--
-- Name: accounting_periods; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.accounting_periods (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    starts_at timestamp with time zone NOT NULL,
    ends_at timestamp with time zone NOT NULL,
    status text DEFAULT 'OPEN'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    closed_at timestamp with time zone,
    closed_by_api_key_id uuid,
    CONSTRAINT accounting_periods_close_consistent CHECK ((((status = 'OPEN'::text) AND (closed_at IS NULL) AND (closed_by_api_key_id IS NULL)) OR ((status = 'CLOSED'::text) AND (closed_at IS NOT NULL) AND (closed_by_api_key_id IS NOT NULL)))),
    CONSTRAINT accounting_periods_range_valid CHECK ((starts_at < ends_at)),
    CONSTRAINT accounting_periods_status_valid CHECK ((status = ANY (ARRAY['OPEN'::text, 'CLOSED'::text])))
);


ALTER TABLE ledger.accounting_periods OWNER TO ledgerline_owner;

--
-- Name: TABLE accounting_periods; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.accounting_periods IS 'Half-open [starts_at, ends_at) per ledger, UTC. Every new transaction needs an OPEN covering period.';


--
-- Name: accounts; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.accounts (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    type text NOT NULL,
    normal_balance text NOT NULL,
    currency character(3) NOT NULL,
    allow_negative boolean NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    system_role text,
    CONSTRAINT accounts_code_format CHECK ((code ~ '^[A-Z0-9][A-Z0-9_.-]{0,63}$'::text)),
    CONSTRAINT accounts_fee_revenue_kind CHECK (((system_role IS DISTINCT FROM 'FEE_REVENUE'::text) OR ((type = 'REVENUE'::text) AND (normal_balance = 'CREDIT'::text)))),
    CONSTRAINT accounts_fx_position_allows_negative CHECK (((system_role IS DISTINCT FROM 'FX_POSITION'::text) OR allow_negative)),
    CONSTRAINT accounts_name_not_blank CHECK ((length(btrim(name)) > 0)),
    CONSTRAINT accounts_normal_balance_valid CHECK ((normal_balance = ANY (ARRAY['DEBIT'::text, 'CREDIT'::text]))),
    CONSTRAINT accounts_system_role_valid CHECK ((system_role = ANY (ARRAY['FX_POSITION'::text, 'FEE_REVENUE'::text]))),
    CONSTRAINT accounts_type_valid CHECK ((type = ANY (ARRAY['ASSET'::text, 'LIABILITY'::text, 'EQUITY'::text, 'REVENUE'::text, 'EXPENSE'::text])))
);


ALTER TABLE ledger.accounts OWNER TO ledgerline_owner;

--
-- Name: api_keys; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.api_keys (
    id uuid NOT NULL,
    name text NOT NULL,
    secret_hash bytea NOT NULL,
    scopes text[] NOT NULL,
    ledger_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    revoked_at timestamp with time zone,
    CONSTRAINT api_keys_name_not_blank CHECK ((length(btrim(name)) > 0)),
    CONSTRAINT api_keys_scopes_valid CHECK (((cardinality(scopes) > 0) AND (scopes <@ ARRAY['ledger:read'::text, 'ledger:post'::text, 'ledger:admin'::text]))),
    CONSTRAINT api_keys_secret_hash_sha256 CHECK ((octet_length(secret_hash) = 32))
);


ALTER TABLE ledger.api_keys OWNER TO ledgerline_owner;

--
-- Name: COLUMN api_keys.secret_hash; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.api_keys.secret_hash IS 'SHA-256 of the random secret part of the token. The token itself is never stored.';


--
-- Name: balance_rebuilds; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.balance_rebuilds (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    mode text NOT NULL,
    requested_by_api_key_id uuid NOT NULL,
    started_at timestamp with time zone NOT NULL,
    finished_at timestamp with time zone NOT NULL,
    accounts_checked integer NOT NULL,
    differences jsonb NOT NULL,
    repaired_accounts integer NOT NULL,
    CONSTRAINT balance_rebuilds_counts CHECK (((accounts_checked >= 0) AND (repaired_accounts >= 0))),
    CONSTRAINT balance_rebuilds_differences_array CHECK ((jsonb_typeof(differences) = 'array'::text)),
    CONSTRAINT balance_rebuilds_mode_valid CHECK ((mode = ANY (ARRAY['VERIFY'::text, 'REPAIR'::text]))),
    CONSTRAINT balance_rebuilds_repair_needs_drift CHECK (((mode = 'VERIFY'::text) OR ((repaired_accounts > 0) AND (jsonb_array_length(differences) > 0)))),
    CONSTRAINT balance_rebuilds_times CHECK ((finished_at >= started_at)),
    CONSTRAINT balance_rebuilds_verify_changes_nothing CHECK (((mode = 'REPAIR'::text) OR (repaired_accounts = 0)))
);


ALTER TABLE ledger.balance_rebuilds OWNER TO ledgerline_owner;

--
-- Name: consumed_events; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.consumed_events (
    consumer_name text NOT NULL,
    event_id uuid NOT NULL,
    aggregate_type text NOT NULL,
    aggregate_id uuid NOT NULL,
    aggregate_version bigint NOT NULL,
    topic text NOT NULL,
    kafka_partition integer NOT NULL,
    kafka_offset bigint NOT NULL,
    consumed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT consumed_events_consumer_format CHECK ((consumer_name ~ '^[a-z0-9][a-z0-9.-]{0,63}$'::text)),
    CONSTRAINT consumed_events_position CHECK (((kafka_partition >= 0) AND (kafka_offset >= 0))),
    CONSTRAINT consumed_events_version_positive CHECK ((aggregate_version > 0))
);


ALTER TABLE ledger.consumed_events OWNER TO ledgerline_owner;

--
-- Name: TABLE consumed_events; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.consumed_events IS 'Inbox of each event consumer: one row per event applied (or skipped as stale), written in the same transaction as the effect.';


--
-- Name: consumer_positions; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.consumer_positions (
    consumer_name text NOT NULL,
    aggregate_type text NOT NULL,
    aggregate_id uuid NOT NULL,
    last_version bigint NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT consumer_positions_version_positive CHECK ((last_version > 0))
);


ALTER TABLE ledger.consumer_positions OWNER TO ledgerline_owner;

--
-- Name: TABLE consumer_positions; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.consumer_positions IS 'The latest aggregate version each consumer has applied, per aggregate.';


--
-- Name: currencies; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.currencies (
    code character(3) NOT NULL,
    minor_unit_exponent smallint NOT NULL,
    name text NOT NULL,
    CONSTRAINT currencies_code_format CHECK ((code ~ '^[A-Z]{3}$'::text)),
    CONSTRAINT currencies_exponent_range CHECK (((minor_unit_exponent >= 0) AND (minor_unit_exponent <= 4)))
);


ALTER TABLE ledger.currencies OWNER TO ledgerline_owner;

--
-- Name: TABLE currencies; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.currencies IS 'Supported ISO 4217 currencies and their minor-unit exponents.';


--
-- Name: dead_letter_replays; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.dead_letter_replays (
    dlt_topic text NOT NULL,
    kafka_partition integer NOT NULL,
    kafka_offset bigint NOT NULL,
    target_topic text NOT NULL,
    event_id uuid,
    replay_id uuid NOT NULL,
    replayed_by_api_key_id uuid NOT NULL,
    replayed_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT dead_letter_replays_topics CHECK ((dlt_topic = (target_topic || '.dlt'::text)))
);


ALTER TABLE ledger.dead_letter_replays OWNER TO ledgerline_owner;

--
-- Name: TABLE dead_letter_replays; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.dead_letter_replays IS 'Dead-letter records already republished to their original topic, so a record is replayed once.';


--
-- Name: entries; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.entries (
    id uuid NOT NULL,
    transaction_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    account_id uuid NOT NULL,
    currency character(3) NOT NULL,
    direction text NOT NULL,
    amount_minor bigint NOT NULL,
    status text NOT NULL,
    effective_at timestamp with time zone NOT NULL,
    account_version bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT entries_account_version_positive CHECK ((account_version > 0)),
    CONSTRAINT entries_amount_positive CHECK ((amount_minor > 0)),
    CONSTRAINT entries_direction_valid CHECK ((direction = ANY (ARRAY['DEBIT'::text, 'CREDIT'::text]))),
    CONSTRAINT entries_status_valid CHECK ((status = ANY (ARRAY['PENDING'::text, 'POSTED'::text, 'DISCARDED'::text])))
);


ALTER TABLE ledger.entries OWNER TO ledgerline_owner;

--
-- Name: flyway_schema_history; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.flyway_schema_history (
    installed_rank integer NOT NULL,
    version character varying(50),
    description character varying(200) NOT NULL,
    type character varying(20) NOT NULL,
    script character varying(1000) NOT NULL,
    checksum integer,
    installed_by character varying(100) NOT NULL,
    installed_on timestamp without time zone DEFAULT now() NOT NULL,
    execution_time integer NOT NULL,
    success boolean NOT NULL
);


ALTER TABLE ledger.flyway_schema_history OWNER TO ledgerline_owner;

--
-- Name: fx_conversions; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.fx_conversions (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    transaction_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    target_account_id uuid NOT NULL,
    source_currency character(3) NOT NULL,
    target_currency character(3) NOT NULL,
    source_amount_minor bigint NOT NULL,
    target_amount_minor bigint NOT NULL,
    rate numeric NOT NULL,
    unrounded_target_minor numeric NOT NULL,
    rounding_mode text NOT NULL,
    residual_minor numeric NOT NULL,
    rate_source text NOT NULL,
    quote_reference text NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT fx_conversions_amounts_positive CHECK (((source_amount_minor > 0) AND (target_amount_minor > 0))),
    CONSTRAINT fx_conversions_currencies_differ CHECK ((source_currency <> target_currency)),
    CONSTRAINT fx_conversions_quote_reference_length CHECK (((length(quote_reference) >= 1) AND (length(quote_reference) <= 128))),
    CONSTRAINT fx_conversions_rate_source_length CHECK (((length(rate_source) >= 1) AND (length(rate_source) <= 64))),
    CONSTRAINT fx_conversions_rate_valid CHECK (((rate > (0)::numeric) AND (rate < '1000000000'::numeric) AND (scale(rate) <= 12))),
    CONSTRAINT fx_conversions_rounding_mode_valid CHECK ((rounding_mode = 'HALF_EVEN'::text))
);


ALTER TABLE ledger.fx_conversions OWNER TO ledgerline_owner;

--
-- Name: TABLE fx_conversions; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.fx_conversions IS 'One record per FX_CONVERSION transaction: rate (target units per source unit), exact unrounded target in target minor units, HALF_EVEN rounding and the residual it left. Append-only.';


--
-- Name: holds; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.holds (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    authorization_transaction_id uuid NOT NULL,
    source_account_id uuid NOT NULL,
    destination_account_id uuid NOT NULL,
    currency character(3) NOT NULL,
    authorized_amount_minor bigint NOT NULL,
    state text NOT NULL,
    captured_amount_minor bigint,
    capture_transaction_id uuid,
    expires_at timestamp with time zone NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    closed_by_api_key_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    closed_at timestamp with time zone,
    managed_by text,
    CONSTRAINT holds_authorized_amount_positive CHECK ((authorized_amount_minor > 0)),
    CONSTRAINT holds_captured_within_authorized CHECK (((captured_amount_minor IS NULL) OR (captured_amount_minor <= authorized_amount_minor))),
    CONSTRAINT holds_distinct_accounts CHECK ((source_account_id <> destination_account_id)),
    CONSTRAINT holds_managed_by_valid CHECK (((managed_by IS NULL) OR (managed_by = 'PAYMENTS'::text))),
    CONSTRAINT holds_state_consistent CHECK ((((state = 'AUTHORIZED'::text) AND (captured_amount_minor IS NULL) AND (capture_transaction_id IS NULL) AND (closed_at IS NULL) AND (closed_by_api_key_id IS NULL)) OR ((state = 'CAPTURED'::text) AND (captured_amount_minor IS NOT NULL) AND (capture_transaction_id IS NOT NULL) AND (captured_amount_minor > 0) AND (captured_amount_minor <= authorized_amount_minor) AND (closed_at IS NOT NULL) AND (closed_by_api_key_id IS NOT NULL)) OR ((state = ANY (ARRAY['RELEASED'::text, 'EXPIRED'::text])) AND (captured_amount_minor IS NULL) AND (capture_transaction_id IS NULL) AND (closed_at IS NOT NULL) AND (closed_by_api_key_id IS NOT NULL)))),
    CONSTRAINT holds_state_valid CHECK ((state = ANY (ARRAY['AUTHORIZED'::text, 'CAPTURED'::text, 'RELEASED'::text, 'EXPIRED'::text])))
);


ALTER TABLE ledger.holds OWNER TO ledgerline_owner;

--
-- Name: COLUMN holds.managed_by; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.holds.managed_by IS 'PAYMENTS for the hold of a wallet payment: it is captured, released and expired only with its payment. Immutable.';


--
-- Name: idempotency_keys; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.idempotency_keys (
    api_key_id uuid NOT NULL,
    idempotency_key text NOT NULL,
    ledger_id uuid NOT NULL,
    request_fingerprint bytea NOT NULL,
    transaction_id uuid,
    response_status smallint,
    response_body text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    operation text NOT NULL,
    resource_type text,
    resource_id uuid,
    response_location text,
    CONSTRAINT idempotency_keys_completion_consistent CHECK ((((completed_at IS NULL) AND (transaction_id IS NULL) AND (response_status IS NULL) AND (response_body IS NULL) AND (resource_type IS NULL) AND (resource_id IS NULL) AND (response_location IS NULL)) OR ((completed_at IS NOT NULL) AND (response_status IS NOT NULL) AND (response_body IS NOT NULL) AND (resource_type IS NOT NULL) AND (resource_id IS NOT NULL) AND (response_location IS NOT NULL) AND ((transaction_id IS NOT NULL) OR (operation = 'RELEASE_HOLD'::text))))),
    CONSTRAINT idempotency_keys_fingerprint_sha256 CHECK ((octet_length(request_fingerprint) = 32)),
    CONSTRAINT idempotency_keys_key_format CHECK ((idempotency_key ~ '^[\x21-\x7E]{1,255}$'::text)),
    CONSTRAINT idempotency_keys_location_relative CHECK (((response_location IS NULL) OR (response_location ~ '^/v1/[A-Za-z0-9/_-]+$'::text))),
    CONSTRAINT idempotency_keys_operation_valid CHECK ((operation = ANY (ARRAY['POST_TRANSACTION'::text, 'REVERSE_TRANSACTION'::text, 'AUTHORIZE_HOLD'::text, 'CAPTURE_HOLD'::text, 'RELEASE_HOLD'::text, 'CONVERT_FX'::text]))),
    CONSTRAINT idempotency_keys_resource_type_valid CHECK (((resource_type IS NULL) OR (resource_type = ANY (ARRAY['TRANSACTION'::text, 'HOLD'::text, 'FX_CONVERSION'::text])))),
    CONSTRAINT idempotency_keys_response_body_json CHECK (((response_body IS NULL) OR (response_body IS JSON OBJECT))),
    CONSTRAINT idempotency_keys_response_status_valid CHECK (((response_status IS NULL) OR ((response_status >= 200) AND (response_status <= 299))))
);


ALTER TABLE ledger.idempotency_keys OWNER TO ledgerline_owner;

--
-- Name: COLUMN idempotency_keys.response_body; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.idempotency_keys.response_body IS 'Exact response bytes, so a replay is byte-identical. jsonb would normalise key order and spacing.';


--
-- Name: ledger_transactions; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.ledger_transactions (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    status text NOT NULL,
    description text,
    effective_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    booking_seq bigint NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    external_reference text,
    metadata jsonb,
    kind text DEFAULT 'STANDARD'::text NOT NULL,
    reverses_transaction_id uuid,
    adjusts_transaction_id uuid,
    reason text,
    CONSTRAINT ledger_transactions_adjustment_link CHECK (((adjusts_transaction_id IS NULL) OR (kind = 'ADJUSTMENT'::text))),
    CONSTRAINT ledger_transactions_adjustment_reason CHECK (((kind <> 'ADJUSTMENT'::text) OR ((reason IS NOT NULL) AND (length(btrim(reason)) > 0)))),
    CONSTRAINT ledger_transactions_external_reference_length CHECK (((external_reference IS NULL) OR ((length(external_reference) >= 1) AND (length(external_reference) <= 128)))),
    CONSTRAINT ledger_transactions_kind_valid CHECK ((kind = ANY (ARRAY['STANDARD'::text, 'HOLD_AUTHORIZATION'::text, 'HOLD_CAPTURE'::text, 'REVERSAL'::text, 'ADJUSTMENT'::text, 'FX_CONVERSION'::text, 'PAYMENT_CAPTURE'::text, 'PAYMENT_FEE'::text, 'REFUND'::text]))),
    CONSTRAINT ledger_transactions_metadata_object CHECK (((metadata IS NULL) OR ((jsonb_typeof(metadata) = 'object'::text) AND (octet_length((metadata)::text) <= 8192)))),
    CONSTRAINT ledger_transactions_not_self_linked CHECK (((reverses_transaction_id IS DISTINCT FROM id) AND (adjusts_transaction_id IS DISTINCT FROM id))),
    CONSTRAINT ledger_transactions_reason_length CHECK (((reason IS NULL) OR (length(reason) <= 500))),
    CONSTRAINT ledger_transactions_reversal_link CHECK (((kind = 'REVERSAL'::text) = (reverses_transaction_id IS NOT NULL))),
    CONSTRAINT ledger_transactions_status_valid CHECK ((status = ANY (ARRAY['PENDING'::text, 'POSTED'::text, 'ARCHIVED'::text])))
);


ALTER TABLE ledger.ledger_transactions OWNER TO ledgerline_owner;

--
-- Name: COLUMN ledger_transactions.booking_seq; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.ledger_transactions.booking_seq IS 'Booking order. Not commit order: values can commit out of order and have gaps. Never use as a commit watermark.';


--
-- Name: COLUMN ledger_transactions.kind; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.ledger_transactions.kind IS 'Immutable. STANDARD and ADJUSTMENT come from the posting API; the other kinds only from their own operations.';


--
-- Name: ledger_transactions_booking_seq_seq; Type: SEQUENCE; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ledger.ledger_transactions ALTER COLUMN booking_seq ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ledger.ledger_transactions_booking_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: ledgers; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.ledgers (
    id uuid NOT NULL,
    name text NOT NULL,
    default_currency character(3) NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT ledgers_name_not_blank CHECK ((length(btrim(name)) > 0))
);


ALTER TABLE ledger.ledgers OWNER TO ledgerline_owner;

--
-- Name: merchant_activity; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.merchant_activity (
    projection_version integer NOT NULL,
    event_id uuid NOT NULL,
    merchant_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    payment_id uuid NOT NULL,
    aggregate_version bigint NOT NULL,
    event_type text NOT NULL,
    refund_id uuid,
    refund_status text,
    from_status text,
    status text NOT NULL,
    cause text NOT NULL,
    method text NOT NULL,
    amount_minor bigint NOT NULL,
    captured_amount_minor bigint,
    fee_minor bigint,
    refund_amount_minor bigint,
    refunded_minor bigint NOT NULL,
    currency text NOT NULL,
    occurred_at timestamp with time zone NOT NULL,
    applied_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT merchant_activity_event_type CHECK ((event_type = ANY (ARRAY['PaymentStatusChanged'::text, 'RefundStatusChanged'::text]))),
    CONSTRAINT merchant_activity_refund CHECK (((event_type = 'RefundStatusChanged'::text) = ((refund_id IS NOT NULL) AND (refund_status IS NOT NULL) AND (refund_amount_minor IS NOT NULL))))
);


ALTER TABLE ledger.merchant_activity OWNER TO ledgerline_owner;

--
-- Name: merchants; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.merchants (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    code text NOT NULL,
    name text NOT NULL,
    currency character(3) NOT NULL,
    payable_account_id uuid NOT NULL,
    fee_bps integer NOT NULL,
    fee_fixed_minor bigint NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT merchants_code_format CHECK ((code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'::text)),
    CONSTRAINT merchants_fee_bps_range CHECK (((fee_bps >= 0) AND (fee_bps <= 10000))),
    CONSTRAINT merchants_fee_fixed_non_negative CHECK ((fee_fixed_minor >= 0)),
    CONSTRAINT merchants_name_valid CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 200)))
);


ALTER TABLE ledger.merchants OWNER TO ledgerline_owner;

--
-- Name: outbox_events; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.outbox_events (
    id uuid NOT NULL,
    seq bigint NOT NULL,
    aggregate_type text NOT NULL,
    aggregate_id uuid NOT NULL,
    aggregate_version bigint NOT NULL,
    ledger_id uuid NOT NULL,
    source_table text NOT NULL,
    source_id uuid NOT NULL,
    topic text NOT NULL,
    partition_key text NOT NULL,
    event_type text NOT NULL,
    schema_subject text NOT NULL,
    payload_json jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    published_at timestamp with time zone,
    publish_attempts integer DEFAULT 0 NOT NULL,
    last_error text,
    CONSTRAINT outbox_events_attempts_non_negative CHECK ((publish_attempts >= 0)),
    CONSTRAINT outbox_events_envelope CHECK (((jsonb_typeof(payload_json) = 'object'::text) AND ((payload_json #>> '{envelope,event_id}'::text[]) = (id)::text) AND ((payload_json #>> '{envelope,event_type}'::text[]) = event_type) AND ((payload_json #>> '{envelope,aggregate_type}'::text[]) = aggregate_type) AND ((payload_json #>> '{envelope,aggregate_id}'::text[]) = (aggregate_id)::text) AND ((payload_json #>> '{envelope,aggregate_version}'::text[]) = (aggregate_version)::text) AND ((payload_json #>> '{envelope,ledger_id}'::text[]) = (ledger_id)::text))),
    CONSTRAINT outbox_events_kind CHECK (((((((aggregate_type = 'LEDGER_TRANSACTION'::text) AND (source_table = 'ledger_transactions'::text) AND (topic = 'ledgerline.ledger.transactions'::text) AND (event_type = 'LedgerTransactionPosted'::text)) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'PaymentStatusChanged'::text))) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'RefundStatusChanged'::text))) OR ((aggregate_type = 'FX_CONVERSION'::text) AND (source_table = 'fx_conversions'::text) AND (topic = 'ledgerline.fx'::text) AND (event_type = 'FxConversionExecuted'::text))) OR ((aggregate_type = 'ACCOUNTING_PERIOD'::text) AND (source_table = 'accounting_periods'::text) AND (topic = 'ledgerline.periods'::text) AND (event_type = 'AccountingPeriodClosed'::text)))),
    CONSTRAINT outbox_events_last_error_length CHECK ((length(last_error) <= 1000)),
    CONSTRAINT outbox_events_partition_key CHECK ((partition_key = (aggregate_id)::text)),
    CONSTRAINT outbox_events_subject CHECK ((schema_subject = ('com.ledgerline.events.v1.'::text || event_type))),
    CONSTRAINT outbox_events_version_positive CHECK ((aggregate_version > 0))
);


ALTER TABLE ledger.outbox_events OWNER TO ledgerline_owner;

--
-- Name: TABLE outbox_events; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.outbox_events IS 'Events written in the same transaction as the fact they describe, published by the relay. Rows are append-only except for the publication columns.';


--
-- Name: COLUMN outbox_events.seq; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.outbox_events.seq IS 'Insertion order. Identity values are not commit order, so the relay selects unpublished rows by published_at IS NULL and never resumes from a last published seq.';


--
-- Name: COLUMN outbox_events.payload_json; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.outbox_events.payload_json IS 'The event in Avro JSON encoding against its registered schema; the relay converts it to Avro binary when it publishes.';


--
-- Name: outbox_events_seq_seq; Type: SEQUENCE; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ledger.outbox_events ALTER COLUMN seq ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME ledger.outbox_events_seq_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: parked_events; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.parked_events (
    consumer_name text NOT NULL,
    event_id uuid NOT NULL,
    aggregate_type text NOT NULL,
    aggregate_id uuid NOT NULL,
    aggregate_version bigint NOT NULL,
    topic text NOT NULL,
    kafka_partition integer NOT NULL,
    kafka_offset bigint NOT NULL,
    payload bytea NOT NULL,
    parked_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT parked_events_version_positive CHECK ((aggregate_version > 1))
);


ALTER TABLE ledger.parked_events OWNER TO ledgerline_owner;

--
-- Name: TABLE parked_events; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.parked_events IS 'Events that arrived ahead of an earlier version of their aggregate, kept as received until the missing version is applied.';


--
-- Name: payment_attempts; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payment_attempts (
    id uuid NOT NULL,
    payment_id uuid NOT NULL,
    processor_id uuid NOT NULL,
    operation text NOT NULL,
    request_kind text NOT NULL,
    processor_idempotency_key text NOT NULL,
    attempt_no integer NOT NULL,
    amount_minor bigint,
    sent_at timestamp with time zone NOT NULL,
    completed_at timestamp with time zone,
    outcome text NOT NULL,
    http_status integer,
    error_class text,
    latency_ms bigint,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    refund_id uuid,
    CONSTRAINT payment_attempts_amount CHECK ((((amount_minor IS NULL) = (operation = ANY (ARRAY['CANCEL'::text, 'FENCE'::text]))) AND ((amount_minor IS NULL) OR (amount_minor > 0)))),
    CONSTRAINT payment_attempts_completion CHECK (((outcome = 'PENDING'::text) = (completed_at IS NULL))),
    CONSTRAINT payment_attempts_error_class_length CHECK (((error_class IS NULL) OR (length(error_class) <= 64))),
    CONSTRAINT payment_attempts_fence_sent CHECK (((operation <> 'FENCE'::text) OR (request_kind = 'SEND'::text))),
    CONSTRAINT payment_attempts_key_format CHECK ((processor_idempotency_key ~ '^[A-Za-z0-9:_-]{1,255}$'::text)),
    CONSTRAINT payment_attempts_latency_non_negative CHECK (((latency_ms IS NULL) OR (latency_ms >= 0))),
    CONSTRAINT payment_attempts_not_found_inquiry_only CHECK (((outcome <> 'NOT_FOUND'::text) OR (request_kind = 'INQUIRY'::text))),
    CONSTRAINT payment_attempts_number_positive CHECK ((attempt_no > 0)),
    CONSTRAINT payment_attempts_operation_valid CHECK ((operation = ANY (ARRAY['AUTHORIZE'::text, 'CAPTURE'::text, 'CANCEL'::text, 'FENCE'::text, 'REFUND'::text]))),
    CONSTRAINT payment_attempts_outcome_valid CHECK ((outcome = ANY (ARRAY['PENDING'::text, 'SUCCEEDED'::text, 'DECLINED'::text, 'FAILED_NOT_SENT'::text, 'FAILED_DEFINITE'::text, 'UNKNOWN'::text, 'NOT_FOUND'::text]))),
    CONSTRAINT payment_attempts_refund_operation CHECK (((refund_id IS NOT NULL) = (operation = 'REFUND'::text))),
    CONSTRAINT payment_attempts_request_kind_valid CHECK ((request_kind = ANY (ARRAY['SEND'::text, 'INQUIRY'::text])))
);


ALTER TABLE ledger.payment_attempts OWNER TO ledgerline_owner;

--
-- Name: payment_events; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payment_events (
    id uuid NOT NULL,
    payment_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    seq integer NOT NULL,
    from_status text,
    to_status text NOT NULL,
    cause text NOT NULL,
    attempt_id uuid,
    principal_api_key_id uuid NOT NULL,
    recorded_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT payment_events_cause_format CHECK ((cause ~ '^[A-Z0-9_]{1,64}$'::text)),
    CONSTRAINT payment_events_seq_positive CHECK ((seq > 0))
);


ALTER TABLE ledger.payment_events OWNER TO ledgerline_owner;

--
-- Name: TABLE payment_events; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.payment_events IS 'Append-only timeline of every payment status change, numbered per payment, with the principal and the attempt that caused it.';


--
-- Name: payment_idempotency_keys; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payment_idempotency_keys (
    api_key_id uuid NOT NULL,
    idempotency_key text NOT NULL,
    operation text NOT NULL,
    payment_id uuid NOT NULL,
    request_fingerprint bytea NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    refund_id uuid,
    CONSTRAINT payment_idempotency_keys_fingerprint_sha256 CHECK ((octet_length(request_fingerprint) = 32)),
    CONSTRAINT payment_idempotency_keys_key_format CHECK ((idempotency_key ~ '^[\x21-\x7E]{1,255}$'::text)),
    CONSTRAINT payment_idempotency_keys_operation_valid CHECK ((operation = ANY (ARRAY['CREATE_PAYMENT'::text, 'CAPTURE_PAYMENT'::text, 'CANCEL_PAYMENT'::text, 'REFUND_PAYMENT'::text]))),
    CONSTRAINT payment_idempotency_keys_refund_operation CHECK (((refund_id IS NOT NULL) = (operation = 'REFUND_PAYMENT'::text)))
);


ALTER TABLE ledger.payment_idempotency_keys OWNER TO ledgerline_owner;

--
-- Name: payment_intents; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payment_intents (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    merchant_id uuid NOT NULL,
    method text NOT NULL,
    amount_minor bigint NOT NULL,
    currency character(3) NOT NULL,
    capture_mode text NOT NULL,
    card_token text,
    wallet_account_id uuid,
    hold_id uuid,
    processor_id uuid,
    processor_reference text,
    status text NOT NULL,
    failure_code text,
    fee_bps integer NOT NULL,
    fee_fixed_minor bigint NOT NULL,
    captured_amount_minor bigint,
    fee_minor bigint,
    fee_account_id uuid,
    capture_transaction_id uuid,
    fee_transaction_id uuid,
    description text,
    external_reference text,
    next_resolution_at timestamp with time zone,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    version bigint DEFAULT 0 NOT NULL,
    fence_state text,
    authorization_expires_at timestamp with time zone,
    CONSTRAINT payment_intents_amount_positive CHECK ((amount_minor > 0)),
    CONSTRAINT payment_intents_authorization_expiry CHECK (((authorization_expires_at IS NOT NULL) = (status <> ALL (ARRAY['CREATED'::text, 'AUTHORIZING'::text, 'AUTH_UNKNOWN'::text, 'DECLINED'::text, 'FAILED'::text])))),
    CONSTRAINT payment_intents_capture_mode_valid CHECK ((capture_mode = ANY (ARRAY['AUTOMATIC'::text, 'MANUAL'::text]))),
    CONSTRAINT payment_intents_capture_recorded CHECK ((((status = ANY (ARRAY['CAPTURED'::text, 'PARTIALLY_REFUNDED'::text, 'REFUNDED'::text])) = (captured_amount_minor IS NOT NULL)) AND ((status = ANY (ARRAY['CAPTURED'::text, 'PARTIALLY_REFUNDED'::text, 'REFUNDED'::text])) = (fee_minor IS NOT NULL)) AND ((status = ANY (ARRAY['CAPTURED'::text, 'PARTIALLY_REFUNDED'::text, 'REFUNDED'::text])) = (fee_account_id IS NOT NULL)))),
    CONSTRAINT payment_intents_captured_within_authorized CHECK (((captured_amount_minor IS NULL) OR ((captured_amount_minor > 0) AND (captured_amount_minor <= amount_minor)))),
    CONSTRAINT payment_intents_card_capture_transaction CHECK (((capture_transaction_id IS NOT NULL) = ((method = 'CARD'::text) AND (status = ANY (ARRAY['CAPTURED'::text, 'PARTIALLY_REFUNDED'::text, 'REFUNDED'::text]))))),
    CONSTRAINT payment_intents_card_token_simulated CHECK (((card_token IS NULL) OR ((card_token ~ '^tok_[A-Za-z0-9_]{1,124}$'::text) AND (card_token !~ '[0-9]{12,}'::text)))),
    CONSTRAINT payment_intents_failure_code CHECK ((((failure_code IS NOT NULL) = (status = ANY (ARRAY['DECLINED'::text, 'FAILED'::text]))) AND ((failure_code IS NULL) OR (failure_code ~ '^[A-Z0-9_]{1,64}$'::text)))),
    CONSTRAINT payment_intents_fee_schedule_valid CHECK ((((fee_bps >= 0) AND (fee_bps <= 10000)) AND (fee_fixed_minor >= 0))),
    CONSTRAINT payment_intents_fee_within_captured CHECK (((fee_minor IS NULL) OR ((fee_minor >= 0) AND (fee_minor <= captured_amount_minor)))),
    CONSTRAINT payment_intents_fence_failed_card CHECK (((fence_state IS NULL) OR ((method = 'CARD'::text) AND (status = 'FAILED'::text)))),
    CONSTRAINT payment_intents_fence_state_valid CHECK ((fence_state = ANY (ARRAY['PENDING'::text, 'DONE'::text, 'REJECTED'::text]))),
    CONSTRAINT payment_intents_method_columns CHECK ((((method = 'CARD'::text) AND (card_token IS NOT NULL) AND (wallet_account_id IS NULL) AND (hold_id IS NULL) AND (fee_transaction_id IS NULL)) OR ((method = 'WALLET'::text) AND (card_token IS NULL) AND (wallet_account_id IS NOT NULL) AND (processor_id IS NULL) AND (processor_reference IS NULL) AND (capture_transaction_id IS NULL)))),
    CONSTRAINT payment_intents_method_valid CHECK ((method = ANY (ARRAY['CARD'::text, 'WALLET'::text]))),
    CONSTRAINT payment_intents_processor_assigned CHECK (((method <> 'CARD'::text) OR (status = ANY (ARRAY['CREATED'::text, 'FAILED'::text])) OR (processor_id IS NOT NULL))),
    CONSTRAINT payment_intents_status_valid CHECK ((status = ANY (ARRAY['CREATED'::text, 'AUTHORIZING'::text, 'AUTHORIZED'::text, 'DECLINED'::text, 'FAILED'::text, 'AUTH_UNKNOWN'::text, 'CAPTURING'::text, 'CAPTURED'::text, 'CAPTURE_UNKNOWN'::text, 'CANCELING'::text, 'CANCELED'::text, 'CANCEL_UNKNOWN'::text, 'PARTIALLY_REFUNDED'::text, 'REFUNDED'::text, 'EXPIRED'::text]))),
    CONSTRAINT payment_intents_text_lengths CHECK ((((description IS NULL) OR (length(description) <= 500)) AND ((external_reference IS NULL) OR (length(external_reference) <= 128)) AND ((processor_reference IS NULL) OR ((length(processor_reference) >= 1) AND (length(processor_reference) <= 128))))),
    CONSTRAINT payment_intents_version_non_negative CHECK ((version >= 0)),
    CONSTRAINT payment_intents_wallet_fee_transaction CHECK (((fee_transaction_id IS NOT NULL) = ((method = 'WALLET'::text) AND (status = ANY (ARRAY['CAPTURED'::text, 'PARTIALLY_REFUNDED'::text, 'REFUNDED'::text])) AND (fee_minor > 0)))),
    CONSTRAINT payment_intents_wallet_hold CHECK (((method <> 'WALLET'::text) OR ((hold_id IS NOT NULL) = (status = ANY (ARRAY['AUTHORIZED'::text, 'CAPTURED'::text, 'PARTIALLY_REFUNDED'::text, 'REFUNDED'::text, 'CANCELED'::text, 'EXPIRED'::text])))))
);


ALTER TABLE ledger.payment_intents OWNER TO ledgerline_owner;

--
-- Name: TABLE payment_intents; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.payment_intents IS 'A payment and its state machine. Ledger effects exist only for confirmed outcomes: a CARD capture posts PAYMENT_CAPTURE; a WALLET authorization is a hold, its capture a hold capture plus a PAYMENT_FEE posting when the fee is positive.';


--
-- Name: COLUMN payment_intents.fence_state; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.payment_intents.fence_state IS 'Progress of the fence of a failed card authorization: PENDING until the processor confirms the cancel under the authorization key (DONE) or definitively refuses it (REJECTED).';


--
-- Name: COLUMN payment_intents.authorization_expires_at; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.payment_intents.authorization_expires_at IS 'When the authorization stops being capturable: the processor validity window for a card payment, the hold expiry for a wallet payment. Set once, when the payment is authorized.';


--
-- Name: payment_refunds; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payment_refunds (
    id uuid NOT NULL,
    payment_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    amount_minor bigint NOT NULL,
    reason text NOT NULL,
    status text NOT NULL,
    refund_transaction_id uuid,
    next_resolution_at timestamp with time zone,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT payment_refunds_amount_positive CHECK ((amount_minor > 0)),
    CONSTRAINT payment_refunds_completion CHECK (((completed_at IS NOT NULL) = (status = ANY (ARRAY['SUCCEEDED'::text, 'FAILED'::text])))),
    CONSTRAINT payment_refunds_reason_valid CHECK (((length(btrim(reason)) >= 1) AND (length(btrim(reason)) <= 500))),
    CONSTRAINT payment_refunds_status_valid CHECK ((status = ANY (ARRAY['PROCESSING'::text, 'SUCCEEDED'::text, 'FAILED'::text, 'UNKNOWN'::text]))),
    CONSTRAINT payment_refunds_transaction_on_success CHECK (((refund_transaction_id IS NOT NULL) = (status = 'SUCCEEDED'::text)))
);


ALTER TABLE ledger.payment_refunds OWNER TO ledgerline_owner;

--
-- Name: TABLE payment_refunds; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.payment_refunds IS 'Refunds of a captured payment. PROCESSING and UNKNOWN refunds reserve their amount; the refunds that are not FAILED never exceed the captured amount. A SUCCEEDED refund has exactly one POSTED REFUND transaction; no other status has a ledger effect.';


--
-- Name: period_closing_balances; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.period_closing_balances (
    period_id uuid NOT NULL,
    account_id uuid NOT NULL,
    currency character(3) NOT NULL,
    posted_debits bigint NOT NULL,
    posted_credits bigint NOT NULL,
    CONSTRAINT period_closing_balances_sums_non_negative CHECK (((posted_debits >= 0) AND (posted_credits >= 0)))
);


ALTER TABLE ledger.period_closing_balances OWNER TO ledgerline_owner;

--
-- Name: TABLE period_closing_balances; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.period_closing_balances IS 'Cumulative posted sums of entries effective before the period end, written once at close.';


--
-- Name: processor_callbacks; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.processor_callbacks (
    id uuid NOT NULL,
    processor_code text NOT NULL,
    processor_event_id text NOT NULL,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    signature_verified boolean NOT NULL,
    raw_body text NOT NULL,
    status text NOT NULL,
    processor_id uuid,
    payment_id uuid,
    attempt_id uuid,
    processing_attempts integer DEFAULT 0 NOT NULL,
    next_retry_at timestamp with time zone,
    processed_at timestamp with time zone,
    note text,
    integration_id uuid NOT NULL,
    CONSTRAINT processor_callbacks_attempts CHECK ((processing_attempts >= 0)),
    CONSTRAINT processor_callbacks_body_size CHECK ((octet_length(raw_body) <= 16384)),
    CONSTRAINT processor_callbacks_code_valid CHECK (((length(processor_code) >= 1) AND (length(processor_code) <= 64))),
    CONSTRAINT processor_callbacks_event_valid CHECK (((length(processor_event_id) >= 1) AND (length(processor_event_id) <= 128))),
    CONSTRAINT processor_callbacks_note_size CHECK (((note IS NULL) OR (length(note) <= 500))),
    CONSTRAINT processor_callbacks_processed CHECK (((processed_at IS NULL) = (status = 'PENDING'::text))),
    CONSTRAINT processor_callbacks_retry CHECK (((next_retry_at IS NULL) OR (status = ANY (ARRAY['PENDING'::text, 'UNMATCHED'::text])))),
    CONSTRAINT processor_callbacks_signature_verified CHECK (signature_verified),
    CONSTRAINT processor_callbacks_status_valid CHECK ((status = ANY (ARRAY['PENDING'::text, 'APPLIED'::text, 'DUPLICATE'::text, 'NO_OP'::text, 'CONFLICT'::text, 'UNMATCHED'::text])))
);


ALTER TABLE ledger.processor_callbacks OWNER TO ledgerline_owner;

--
-- Name: TABLE processor_callbacks; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.processor_callbacks IS 'Durable inbox of signed processor callbacks. One effective row per processor and event; repeated deliveries are kept as DUPLICATE without effect. Rows are never deleted.';


--
-- Name: processor_integrations; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.processor_integrations (
    id uuid NOT NULL,
    code text NOT NULL,
    base_url text NOT NULL,
    callback_secret_ref text NOT NULL,
    enabled boolean NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT processor_integrations_base_url_format CHECK (((base_url ~ '^https?://[^\s/?#]+(/[^\s?#]*)?$'::text) AND (length(base_url) <= 2048))),
    CONSTRAINT processor_integrations_code_format CHECK ((code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'::text)),
    CONSTRAINT processor_integrations_secret_ref_format CHECK ((callback_secret_ref ~ '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$'::text))
);


ALTER TABLE ledger.processor_integrations OWNER TO ledgerline_owner;

--
-- Name: TABLE processor_integrations; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.processor_integrations IS 'External processor endpoints shared by all ledgers. callback_secret_ref is the name of the configuration key holding the callback signing secret, never the secret.';


--
-- Name: processors; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.processors (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    code text NOT NULL,
    currency character(3) NOT NULL,
    receivable_account_id uuid NOT NULL,
    priority integer NOT NULL,
    enabled boolean NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    integration_id uuid NOT NULL,
    CONSTRAINT processors_code_format CHECK ((code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'::text)),
    CONSTRAINT processors_priority_non_negative CHECK ((priority >= 0))
);


ALTER TABLE ledger.processors OWNER TO ledgerline_owner;

--
-- Name: projection_rebuilds; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.projection_rebuilds (
    id uuid NOT NULL,
    projection_name text NOT NULL,
    projection_version integer NOT NULL,
    status text NOT NULL,
    requested_by_api_key_id uuid NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    CONSTRAINT projection_rebuilds_finished CHECK (((status = 'BUILDING'::text) = (finished_at IS NULL))),
    CONSTRAINT projection_rebuilds_status CHECK ((status = ANY (ARRAY['BUILDING'::text, 'SWITCHED'::text, 'ABANDONED'::text])))
);


ALTER TABLE ledger.projection_rebuilds OWNER TO ledgerline_owner;

--
-- Name: projection_state; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.projection_state (
    projection_name text NOT NULL,
    active_version integer NOT NULL,
    building_version integer,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT projection_state_versions CHECK (((active_version > 0) AND ((building_version IS NULL) OR (building_version > active_version))))
);


ALTER TABLE ledger.projection_state OWNER TO ledgerline_owner;

--
-- Name: schema_info; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.schema_info (
    id smallint NOT NULL,
    baseline_version text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT schema_info_id_check CHECK ((id = 1))
);


ALTER TABLE ledger.schema_info OWNER TO ledgerline_owner;

--
-- Name: TABLE schema_info; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.schema_info IS 'Single-row marker recording the schema baseline.';


--
-- Name: verification_runs; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.verification_runs (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    trigger_kind text NOT NULL,
    requested_by_api_key_id uuid,
    started_at timestamp with time zone NOT NULL,
    finished_at timestamp with time zone NOT NULL,
    status text NOT NULL,
    snapshot_isolation text NOT NULL,
    transactions_checked bigint NOT NULL,
    entries_checked bigint NOT NULL,
    accounts_checked bigint NOT NULL,
    violation_count integer NOT NULL,
    violations jsonb NOT NULL,
    warnings jsonb DEFAULT '[]'::jsonb NOT NULL,
    CONSTRAINT verification_runs_finished_after_start CHECK ((finished_at >= started_at)),
    CONSTRAINT verification_runs_status_matches_count CHECK (((status = 'PASSED'::text) = (violation_count = 0))),
    CONSTRAINT verification_runs_status_valid CHECK ((status = ANY (ARRAY['PASSED'::text, 'FAILED'::text]))),
    CONSTRAINT verification_runs_trigger_kind_valid CHECK ((trigger_kind = ANY (ARRAY['SCHEDULED'::text, 'ON_DEMAND'::text]))),
    CONSTRAINT verification_runs_violations_array CHECK ((jsonb_typeof(violations) = 'array'::text)),
    CONSTRAINT verification_runs_warnings_array CHECK ((jsonb_typeof(warnings) = 'array'::text))
);


ALTER TABLE ledger.verification_runs OWNER TO ledgerline_owner;

--
-- Data for Name: account_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.account_balances (account_id, normal_balance, allow_negative, posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at) FROM stdin;
0d1ef6e5-4832-4b01-ba8f-eb30d3cfb292	DEBIT	t	0	0	0	0	0	2026-12-24 21:00:44.180773+00
706b839b-6df2-4996-ba85-5fc4c032e595	DEBIT	t	0	0	0	0	0	2026-12-24 21:00:44.180773+00
715f8fa3-8d73-4f63-bfad-973242dcc7f4	DEBIT	t	0	0	0	0	0	2026-12-24 21:00:44.732047+00
9a8f2b41-adfd-4610-998a-2b83a1f4ad3c	DEBIT	t	10	0	0	0	1	2026-12-24 21:00:45.416499+00
36704499-e682-43c3-abcb-79960301cf74	CREDIT	t	0	10	0	0	1	2026-12-24 21:00:45.416499+00
a61b2707-f9ba-48c7-b9b1-50f4b60689f6	CREDIT	t	0	900	0	300	6	2026-12-24 21:00:45.803576+00
b9eef957-7cbe-4dad-a60b-f79ea272dbf4	DEBIT	t	56500	4000	0	0	4	2026-12-24 21:00:45.901875+00
500161b9-52f7-4986-a385-b7eae93830d5	DEBIT	t	0	1000	0	0	1	2026-12-24 21:00:46.153555+00
f9aa42d5-114a-438b-8bef-d2cdcfd66353	CREDIT	f	0	1084	0	0	1	2026-12-24 21:00:46.153555+00
225b882a-b269-4b83-bd48-1e026f331540	DEBIT	t	1084	0	0	0	1	2026-12-24 21:00:46.153555+00
4bb87285-f48d-4aaf-b744-aab388de9f3e	DEBIT	t	15500	5000	0	0	5	2026-12-24 21:00:47.294484+00
3a42da4e-5256-4c02-beb2-52d68d85739d	CREDIT	t	0	686	0	0	4	2026-12-24 21:00:47.859983+00
0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	CREDIT	f	9900	57500	1100	0	18	2026-12-24 21:00:48.300558+00
5985758f-6b38-4e58-9500-7f169af0dcc3	CREDIT	t	6146	18960	0	800	13	2026-12-24 21:00:48.300558+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
e52be71d-39e6-41de-bdf9-e22bd06edf9e	95f4935e-5854-4283-b02c-59591b7fa7c5	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-24 21:00:44.180773+00	\N	\N
fa342ea9-2f6b-4b4a-9c57-7cbb876b1613	95f4935e-5854-4283-b02c-59591b7fa7c5	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-24 21:00:44.180773+00	\N	\N
c799bc54-452d-44e6-8291-05a39e14b53c	95f4935e-5854-4283-b02c-59591b7fa7c5	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-24 21:00:45.861736+00	2026-12-24 21:00:45.965986+00	f5f7968b-9ff3-491c-b4cc-59f920027f9d
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
b9eef957-7cbe-4dad-a60b-f79ea272dbf4	95f4935e-5854-4283-b02c-59591b7fa7c5	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-24 21:00:44.180773+00	\N
0d1ef6e5-4832-4b01-ba8f-eb30d3cfb292	95f4935e-5854-4283-b02c-59591b7fa7c5	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-24 21:00:44.180773+00	\N
706b839b-6df2-4996-ba85-5fc4c032e595	95f4935e-5854-4283-b02c-59591b7fa7c5	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-24 21:00:44.180773+00	\N
a61b2707-f9ba-48c7-b9b1-50f4b60689f6	95f4935e-5854-4283-b02c-59591b7fa7c5	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-24 21:00:44.180773+00	\N
0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	95f4935e-5854-4283-b02c-59591b7fa7c5	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-24 21:00:44.180773+00	\N
3a42da4e-5256-4c02-beb2-52d68d85739d	95f4935e-5854-4283-b02c-59591b7fa7c5	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-24 21:00:44.180773+00	FEE_REVENUE
500161b9-52f7-4986-a385-b7eae93830d5	95f4935e-5854-4283-b02c-59591b7fa7c5	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-24 21:00:44.180773+00	FX_POSITION
36704499-e682-43c3-abcb-79960301cf74	95f4935e-5854-4283-b02c-59591b7fa7c5	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-24 21:00:44.180773+00	\N
9a8f2b41-adfd-4610-998a-2b83a1f4ad3c	95f4935e-5854-4283-b02c-59591b7fa7c5	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-24 21:00:44.180773+00	\N
5985758f-6b38-4e58-9500-7f169af0dcc3	95f4935e-5854-4283-b02c-59591b7fa7c5	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-24 21:00:44.409183+00	\N
4bb87285-f48d-4aaf-b744-aab388de9f3e	95f4935e-5854-4283-b02c-59591b7fa7c5	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-24 21:00:44.664343+00	\N
715f8fa3-8d73-4f63-bfad-973242dcc7f4	95f4935e-5854-4283-b02c-59591b7fa7c5	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-24 21:00:44.732047+00	\N
f9aa42d5-114a-438b-8bef-d2cdcfd66353	95f4935e-5854-4283-b02c-59591b7fa7c5	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-24 21:00:46.068593+00	\N
225b882a-b269-4b83-bd48-1e026f331540	95f4935e-5854-4283-b02c-59591b7fa7c5	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-24 21:00:46.098024+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-24 21:00:32.624345+00	2026-12-24 21:00:32.624345+00
f5f7968b-9ff3-491c-b4cc-59f920027f9d	test-692fdfa5-44e4-4b30-a441-df81c2bf4188	\\x595a910bbd3673bff38eefff5c4ea0c0e709e424a742ad4220c6b21aafdff4e5	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-24 21:00:43.510937+00	\N
\.


--
-- Data for Name: balance_rebuilds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.balance_rebuilds (id, ledger_id, mode, requested_by_api_key_id, started_at, finished_at, accounts_checked, differences, repaired_accounts) FROM stdin;
\.


--
-- Data for Name: consumed_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.consumed_events (consumer_name, event_id, aggregate_type, aggregate_id, aggregate_version, topic, kafka_partition, kafka_offset, consumed_at) FROM stdin;
\.


--
-- Data for Name: consumer_positions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.consumer_positions (consumer_name, aggregate_type, aggregate_id, last_version, updated_at) FROM stdin;
\.


--
-- Data for Name: currencies; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.currencies (code, minor_unit_exponent, name) FROM stdin;
AUD	2	Australian Dollar
CAD	2	Canadian Dollar
CHF	2	Swiss Franc
EUR	2	Euro
GBP	2	Pound Sterling
INR	2	Indian Rupee
JPY	0	Yen
KWD	3	Kuwaiti Dinar
SGD	2	Singapore Dollar
USD	2	US Dollar
\.


--
-- Data for Name: dead_letter_replays; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.dead_letter_replays (dlt_topic, kafka_partition, kafka_offset, target_topic, event_id, replay_id, replayed_by_api_key_id, replayed_at) FROM stdin;
\.


--
-- Data for Name: entries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.entries (id, transaction_id, ledger_id, account_id, currency, direction, amount_minor, status, effective_at, account_version, created_at) FROM stdin;
6813aae4-8f3a-434a-9f85-539ab0929457	1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	95f4935e-5854-4283-b02c-59591b7fa7c5	b9eef957-7cbe-4dad-a60b-f79ea272dbf4	USD	DEBIT	50000	POSTED	2026-12-24 21:00:44.939429+00	1	2026-12-24 21:00:44.910761+00
6cf44e81-e741-4024-b2b3-e086f580ff51	1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	CREDIT	50000	POSTED	2026-12-24 21:00:44.939429+00	1	2026-12-24 21:00:44.910761+00
4afbb61c-df2c-4c73-88d3-11d8e50d19e6	39717878-81f0-4746-a7e8-9b890b68383f	95f4935e-5854-4283-b02c-59591b7fa7c5	b9eef957-7cbe-4dad-a60b-f79ea272dbf4	USD	DEBIT	4000	POSTED	2026-12-24 21:00:45.253114+00	2	2026-12-24 21:00:45.246151+00
f70e1598-64cf-4666-8e62-db1a47d7163f	39717878-81f0-4746-a7e8-9b890b68383f	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	CREDIT	4000	POSTED	2026-12-24 21:00:45.253114+00	2	2026-12-24 21:00:45.246151+00
f180aa39-0bb6-4b10-be66-48f9bea84815	8016be71-638b-4bc7-9678-06c890bab360	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	4000	POSTED	2026-12-24 21:00:45.352012+00	3	2026-12-24 21:00:45.333057+00
6ace018f-9a5c-4755-8969-fd71bbfe6fc4	8016be71-638b-4bc7-9678-06c890bab360	95f4935e-5854-4283-b02c-59591b7fa7c5	b9eef957-7cbe-4dad-a60b-f79ea272dbf4	USD	CREDIT	4000	POSTED	2026-12-24 21:00:45.352012+00	3	2026-12-24 21:00:45.333057+00
28b38b55-10ac-45b5-b6ec-0839d248ddc7	dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	95f4935e-5854-4283-b02c-59591b7fa7c5	9a8f2b41-adfd-4610-998a-2b83a1f4ad3c	USD	DEBIT	10	POSTED	2026-12-24 21:00:45.425255+00	1	2026-12-24 21:00:45.416499+00
daa24c44-920a-4f6c-add0-f885ba53c468	dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	95f4935e-5854-4283-b02c-59591b7fa7c5	36704499-e682-43c3-abcb-79960301cf74	USD	CREDIT	10	POSTED	2026-12-24 21:00:45.425255+00	1	2026-12-24 21:00:45.416499+00
77d37567-3b20-4839-a67a-9d8963a1dd90	12279b22-f165-47ba-b8ed-c31f720f051a	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	1200	DISCARDED	2026-12-24 21:00:45.510644+00	4	2026-12-24 21:00:45.49958+00
316f8139-ca77-4572-84c0-e69874422c98	12279b22-f165-47ba-b8ed-c31f720f051a	95f4935e-5854-4283-b02c-59591b7fa7c5	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	CREDIT	1200	DISCARDED	2026-12-24 21:00:45.510644+00	1	2026-12-24 21:00:45.49958+00
d20501d2-bb84-406e-9fae-7dd181b7ed98	86b402bf-e353-49b7-bdfb-1b7c862a9f33	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	900	POSTED	2026-12-24 21:00:45.627071+00	6	2026-12-24 21:00:45.62092+00
bda05975-2222-43d6-bd12-23b908f33cde	86b402bf-e353-49b7-bdfb-1b7c862a9f33	95f4935e-5854-4283-b02c-59591b7fa7c5	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	CREDIT	900	POSTED	2026-12-24 21:00:45.627071+00	3	2026-12-24 21:00:45.62092+00
79bd54e8-53f2-4fa0-8f98-053fdeb3373d	14099739-45cc-4b36-abb4-27415aaf8a3b	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	700	DISCARDED	2026-12-24 21:00:45.709883+00	7	2026-12-24 21:00:45.704922+00
15728324-9abf-4d5f-ba36-b4d0b081f4cb	14099739-45cc-4b36-abb4-27415aaf8a3b	95f4935e-5854-4283-b02c-59591b7fa7c5	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	CREDIT	700	DISCARDED	2026-12-24 21:00:45.709883+00	4	2026-12-24 21:00:45.704922+00
e7b8cbb6-e74c-4063-80f2-0844e5459291	bd255c56-dbd6-4690-8a2a-8338d2da7ad0	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	300	PENDING	2026-12-24 21:00:45.80896+00	9	2026-12-24 21:00:45.803576+00
f504a1f8-3e76-49d0-9290-4b932290ff22	bd255c56-dbd6-4690-8a2a-8338d2da7ad0	95f4935e-5854-4283-b02c-59591b7fa7c5	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	CREDIT	300	PENDING	2026-12-24 21:00:45.80896+00	6	2026-12-24 21:00:45.803576+00
b93811dc-120c-4c1c-83f3-7e7fcdc13d32	ccd3f048-367d-44e0-b6d1-8b0a9d263be7	95f4935e-5854-4283-b02c-59591b7fa7c5	b9eef957-7cbe-4dad-a60b-f79ea272dbf4	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-24 21:00:45.901875+00
4166c773-9672-4b54-9a75-0556fa374d44	ccd3f048-367d-44e0-b6d1-8b0a9d263be7	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-24 21:00:45.901875+00
dda0f72b-04c7-4935-97a9-bde9abda0949	928a8bb2-0039-40b3-b5e4-51440dffd349	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	1000	POSTED	2026-12-24 21:00:46.173934+00	11	2026-12-24 21:00:46.153555+00
dbf0b136-ba9e-4f25-ba81-0fea5db8c049	928a8bb2-0039-40b3-b5e4-51440dffd349	95f4935e-5854-4283-b02c-59591b7fa7c5	500161b9-52f7-4986-a385-b7eae93830d5	USD	CREDIT	1000	POSTED	2026-12-24 21:00:46.173934+00	1	2026-12-24 21:00:46.153555+00
e9741d2e-8841-4cde-ba68-70fa317a9f51	928a8bb2-0039-40b3-b5e4-51440dffd349	95f4935e-5854-4283-b02c-59591b7fa7c5	225b882a-b269-4b83-bd48-1e026f331540	EUR	DEBIT	1084	POSTED	2026-12-24 21:00:46.173934+00	1	2026-12-24 21:00:46.153555+00
8a8d611f-9a68-4c32-b872-9cbfdaf6e5e0	928a8bb2-0039-40b3-b5e4-51440dffd349	95f4935e-5854-4283-b02c-59591b7fa7c5	f9aa42d5-114a-438b-8bef-d2cdcfd66353	EUR	CREDIT	1084	POSTED	2026-12-24 21:00:46.173934+00	1	2026-12-24 21:00:46.153555+00
2dc493ac-767b-4dc2-9406-1a5624afadce	252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	95f4935e-5854-4283-b02c-59591b7fa7c5	4bb87285-f48d-4aaf-b744-aab388de9f3e	USD	DEBIT	10000	POSTED	2026-12-24 21:00:46.561864+00	1	2026-12-24 21:00:46.549729+00
71ac25df-bfe2-4ee6-895b-0c5814b0437a	252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	CREDIT	9680	POSTED	2026-12-24 21:00:46.561864+00	1	2026-12-24 21:00:46.549729+00
c979f404-f490-4d6f-b6b4-69d4e0946fc2	252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	95f4935e-5854-4283-b02c-59591b7fa7c5	3a42da4e-5256-4c02-beb2-52d68d85739d	USD	CREDIT	320	POSTED	2026-12-24 21:00:46.561864+00	1	2026-12-24 21:00:46.549729+00
cd450e60-bafb-41e0-adf4-2e8e2e58cbe4	67ac4999-f450-4f9e-8490-04fc776960c9	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	DEBIT	3000	POSTED	2026-12-24 21:00:46.758435+00	2	2026-12-24 21:00:46.744292+00
ca58e262-ef10-4edb-a6a8-6ccaefc8d76b	67ac4999-f450-4f9e-8490-04fc776960c9	95f4935e-5854-4283-b02c-59591b7fa7c5	4bb87285-f48d-4aaf-b744-aab388de9f3e	USD	CREDIT	3000	POSTED	2026-12-24 21:00:46.758435+00	2	2026-12-24 21:00:46.744292+00
cabe639e-e678-42e2-acad-c332b3132154	1c84e910-9a3c-4a13-8229-5ec13ea4718e	95f4935e-5854-4283-b02c-59591b7fa7c5	4bb87285-f48d-4aaf-b744-aab388de9f3e	USD	DEBIT	2000	POSTED	2026-12-24 21:00:46.948424+00	3	2026-12-24 21:00:46.940842+00
61beaa57-1c20-48b3-9779-252aec38cd55	1c84e910-9a3c-4a13-8229-5ec13ea4718e	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	CREDIT	1912	POSTED	2026-12-24 21:00:46.948424+00	3	2026-12-24 21:00:46.940842+00
0e1cd884-e0ff-4909-bebd-ae52e311ab16	1c84e910-9a3c-4a13-8229-5ec13ea4718e	95f4935e-5854-4283-b02c-59591b7fa7c5	3a42da4e-5256-4c02-beb2-52d68d85739d	USD	CREDIT	88	POSTED	2026-12-24 21:00:46.948424+00	2	2026-12-24 21:00:46.940842+00
b1c1e02f-5283-4879-81eb-a034e5518837	7622a875-f682-4867-b4d1-c598447bf058	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	DEBIT	2000	POSTED	2026-12-24 21:00:47.081197+00	4	2026-12-24 21:00:47.074376+00
65040db3-7661-448f-8c1e-924a82178398	7622a875-f682-4867-b4d1-c598447bf058	95f4935e-5854-4283-b02c-59591b7fa7c5	4bb87285-f48d-4aaf-b744-aab388de9f3e	USD	CREDIT	2000	POSTED	2026-12-24 21:00:47.081197+00	4	2026-12-24 21:00:47.074376+00
dd07402e-46f3-4ffb-be89-30ab8c63ff29	1858981d-43b6-4607-9de6-a661773ffe9e	95f4935e-5854-4283-b02c-59591b7fa7c5	4bb87285-f48d-4aaf-b744-aab388de9f3e	USD	DEBIT	3500	POSTED	2026-12-24 21:00:47.302803+00	5	2026-12-24 21:00:47.294484+00
83810b8a-1f03-4fc4-9516-55a73c45d959	1858981d-43b6-4607-9de6-a661773ffe9e	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	CREDIT	3368	POSTED	2026-12-24 21:00:47.302803+00	5	2026-12-24 21:00:47.294484+00
87463e96-ba54-4fdc-98ff-be031665f0cf	1858981d-43b6-4607-9de6-a661773ffe9e	95f4935e-5854-4283-b02c-59591b7fa7c5	3a42da4e-5256-4c02-beb2-52d68d85739d	USD	CREDIT	132	POSTED	2026-12-24 21:00:47.302803+00	3	2026-12-24 21:00:47.294484+00
690a9d48-a340-42d4-8728-a9cd41298f6f	436dcc0d-3126-4314-9531-e8e8f2372896	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	4000	DISCARDED	2026-12-24 21:00:47.826274+00	12	2026-12-24 21:00:47.805461+00
5bb91b72-1b08-42f1-b78b-5b49bb696997	436dcc0d-3126-4314-9531-e8e8f2372896	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	CREDIT	4000	DISCARDED	2026-12-24 21:00:47.826274+00	6	2026-12-24 21:00:47.805461+00
c6b526b3-dc76-4b4e-aeec-a10ca054bd6d	aea84cce-b31f-4be6-920a-39d138baf690	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	4000	POSTED	2026-12-24 21:00:47.873701+00	14	2026-12-24 21:00:47.859983+00
39501a6f-e5d5-4cd4-9ca1-cad905b55047	aea84cce-b31f-4be6-920a-39d138baf690	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	CREDIT	4000	POSTED	2026-12-24 21:00:47.873701+00	8	2026-12-24 21:00:47.859983+00
b92eec5b-47c8-4d09-b905-01970b87443a	54743732-f203-428d-80f6-6dfe74a50b5e	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	DEBIT	146	POSTED	2026-12-24 21:00:47.865803+00	9	2026-12-24 21:00:47.859983+00
c0122a9c-8dd7-416f-b4b7-ffd8f91c383d	54743732-f203-428d-80f6-6dfe74a50b5e	95f4935e-5854-4283-b02c-59591b7fa7c5	3a42da4e-5256-4c02-beb2-52d68d85739d	USD	CREDIT	146	POSTED	2026-12-24 21:00:47.865803+00	4	2026-12-24 21:00:47.859983+00
efff6879-9e7a-4908-8077-7da0a4fc4ff1	64ef6d73-fae3-41ea-870d-52ec52192e0b	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	DEBIT	1000	POSTED	2026-12-24 21:00:48.02082+00	10	2026-12-24 21:00:48.011027+00
bae5d44d-c733-447c-afac-75e591bf65e8	64ef6d73-fae3-41ea-870d-52ec52192e0b	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	CREDIT	1000	POSTED	2026-12-24 21:00:48.02082+00	15	2026-12-24 21:00:48.011027+00
0c8ed5c4-3c1f-419e-a96e-d78ce480dde3	ac2639da-80d9-4d45-ab62-3b3e24c54127	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	800	PENDING	2026-12-24 21:00:48.126433+00	16	2026-12-24 21:00:48.108804+00
3cb87300-d5d9-4f88-8570-6499f0f25a9c	ac2639da-80d9-4d45-ab62-3b3e24c54127	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	CREDIT	800	PENDING	2026-12-24 21:00:48.126433+00	11	2026-12-24 21:00:48.108804+00
a275a937-1f33-4dd3-b626-0a4fc521a4be	cb395c05-f7ca-4f2c-9004-10868af3e3dc	95f4935e-5854-4283-b02c-59591b7fa7c5	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	DEBIT	600	DISCARDED	2026-12-24 21:00:48.220822+00	17	2026-12-24 21:00:48.200275+00
91e1c67a-3c9a-467c-947f-e59130ccf262	cb395c05-f7ca-4f2c-9004-10868af3e3dc	95f4935e-5854-4283-b02c-59591b7fa7c5	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	CREDIT	600	DISCARDED	2026-12-24 21:00:48.220822+00	12	2026-12-24 21:00:48.200275+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-24 16:00:32.348701	13	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-24 16:00:32.419109	13	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-24 16:00:32.464232	38	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-24 16:00:32.540639	21	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-24 16:00:32.588029	5	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-24 16:00:32.610487	15	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-24 16:00:32.648182	63	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-24 16:00:32.734281	12	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-24 16:00:32.765302	21	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-24 16:00:32.808718	99	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-24 16:00:32.932169	44	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-24 16:00:33.010781	15	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-24 16:00:33.045411	5	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-24 16:00:33.066039	35	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-24 16:00:33.127377	95	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-24 16:00:33.270666	12	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-24 16:00:33.295554	16	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-24 16:00:33.329412	48	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-24 16:00:33.406424	25	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-24 16:00:33.455245	31	t
21	21	processor integrations	SQL	V21__processor_integrations.sql	1628882992	ledgerline_owner	2026-12-24 16:00:33.512861	30	t
22	22	transactional outbox	SQL	V22__transactional_outbox.sql	1325958976	ledgerline_owner	2026-12-24 16:00:33.559984	70	t
23	23	event consumers	SQL	V23__event_consumers.sql	-848130060	ledgerline_owner	2026-12-24 16:00:33.650254	42	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
34fc3156-54b8-4104-98fe-b40b8c0d8353	95f4935e-5854-4283-b02c-59591b7fa7c5	928a8bb2-0039-40b3-b5e4-51440dffd349	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	f9aa42d5-114a-438b-8bef-d2cdcfd66353	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.153555+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
78220093-e7bc-4b70-a505-b898b453f648	95f4935e-5854-4283-b02c-59591b7fa7c5	12279b22-f165-47ba-b8ed-c31f720f051a	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	1200	CAPTURED	900	86b402bf-e353-49b7-bdfb-1b7c862a9f33	2026-12-25 21:00:45.452353+00	f5f7968b-9ff3-491c-b4cc-59f920027f9d	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:45.49958+00	2026-12-24 21:00:45.62092+00	\N
03bdb9f8-b7f0-47e5-96a7-784f22e41517	95f4935e-5854-4283-b02c-59591b7fa7c5	14099739-45cc-4b36-abb4-27415aaf8a3b	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	700	RELEASED	\N	\N	2026-12-25 21:00:45.68791+00	f5f7968b-9ff3-491c-b4cc-59f920027f9d	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:45.704922+00	2026-12-24 21:00:45.760787+00	\N
55dadf23-46bb-42d1-9a57-74dde33687f8	95f4935e-5854-4283-b02c-59591b7fa7c5	bd255c56-dbd6-4690-8a2a-8338d2da7ad0	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	300	AUTHORIZED	\N	\N	2026-12-25 21:00:45.783164+00	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	2026-12-24 21:00:45.803576+00	\N	\N
ec3c9fee-0195-4eec-990a-d2f56cad6262	95f4935e-5854-4283-b02c-59591b7fa7c5	436dcc0d-3126-4314-9531-e8e8f2372896	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	4000	CAPTURED	4000	aea84cce-b31f-4be6-920a-39d138baf690	2026-12-31 21:00:47.823021+00	f5f7968b-9ff3-491c-b4cc-59f920027f9d	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.805461+00	2026-12-24 21:00:47.859983+00	PAYMENTS
5979e4b9-9503-4c5a-86d3-270c8b31667e	95f4935e-5854-4283-b02c-59591b7fa7c5	ac2639da-80d9-4d45-ab62-3b3e24c54127	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	800	AUTHORIZED	\N	\N	2026-12-31 21:00:48.123682+00	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	2026-12-24 21:00:48.108804+00	\N	PAYMENTS
6e282352-56da-4dea-91df-ce97c79e6945	95f4935e-5854-4283-b02c-59591b7fa7c5	cb395c05-f7ca-4f2c-9004-10868af3e3dc	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	600	RELEASED	\N	\N	2026-12-31 21:00:48.218039+00	f5f7968b-9ff3-491c-b4cc-59f920027f9d	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.200275+00	2026-12-24 21:00:48.300558+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
f5f7968b-9ff3-491c-b4cc-59f920027f9d	48766680-7b8f-47fa-ae87-feed7c1b3f17	95f4935e-5854-4283-b02c-59591b7fa7c5	\\x4a5a532e6bd1f0fc54b0a977dff6db69f1646c4fdb11537acab23eab5724a013	1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	201	{"id":"1f0a54e4-18a7-4bda-9d6e-992d216bdc6f","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T21:00:44.939429Z","createdAt":"2026-12-24T21:00:44.910761Z","bookingSeq":1,"createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"1f0a54e4-18a7-4bda-9d6e-992d216bdc6f","accountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T21:00:44.939429Z"},{"transactionId":"1f0a54e4-18a7-4bda-9d6e-992d216bdc6f","accountId":"b9eef957-7cbe-4dad-a60b-f79ea272dbf4","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T21:00:44.939429Z"}]}	2026-12-24 21:00:44.910761+00	2026-12-24 21:00:44.910761+00	POST_TRANSACTION	TRANSACTION	1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	/v1/transactions/1f0a54e4-18a7-4bda-9d6e-992d216bdc6f
f5f7968b-9ff3-491c-b4cc-59f920027f9d	b3543681-b844-4a3a-9232-b535b3c4aeef	95f4935e-5854-4283-b02c-59591b7fa7c5	\\xe99bfe44f5c1f15d90e6b31cad1689b88b868b975512518f004752e5d55e480c	39717878-81f0-4746-a7e8-9b890b68383f	201	{"id":"39717878-81f0-4746-a7e8-9b890b68383f","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T21:00:45.253114Z","createdAt":"2026-12-24T21:00:45.246151Z","bookingSeq":2,"createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"39717878-81f0-4746-a7e8-9b890b68383f","accountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-24T21:00:45.253114Z"},{"transactionId":"39717878-81f0-4746-a7e8-9b890b68383f","accountId":"b9eef957-7cbe-4dad-a60b-f79ea272dbf4","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-24T21:00:45.253114Z"}]}	2026-12-24 21:00:45.246151+00	2026-12-24 21:00:45.246151+00	POST_TRANSACTION	TRANSACTION	39717878-81f0-4746-a7e8-9b890b68383f	/v1/transactions/39717878-81f0-4746-a7e8-9b890b68383f
f5f7968b-9ff3-491c-b4cc-59f920027f9d	ebdd607a-8642-4d47-83e6-7a53e39eeaab	95f4935e-5854-4283-b02c-59591b7fa7c5	\\x04f0725e368842de1d30186a28424bd1dd0a33eb97b794c2d48b712946dec9e7	8016be71-638b-4bc7-9678-06c890bab360	201	{"id":"8016be71-638b-4bc7-9678-06c890bab360","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","status":"POSTED","kind":"REVERSAL","description":"Reversal of 39717878-81f0-4746-a7e8-9b890b68383f","externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T21:00:45.352012Z","createdAt":"2026-12-24T21:00:45.333057Z","bookingSeq":3,"createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","reversesTransactionId":"39717878-81f0-4746-a7e8-9b890b68383f","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"8016be71-638b-4bc7-9678-06c890bab360","accountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-24T21:00:45.352012Z"},{"transactionId":"8016be71-638b-4bc7-9678-06c890bab360","accountId":"b9eef957-7cbe-4dad-a60b-f79ea272dbf4","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-24T21:00:45.352012Z"}]}	2026-12-24 21:00:45.333057+00	2026-12-24 21:00:45.333057+00	REVERSE_TRANSACTION	TRANSACTION	8016be71-638b-4bc7-9678-06c890bab360	/v1/transactions/8016be71-638b-4bc7-9678-06c890bab360
f5f7968b-9ff3-491c-b4cc-59f920027f9d	a8de1c2c-da67-4a27-94d7-7f1fae6c0cd7	95f4935e-5854-4283-b02c-59591b7fa7c5	\\xa287086b2609ad9f025ac30717cd5ff9ca1fa4949ab75da1950b0503a3c9efe8	dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	201	{"id":"dd5ba9d9-a8b9-4792-9954-7c06d720f3eb","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T21:00:45.425255Z","createdAt":"2026-12-24T21:00:45.416499Z","bookingSeq":4,"createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","reversesTransactionId":null,"adjustsTransactionId":"39717878-81f0-4746-a7e8-9b890b68383f","reason":"bank fee correction","entries":[{"transactionId":"dd5ba9d9-a8b9-4792-9954-7c06d720f3eb","accountId":"36704499-e682-43c3-abcb-79960301cf74","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T21:00:45.425255Z"},{"transactionId":"dd5ba9d9-a8b9-4792-9954-7c06d720f3eb","accountId":"9a8f2b41-adfd-4610-998a-2b83a1f4ad3c","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T21:00:45.425255Z"}]}	2026-12-24 21:00:45.416499+00	2026-12-24 21:00:45.416499+00	POST_TRANSACTION	TRANSACTION	dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	/v1/transactions/dd5ba9d9-a8b9-4792-9954-7c06d720f3eb
f5f7968b-9ff3-491c-b4cc-59f920027f9d	e3fa42cd-12ae-4fcd-b312-d189d0ca270d	95f4935e-5854-4283-b02c-59591b7fa7c5	\\x8753841d5ecd569a8ec525cea851af7d98fdc51c20db3ff57e1c1e4b73654c0b	12279b22-f165-47ba-b8ed-c31f720f051a	201	{"id":"78220093-e7bc-4b70-a505-b898b453f648","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","state":"AUTHORIZED","sourceAccountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","destinationAccountId":"a61b2707-f9ba-48c7-b9b1-50f4b60689f6","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"12279b22-f165-47ba-b8ed-c31f720f051a","captureTransactionId":null,"expiresAt":"2026-12-25T21:00:45.452353Z","createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","closedBy":null,"createdAt":"2026-12-24T21:00:45.499580Z","closedAt":null}	2026-12-24 21:00:45.49958+00	2026-12-24 21:00:45.49958+00	AUTHORIZE_HOLD	HOLD	78220093-e7bc-4b70-a505-b898b453f648	/v1/holds/78220093-e7bc-4b70-a505-b898b453f648
f5f7968b-9ff3-491c-b4cc-59f920027f9d	140e73a6-6122-4882-baaf-7de4a74f0a1f	95f4935e-5854-4283-b02c-59591b7fa7c5	\\xfc1ea36e66393d526ecb32e6d601a6d7d93c10cce0a17b5966e18009aaa72320	86b402bf-e353-49b7-bdfb-1b7c862a9f33	200	{"id":"78220093-e7bc-4b70-a505-b898b453f648","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","state":"CAPTURED","sourceAccountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","destinationAccountId":"a61b2707-f9ba-48c7-b9b1-50f4b60689f6","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"12279b22-f165-47ba-b8ed-c31f720f051a","captureTransactionId":"86b402bf-e353-49b7-bdfb-1b7c862a9f33","expiresAt":"2026-12-25T21:00:45.452353Z","createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","closedBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","createdAt":"2026-12-24T21:00:45.499580Z","closedAt":"2026-12-24T21:00:45.620920Z"}	2026-12-24 21:00:45.62092+00	2026-12-24 21:00:45.62092+00	CAPTURE_HOLD	HOLD	78220093-e7bc-4b70-a505-b898b453f648	/v1/holds/78220093-e7bc-4b70-a505-b898b453f648
f5f7968b-9ff3-491c-b4cc-59f920027f9d	01d0ff49-ddca-44a9-947c-33e87b5d27fe	95f4935e-5854-4283-b02c-59591b7fa7c5	\\x698f879fdaf7b601160d047503b2e799289711a1d4c8cb7ba02667f8a7709ce2	14099739-45cc-4b36-abb4-27415aaf8a3b	201	{"id":"03bdb9f8-b7f0-47e5-96a7-784f22e41517","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","state":"AUTHORIZED","sourceAccountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","destinationAccountId":"a61b2707-f9ba-48c7-b9b1-50f4b60689f6","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"14099739-45cc-4b36-abb4-27415aaf8a3b","captureTransactionId":null,"expiresAt":"2026-12-25T21:00:45.687910Z","createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","closedBy":null,"createdAt":"2026-12-24T21:00:45.704922Z","closedAt":null}	2026-12-24 21:00:45.704922+00	2026-12-24 21:00:45.704922+00	AUTHORIZE_HOLD	HOLD	03bdb9f8-b7f0-47e5-96a7-784f22e41517	/v1/holds/03bdb9f8-b7f0-47e5-96a7-784f22e41517
f5f7968b-9ff3-491c-b4cc-59f920027f9d	33a89951-3adc-4da1-9e6f-1cd5a997a9e1	95f4935e-5854-4283-b02c-59591b7fa7c5	\\x6393f4bdf4d7612420baf5eb5e259ecaa9b5a02345bc0d652d69ee8cb7935909	\N	200	{"id":"03bdb9f8-b7f0-47e5-96a7-784f22e41517","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","state":"RELEASED","sourceAccountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","destinationAccountId":"a61b2707-f9ba-48c7-b9b1-50f4b60689f6","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"14099739-45cc-4b36-abb4-27415aaf8a3b","captureTransactionId":null,"expiresAt":"2026-12-25T21:00:45.687910Z","createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","closedBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","createdAt":"2026-12-24T21:00:45.704922Z","closedAt":"2026-12-24T21:00:45.760787Z"}	2026-12-24 21:00:45.760787+00	2026-12-24 21:00:45.760787+00	RELEASE_HOLD	HOLD	03bdb9f8-b7f0-47e5-96a7-784f22e41517	/v1/holds/03bdb9f8-b7f0-47e5-96a7-784f22e41517
f5f7968b-9ff3-491c-b4cc-59f920027f9d	88bdd6a7-77c2-4bd2-90b7-70c98f59b395	95f4935e-5854-4283-b02c-59591b7fa7c5	\\x8b2ee892d43994b52220c78a5fe1f407a562914ebdbc49999126f829b12ba444	bd255c56-dbd6-4690-8a2a-8338d2da7ad0	201	{"id":"55dadf23-46bb-42d1-9a57-74dde33687f8","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","state":"AUTHORIZED","sourceAccountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","destinationAccountId":"a61b2707-f9ba-48c7-b9b1-50f4b60689f6","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"bd255c56-dbd6-4690-8a2a-8338d2da7ad0","captureTransactionId":null,"expiresAt":"2026-12-25T21:00:45.783164Z","createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","closedBy":null,"createdAt":"2026-12-24T21:00:45.803576Z","closedAt":null}	2026-12-24 21:00:45.803576+00	2026-12-24 21:00:45.803576+00	AUTHORIZE_HOLD	HOLD	55dadf23-46bb-42d1-9a57-74dde33687f8	/v1/holds/55dadf23-46bb-42d1-9a57-74dde33687f8
f5f7968b-9ff3-491c-b4cc-59f920027f9d	efafd87f-5ff6-4fa0-be84-a72f9971ee05	95f4935e-5854-4283-b02c-59591b7fa7c5	\\x10f4c8c6ec21a0a06a7e0b71242d0a7a1073ed27dfa613595118c228db176146	ccd3f048-367d-44e0-b6d1-8b0a9d263be7	201	{"id":"ccd3f048-367d-44e0-b6d1-8b0a9d263be7","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-24T21:00:45.901875Z","bookingSeq":9,"createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"ccd3f048-367d-44e0-b6d1-8b0a9d263be7","accountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"ccd3f048-367d-44e0-b6d1-8b0a9d263be7","accountId":"b9eef957-7cbe-4dad-a60b-f79ea272dbf4","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-24 21:00:45.901875+00	2026-12-24 21:00:45.901875+00	POST_TRANSACTION	TRANSACTION	ccd3f048-367d-44e0-b6d1-8b0a9d263be7	/v1/transactions/ccd3f048-367d-44e0-b6d1-8b0a9d263be7
f5f7968b-9ff3-491c-b4cc-59f920027f9d	be4f7e51-70d2-412c-bcdb-ebd0345bacf5	95f4935e-5854-4283-b02c-59591b7fa7c5	\\xb21e8fede3873242f95b08882a302f55efb89e613cc83c9a125ce8183b55b217	928a8bb2-0039-40b3-b5e4-51440dffd349	201	{"id":"34fc3156-54b8-4104-98fe-b40b8c0d8353","ledgerId":"95f4935e-5854-4283-b02c-59591b7fa7c5","transactionId":"928a8bb2-0039-40b3-b5e4-51440dffd349","sourceAccountId":"0f1b3a78-ce8a-4482-8b2a-bd3326cb267c","targetAccountId":"f9aa42d5-114a-438b-8bef-d2cdcfd66353","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"f5f7968b-9ff3-491c-b4cc-59f920027f9d","createdAt":"2026-12-24T21:00:46.153555Z"}	2026-12-24 21:00:46.153555+00	2026-12-24 21:00:46.153555+00	CONVERT_FX	FX_CONVERSION	34fc3156-54b8-4104-98fe-b40b8c0d8353	/v1/fx-conversions/34fc3156-54b8-4104-98fe-b40b8c0d8353
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason) FROM stdin;
1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	transfer	2026-12-24 21:00:44.939429+00	2026-12-24 21:00:44.910761+00	1	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	STANDARD	\N	\N	\N
39717878-81f0-4746-a7e8-9b890b68383f	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	transfer	2026-12-24 21:00:45.253114+00	2026-12-24 21:00:45.246151+00	2	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	STANDARD	\N	\N	\N
8016be71-638b-4bc7-9678-06c890bab360	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Reversal of 39717878-81f0-4746-a7e8-9b890b68383f	2026-12-24 21:00:45.352012+00	2026-12-24 21:00:45.333057+00	3	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	REVERSAL	39717878-81f0-4746-a7e8-9b890b68383f	\N	\N
dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	\N	2026-12-24 21:00:45.425255+00	2026-12-24 21:00:45.416499+00	4	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	ADJUSTMENT	\N	39717878-81f0-4746-a7e8-9b890b68383f	bank fee correction
12279b22-f165-47ba-b8ed-c31f720f051a	95f4935e-5854-4283-b02c-59591b7fa7c5	ARCHIVED	\N	2026-12-24 21:00:45.510644+00	2026-12-24 21:00:45.49958+00	5	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
86b402bf-e353-49b7-bdfb-1b7c862a9f33	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Capture of hold 78220093-e7bc-4b70-a505-b898b453f648	2026-12-24 21:00:45.627071+00	2026-12-24 21:00:45.62092+00	6	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_CAPTURE	\N	\N	\N
14099739-45cc-4b36-abb4-27415aaf8a3b	95f4935e-5854-4283-b02c-59591b7fa7c5	ARCHIVED	\N	2026-12-24 21:00:45.709883+00	2026-12-24 21:00:45.704922+00	7	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
bd255c56-dbd6-4690-8a2a-8338d2da7ad0	95f4935e-5854-4283-b02c-59591b7fa7c5	PENDING	\N	2026-12-24 21:00:45.80896+00	2026-12-24 21:00:45.803576+00	8	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
ccd3f048-367d-44e0-b6d1-8b0a9d263be7	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-24 21:00:45.901875+00	9	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	STANDARD	\N	\N	\N
928a8bb2-0039-40b3-b5e4-51440dffd349	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	\N	2026-12-24 21:00:46.173934+00	2026-12-24 21:00:46.153555+00	10	f5f7968b-9ff3-491c-b4cc-59f920027f9d	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N
252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Capture of payment 7e629b50-c2e2-4a06-861a-ae34cb7db98a	2026-12-24 21:00:46.561864+00	2026-12-24 21:00:46.549729+00	11	00000000-0000-0000-0000-000000000000	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
67ac4999-f450-4f9e-8490-04fc776960c9	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Refund d2520ad3-61ce-4929-abe7-12a7fd3137e7 of payment 7e629b50-c2e2-4a06-861a-ae34cb7db98a	2026-12-24 21:00:46.758435+00	2026-12-24 21:00:46.744292+00	12	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	REFUND	\N	\N	\N
1c84e910-9a3c-4a13-8229-5ec13ea4718e	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Capture of payment 1764d109-3bdf-4c3b-8582-418ad6addfaa	2026-12-24 21:00:46.948424+00	2026-12-24 21:00:46.940842+00	13	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
7622a875-f682-4867-b4d1-c598447bf058	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Refund 230b5f1d-5216-4d5d-929b-1e0be146a8ce of payment 1764d109-3bdf-4c3b-8582-418ad6addfaa	2026-12-24 21:00:47.081197+00	2026-12-24 21:00:47.074376+00	14	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	REFUND	\N	\N	\N
1858981d-43b6-4607-9de6-a661773ffe9e	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Capture of payment 16a52196-f4ad-48fe-b4a5-b674db1c996b	2026-12-24 21:00:47.302803+00	2026-12-24 21:00:47.294484+00	15	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
436dcc0d-3126-4314-9531-e8e8f2372896	95f4935e-5854-4283-b02c-59591b7fa7c5	ARCHIVED	Payment 5f748a5b-3c40-4d5b-b883-34af69b08da4	2026-12-24 21:00:47.826274+00	2026-12-24 21:00:47.805461+00	16	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
aea84cce-b31f-4be6-920a-39d138baf690	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Capture of hold ec3c9fee-0195-4eec-990a-d2f56cad6262	2026-12-24 21:00:47.873701+00	2026-12-24 21:00:47.859983+00	17	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_CAPTURE	\N	\N	\N
54743732-f203-428d-80f6-6dfe74a50b5e	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Fee of hold capture ec3c9fee-0195-4eec-990a-d2f56cad6262	2026-12-24 21:00:47.865803+00	2026-12-24 21:00:47.859983+00	18	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	PAYMENT_FEE	\N	\N	\N
64ef6d73-fae3-41ea-870d-52ec52192e0b	95f4935e-5854-4283-b02c-59591b7fa7c5	POSTED	Refund 7a797b01-0b4c-448f-84e2-00c59702363c of payment 5f748a5b-3c40-4d5b-b883-34af69b08da4	2026-12-24 21:00:48.02082+00	2026-12-24 21:00:48.011027+00	19	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	REFUND	\N	\N	\N
ac2639da-80d9-4d45-ab62-3b3e24c54127	95f4935e-5854-4283-b02c-59591b7fa7c5	PENDING	Payment 9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	2026-12-24 21:00:48.126433+00	2026-12-24 21:00:48.108804+00	20	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
cb395c05-f7ca-4f2c-9004-10868af3e3dc	95f4935e-5854-4283-b02c-59591b7fa7c5	ARCHIVED	Payment 4c9d818d-adb0-4aca-ae90-63429dbfb2eb	2026-12-24 21:00:48.220822+00	2026-12-24 21:00:48.200275+00	21	f5f7968b-9ff3-491c-b4cc-59f920027f9d	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
95f4935e-5854-4283-b02c-59591b7fa7c5	ledger-78a52e64-f276-415b-8e74-418c73cbc914	USD	2026-12-24 21:00:44.180773+00
\.


--
-- Data for Name: merchant_activity; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchant_activity (projection_version, event_id, merchant_id, ledger_id, payment_id, aggregate_version, event_type, refund_id, refund_status, from_status, status, cause, method, amount_minor, captured_amount_minor, fee_minor, refund_amount_minor, refunded_minor, currency, occurred_at, applied_at) FROM stdin;
\.


--
-- Data for Name: merchants; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchants (id, ledger_id, code, name, currency, payable_account_id, fee_bps, fee_fixed_minor, created_by_api_key_id, created_at) FROM stdin;
608b1335-08fc-4514-acde-b86d2e62786a	95f4935e-5854-4283-b02c-59591b7fa7c5	M1	Merchant one	USD	5985758f-6b38-4e58-9500-7f169af0dcc3	290	30	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:44.409183+00
\.


--
-- Data for Name: outbox_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.outbox_events (id, seq, aggregate_type, aggregate_id, aggregate_version, ledger_id, source_table, source_id, topic, partition_key, event_type, schema_subject, payload_json, created_at, published_at, publish_attempts, last_error) FROM stdin;
1e0b7729-e1d7-493f-8efe-29af83abe4a0	1	LEDGER_TRANSACTION	1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	ledgerline.ledger.transactions	1f0a54e4-18a7-4bda-9d6e-992d216bdc6f	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "6813aae4-8f3a-434a-9f85-539ab0929457", "direction": "DEBIT", "account_id": "b9eef957-7cbe-4dad-a60b-f79ea272dbf4", "amount_minor": 50000, "account_version": 1}, {"currency": "USD", "entry_id": "6cf44e81-e741-4024-b2b3-e086f580ff51", "direction": "CREDIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 50000, "account_version": 1}], "envelope": {"event_id": "1e0b7729-e1d7-493f-8efe-29af83abe4a0", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146044939429, "recorded_at": 1798146045130178, "aggregate_id": "1f0a54e4-18a7-4bda-9d6e-992d216bdc6f", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "4efa38ea-fb52-4e65-87bc-5c0a1cd3c206", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 1, "description": {"string": "transfer"}, "effective_at": 1798146044939429, "transaction_id": "1f0a54e4-18a7-4bda-9d6e-992d216bdc6f", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:44.910761+00	\N	0	\N
9aa2dfac-0357-4250-ad1f-ae4cadec0418	2	LEDGER_TRANSACTION	39717878-81f0-4746-a7e8-9b890b68383f	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	39717878-81f0-4746-a7e8-9b890b68383f	ledgerline.ledger.transactions	39717878-81f0-4746-a7e8-9b890b68383f	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "4afbb61c-df2c-4c73-88d3-11d8e50d19e6", "direction": "DEBIT", "account_id": "b9eef957-7cbe-4dad-a60b-f79ea272dbf4", "amount_minor": 4000, "account_version": 2}, {"currency": "USD", "entry_id": "f70e1598-64cf-4666-8e62-db1a47d7163f", "direction": "CREDIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 4000, "account_version": 2}], "envelope": {"event_id": "9aa2dfac-0357-4250-ad1f-ae4cadec0418", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146045253114, "recorded_at": 1798146045272022, "aggregate_id": "39717878-81f0-4746-a7e8-9b890b68383f", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "8fb60b30-c1d3-4c6b-be36-cc7d11ce5ec2", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 2, "description": {"string": "transfer"}, "effective_at": 1798146045253114, "transaction_id": "39717878-81f0-4746-a7e8-9b890b68383f", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:45.246151+00	\N	0	\N
dc097bd9-2fc9-41f8-9b9a-35d04372fe33	3	LEDGER_TRANSACTION	8016be71-638b-4bc7-9678-06c890bab360	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	8016be71-638b-4bc7-9678-06c890bab360	ledgerline.ledger.transactions	8016be71-638b-4bc7-9678-06c890bab360	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "f180aa39-0bb6-4b10-be66-48f9bea84815", "direction": "DEBIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 4000, "account_version": 3}, {"currency": "USD", "entry_id": "6ace018f-9a5c-4755-8969-fd71bbfe6fc4", "direction": "CREDIT", "account_id": "b9eef957-7cbe-4dad-a60b-f79ea272dbf4", "amount_minor": 4000, "account_version": 3}], "envelope": {"event_id": "dc097bd9-2fc9-41f8-9b9a-35d04372fe33", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146045352012, "recorded_at": 1798146045370991, "aggregate_id": "8016be71-638b-4bc7-9678-06c890bab360", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "aeed2c22-e252-46c0-a262-332927f48416", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 3, "description": {"string": "Reversal of 39717878-81f0-4746-a7e8-9b890b68383f"}, "effective_at": 1798146045352012, "transaction_id": "8016be71-638b-4bc7-9678-06c890bab360", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": {"string": "39717878-81f0-4746-a7e8-9b890b68383f"}}	2026-12-24 21:00:45.333057+00	\N	0	\N
e377bc1b-3d77-4b77-bd8e-0f75d0cdb115	4	LEDGER_TRANSACTION	dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	ledgerline.ledger.transactions	dd5ba9d9-a8b9-4792-9954-7c06d720f3eb	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "bank fee correction"}, "entries": [{"currency": "USD", "entry_id": "28b38b55-10ac-45b5-b6ec-0839d248ddc7", "direction": "DEBIT", "account_id": "9a8f2b41-adfd-4610-998a-2b83a1f4ad3c", "amount_minor": 10, "account_version": 1}, {"currency": "USD", "entry_id": "daa24c44-920a-4f6c-add0-f885ba53c468", "direction": "CREDIT", "account_id": "36704499-e682-43c3-abcb-79960301cf74", "amount_minor": 10, "account_version": 1}], "envelope": {"event_id": "e377bc1b-3d77-4b77-bd8e-0f75d0cdb115", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146045425255, "recorded_at": 1798146045437407, "aggregate_id": "dd5ba9d9-a8b9-4792-9954-7c06d720f3eb", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "09b98b21-2a0c-47f2-bff7-7686f0336622", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 4, "description": null, "effective_at": 1798146045425255, "transaction_id": "dd5ba9d9-a8b9-4792-9954-7c06d720f3eb", "external_reference": null, "adjusts_transaction_id": {"string": "39717878-81f0-4746-a7e8-9b890b68383f"}, "reverses_transaction_id": null}	2026-12-24 21:00:45.416499+00	\N	0	\N
f0a48120-d4e5-415e-b6cd-86a2bd653d00	10	PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	45c01f43-c919-45b9-9a86-adc7e56f3871	ledgerline.payments	7e629b50-c2e2-4a06-861a-ae34cb7db98a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f0a48120-d4e5-415e-b6cd-86a2bd653d00", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046285709, "recorded_at": 1798146046314611, "aggregate_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "aggregate_type": "PAYMENT", "correlation_id": "2111170f-bf5e-4ddb-b4f4-cc5be8a2e201", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 10000, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:46.285709+00	\N	0	\N
c524b4c0-4e82-4562-8d32-867ee5d5435b	5	LEDGER_TRANSACTION	86b402bf-e353-49b7-bdfb-1b7c862a9f33	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	86b402bf-e353-49b7-bdfb-1b7c862a9f33	ledgerline.ledger.transactions	86b402bf-e353-49b7-bdfb-1b7c862a9f33	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "d20501d2-bb84-406e-9fae-7dd181b7ed98", "direction": "DEBIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 900, "account_version": 6}, {"currency": "USD", "entry_id": "bda05975-2222-43d6-bd12-23b908f33cde", "direction": "CREDIT", "account_id": "a61b2707-f9ba-48c7-b9b1-50f4b60689f6", "amount_minor": 900, "account_version": 3}], "envelope": {"event_id": "c524b4c0-4e82-4562-8d32-867ee5d5435b", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146045627071, "recorded_at": 1798146045663208, "aggregate_id": "86b402bf-e353-49b7-bdfb-1b7c862a9f33", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "5605e0c3-5490-42c1-9cf9-bb2a661b9eb7", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 6, "description": {"string": "Capture of hold 78220093-e7bc-4b70-a505-b898b453f648"}, "effective_at": 1798146045627071, "transaction_id": "86b402bf-e353-49b7-bdfb-1b7c862a9f33", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:45.62092+00	\N	0	\N
a98ab386-11ad-42fb-81de-3845799859b9	6	LEDGER_TRANSACTION	ccd3f048-367d-44e0-b6d1-8b0a9d263be7	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	ccd3f048-367d-44e0-b6d1-8b0a9d263be7	ledgerline.ledger.transactions	ccd3f048-367d-44e0-b6d1-8b0a9d263be7	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "b93811dc-120c-4c1c-83f3-7e7fcdc13d32", "direction": "DEBIT", "account_id": "b9eef957-7cbe-4dad-a60b-f79ea272dbf4", "amount_minor": 2500, "account_version": 4}, {"currency": "USD", "entry_id": "4166c773-9672-4b54-9a75-0556fa374d44", "direction": "CREDIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 2500, "account_version": 10}], "envelope": {"event_id": "a98ab386-11ad-42fb-81de-3845799859b9", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1794355200000000, "recorded_at": 1798146045920923, "aggregate_id": "ccd3f048-367d-44e0-b6d1-8b0a9d263be7", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "c8a698c0-729b-4f30-bb9b-84e3441e822e", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 9, "description": {"string": "transfer"}, "effective_at": 1794355200000000, "transaction_id": "ccd3f048-367d-44e0-b6d1-8b0a9d263be7", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:45.901875+00	\N	0	\N
2c64e532-ef3a-4e2f-ba53-8b6d36c64688	7	ACCOUNTING_PERIOD	c799bc54-452d-44e6-8291-05a39e14b53c	1	95f4935e-5854-4283-b02c-59591b7fa7c5	accounting_periods	c799bc54-452d-44e6-8291-05a39e14b53c	ledgerline.periods	c799bc54-452d-44e6-8291-05a39e14b53c	AccountingPeriodClosed	com.ledgerline.events.v1.AccountingPeriodClosed	{"ends_at": 1796083200000000, "envelope": {"event_id": "2c64e532-ef3a-4e2f-ba53-8b6d36c64688", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "AccountingPeriodClosed", "occurred_at": 1798146045965986, "recorded_at": 1798146045984463, "aggregate_id": "c799bc54-452d-44e6-8291-05a39e14b53c", "aggregate_type": "ACCOUNTING_PERIOD", "correlation_id": "4e1531be-d35c-4416-a14f-9628962559b8", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798146045965986, "closed_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "period_id": "c799bc54-452d-44e6-8291-05a39e14b53c", "starts_at": 1793491200000000, "closing_balances": [{"currency": "USD", "account_id": "0d1ef6e5-4832-4b01-ba8f-eb30d3cfb292", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "posted_debits_minor": 0, "posted_credits_minor": 2500}, {"currency": "USD", "account_id": "36704499-e682-43c3-abcb-79960301cf74", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "3a42da4e-5256-4c02-beb2-52d68d85739d", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "4bb87285-f48d-4aaf-b744-aab388de9f3e", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "500161b9-52f7-4986-a385-b7eae93830d5", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "706b839b-6df2-4996-ba85-5fc4c032e595", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "715f8fa3-8d73-4f63-bfad-973242dcc7f4", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "9a8f2b41-adfd-4610-998a-2b83a1f4ad3c", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "a61b2707-f9ba-48c7-b9b1-50f4b60689f6", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "b9eef957-7cbe-4dad-a60b-f79ea272dbf4", "posted_debits_minor": 2500, "posted_credits_minor": 0}]}	2026-12-24 21:00:45.957249+00	\N	0	\N
b780d541-32a5-4e18-8093-cb908d3e7388	8	LEDGER_TRANSACTION	928a8bb2-0039-40b3-b5e4-51440dffd349	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	928a8bb2-0039-40b3-b5e4-51440dffd349	ledgerline.ledger.transactions	928a8bb2-0039-40b3-b5e4-51440dffd349	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "FX_CONVERSION", "reason": null, "entries": [{"currency": "USD", "entry_id": "dda0f72b-04c7-4935-97a9-bde9abda0949", "direction": "DEBIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 1000, "account_version": 11}, {"currency": "USD", "entry_id": "dbf0b136-ba9e-4f25-ba81-0fea5db8c049", "direction": "CREDIT", "account_id": "500161b9-52f7-4986-a385-b7eae93830d5", "amount_minor": 1000, "account_version": 1}, {"currency": "EUR", "entry_id": "e9741d2e-8841-4cde-ba68-70fa317a9f51", "direction": "DEBIT", "account_id": "225b882a-b269-4b83-bd48-1e026f331540", "amount_minor": 1084, "account_version": 1}, {"currency": "EUR", "entry_id": "8a8d611f-9a68-4c32-b872-9cbfdaf6e5e0", "direction": "CREDIT", "account_id": "f9aa42d5-114a-438b-8bef-d2cdcfd66353", "amount_minor": 1084, "account_version": 1}], "envelope": {"event_id": "b780d541-32a5-4e18-8093-cb908d3e7388", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146046173934, "recorded_at": 1798146046184341, "aggregate_id": "928a8bb2-0039-40b3-b5e4-51440dffd349", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "e1fb3feb-9bb4-4f1a-b637-ce722d2d92d1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 10, "description": null, "effective_at": 1798146046173934, "transaction_id": "928a8bb2-0039-40b3-b5e4-51440dffd349", "external_reference": {"string": "fx-upgrade"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:46.153555+00	\N	0	\N
62246c5d-6e6b-4c0a-8cc8-971d5f22f5cd	9	FX_CONVERSION	34fc3156-54b8-4104-98fe-b40b8c0d8353	1	95f4935e-5854-4283-b02c-59591b7fa7c5	fx_conversions	34fc3156-54b8-4104-98fe-b40b8c0d8353	ledgerline.fx	34fc3156-54b8-4104-98fe-b40b8c0d8353	FxConversionExecuted	com.ledgerline.events.v1.FxConversionExecuted	{"rate": "1.0845", "envelope": {"event_id": "62246c5d-6e6b-4c0a-8cc8-971d5f22f5cd", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "FxConversionExecuted", "occurred_at": 1798146046173934, "recorded_at": 1798146046196681, "aggregate_id": "34fc3156-54b8-4104-98fe-b40b8c0d8353", "aggregate_type": "FX_CONVERSION", "correlation_id": "e1fb3feb-9bb4-4f1a-b637-ce722d2d92d1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "rate_source": "treasury-desk", "effective_at": 1798146046173934, "conversion_id": "34fc3156-54b8-4104-98fe-b40b8c0d8353", "rounding_mode": "HALF_EVEN", "residual_minor": "0.5", "transaction_id": "928a8bb2-0039-40b3-b5e4-51440dffd349", "quote_reference": "quote-upgrade", "source_currency": "USD", "target_currency": "EUR", "source_account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "target_account_id": "f9aa42d5-114a-438b-8bef-d2cdcfd66353", "source_amount_minor": 1000, "target_amount_minor": 1084, "unrounded_target_minor": "1084.5"}	2026-12-24 21:00:46.153555+00	\N	0	\N
a54abfc1-3855-46c3-9893-fcfc5830ccea	11	PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	c248afca-ee91-4288-9d48-bd9b72fa8db8	ledgerline.payments	7e629b50-c2e2-4a06-861a-ae34cb7db98a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a54abfc1-3855-46c3-9893-fcfc5830ccea", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046285709, "recorded_at": 1798146046383190, "aggregate_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "aggregate_type": "PAYMENT", "correlation_id": "2111170f-bf5e-4ddb-b4f4-cc5be8a2e201", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZING", "attempt_id": {"string": "bfcbf024-f347-474b-877f-a69cc2bb834e"}, "payment_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 10000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.285709+00	\N	0	\N
7727d875-4b7d-4e71-975b-27e6f9f2aadd	12	PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	fff5574a-0390-44df-9d68-fe446179dd0c	ledgerline.payments	7e629b50-c2e2-4a06-861a-ae34cb7db98a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CALLBACK_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7727d875-4b7d-4e71-975b-27e6f9f2aadd", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046471924, "recorded_at": 1798146046505156, "aggregate_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "aggregate_type": "PAYMENT", "correlation_id": "20ce1124-73aa-45ce-904b-3a1468f4708b", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "AUTHORIZED", "attempt_id": {"string": "bfcbf024-f347-474b-877f-a69cc2bb834e"}, "payment_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 10000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.471924+00	\N	0	\N
ceecc938-bdee-48f2-bda8-73e5f14fa06d	13	PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	4	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	093818dd-fa40-4cb4-8686-f3d106b48746	ledgerline.payments	7e629b50-c2e2-4a06-861a-ae34cb7db98a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ceecc938-bdee-48f2-bda8-73e5f14fa06d", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046525524, "recorded_at": 1798146046537221, "aggregate_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "aggregate_type": "PAYMENT", "correlation_id": "20ce1124-73aa-45ce-904b-3a1468f4708b", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "CAPTURING", "attempt_id": {"string": "249a03a6-0d4e-4974-8867-f83eb3e4c516"}, "payment_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 10000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.525524+00	\N	0	\N
3a99507f-ad16-4be8-b9a1-35f964501d86	14	LEDGER_TRANSACTION	252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	ledgerline.ledger.transactions	252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "2dc493ac-767b-4dc2-9406-1a5624afadce", "direction": "DEBIT", "account_id": "4bb87285-f48d-4aaf-b744-aab388de9f3e", "amount_minor": 10000, "account_version": 1}, {"currency": "USD", "entry_id": "71ac25df-bfe2-4ee6-895b-0c5814b0437a", "direction": "CREDIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 9680, "account_version": 1}, {"currency": "USD", "entry_id": "c979f404-f490-4d6f-b6b4-69d4e0946fc2", "direction": "CREDIT", "account_id": "3a42da4e-5256-4c02-beb2-52d68d85739d", "amount_minor": 320, "account_version": 1}], "envelope": {"event_id": "3a99507f-ad16-4be8-b9a1-35f964501d86", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146046561864, "recorded_at": 1798146046575182, "aggregate_id": "252c1493-3cf7-4cae-9cf8-9aaefe37b1a7", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "20ce1124-73aa-45ce-904b-3a1468f4708b", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 11, "description": {"string": "Capture of payment 7e629b50-c2e2-4a06-861a-ae34cb7db98a"}, "effective_at": 1798146046561864, "transaction_id": "252c1493-3cf7-4cae-9cf8-9aaefe37b1a7", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:46.549729+00	\N	0	\N
d085f67a-f923-424e-9064-b6d0a8e7b4a7	15	PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	5	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	78096c38-fcfe-4477-bec8-293bc6a0ddc8	ledgerline.payments	7e629b50-c2e2-4a06-861a-ae34cb7db98a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d085f67a-f923-424e-9064-b6d0a8e7b4a7", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046549729, "recorded_at": 1798146046585427, "aggregate_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "aggregate_type": "PAYMENT", "correlation_id": "20ce1124-73aa-45ce-904b-3a1468f4708b", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 320}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "CAPTURED", "attempt_id": {"string": "249a03a6-0d4e-4974-8867-f83eb3e4c516"}, "payment_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "from_status": {"string": "CAPTURING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.549729+00	\N	0	\N
e908c696-f889-451f-a4ba-aec8cfdd888b	16	PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	6	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	774cfa67-1ce7-4299-930e-a25d9c1316f4	ledgerline.payments	7e629b50-c2e2-4a06-861a-ae34cb7db98a	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 3000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e908c696-f889-451f-a4ba-aec8cfdd888b", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "RefundStatusChanged", "occurred_at": 1798146046688260, "recorded_at": 1798146046713475, "aggregate_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "aggregate_type": "PAYMENT", "correlation_id": "d20b52bb-7995-4990-b82b-cabba7a78732", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 320}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "refund_id": "d2520ad3-61ce-4929-abe7-12a7fd3137e7", "attempt_id": {"string": "db3adb9e-0958-43bc-b8de-dacddae417c2"}, "payment_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 3000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.68826+00	\N	0	\N
ef829043-dbab-434f-aab3-5c5fb1dd34b8	17	LEDGER_TRANSACTION	67ac4999-f450-4f9e-8490-04fc776960c9	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	67ac4999-f450-4f9e-8490-04fc776960c9	ledgerline.ledger.transactions	67ac4999-f450-4f9e-8490-04fc776960c9	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "cd450e60-bafb-41e0-adf4-2e8e2e58cbe4", "direction": "DEBIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 3000, "account_version": 2}, {"currency": "USD", "entry_id": "ca58e262-ef10-4edb-a6a8-6ccaefc8d76b", "direction": "CREDIT", "account_id": "4bb87285-f48d-4aaf-b744-aab388de9f3e", "amount_minor": 3000, "account_version": 2}], "envelope": {"event_id": "ef829043-dbab-434f-aab3-5c5fb1dd34b8", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146046758435, "recorded_at": 1798146046772899, "aggregate_id": "67ac4999-f450-4f9e-8490-04fc776960c9", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "d20b52bb-7995-4990-b82b-cabba7a78732", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 12, "description": {"string": "Refund d2520ad3-61ce-4929-abe7-12a7fd3137e7 of payment 7e629b50-c2e2-4a06-861a-ae34cb7db98a"}, "effective_at": 1798146046758435, "transaction_id": "67ac4999-f450-4f9e-8490-04fc776960c9", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:46.744292+00	\N	0	\N
1fc7f7c5-0151-4e2f-b265-062e9d591b83	18	PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	7	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	017e8dfb-0403-41c9-a92f-5fe17a61e2f0	ledgerline.payments	7e629b50-c2e2-4a06-861a-ae34cb7db98a	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 3000}, "currency": "USD", "envelope": {"event_id": "1fc7f7c5-0151-4e2f-b265-062e9d591b83", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "RefundStatusChanged", "occurred_at": 1798146046744292, "recorded_at": 1798146046788202, "aggregate_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "aggregate_type": "PAYMENT", "correlation_id": "d20b52bb-7995-4990-b82b-cabba7a78732", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 320}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "refund_id": "d2520ad3-61ce-4929-abe7-12a7fd3137e7", "attempt_id": {"string": "db3adb9e-0958-43bc-b8de-dacddae417c2"}, "payment_id": "7e629b50-c2e2-4a06-861a-ae34cb7db98a", "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 3000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": {"string": "67ac4999-f450-4f9e-8490-04fc776960c9"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.744292+00	\N	0	\N
4d29b8d2-6352-4329-a768-66041e20eb00	19	PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	d223b06e-8ebf-480f-b4d7-05515eb3e6ca	ledgerline.payments	1764d109-3bdf-4c3b-8582-418ad6addfaa	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4d29b8d2-6352-4329-a768-66041e20eb00", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046855259, "recorded_at": 1798146046866859, "aggregate_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "aggregate_type": "PAYMENT", "correlation_id": "85502b26-99bb-4a04-83f5-2c64c0dac004", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:46.855259+00	\N	0	\N
5f9c5211-8c13-4613-a6b6-1ad760685993	20	PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	e03e2a99-d573-4ea6-ad36-52b9e842110f	ledgerline.payments	1764d109-3bdf-4c3b-8582-418ad6addfaa	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5f9c5211-8c13-4613-a6b6-1ad760685993", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046855259, "recorded_at": 1798146046882310, "aggregate_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "aggregate_type": "PAYMENT", "correlation_id": "85502b26-99bb-4a04-83f5-2c64c0dac004", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZING", "attempt_id": {"string": "104da98a-50b3-4f2c-a5e6-80027a570974"}, "payment_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.855259+00	\N	0	\N
89e723a1-6a56-4430-8fbb-1a0ce460de89	21	PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	28be4e14-1946-4db6-b923-074c06c85f62	ledgerline.payments	1764d109-3bdf-4c3b-8582-418ad6addfaa	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "89e723a1-6a56-4430-8fbb-1a0ce460de89", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046896570, "recorded_at": 1798146046906987, "aggregate_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "aggregate_type": "PAYMENT", "correlation_id": "85502b26-99bb-4a04-83f5-2c64c0dac004", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZED", "attempt_id": {"string": "104da98a-50b3-4f2c-a5e6-80027a570974"}, "payment_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.89657+00	\N	0	\N
e84033eb-e0f4-4eaf-80b3-5847b5b48e63	22	PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	4	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	88d7e685-12b0-498c-94dc-d6c9dc864001	ledgerline.payments	1764d109-3bdf-4c3b-8582-418ad6addfaa	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e84033eb-e0f4-4eaf-80b3-5847b5b48e63", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046914007, "recorded_at": 1798146046927975, "aggregate_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "aggregate_type": "PAYMENT", "correlation_id": "85502b26-99bb-4a04-83f5-2c64c0dac004", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CAPTURING", "attempt_id": {"string": "85248b90-09aa-4454-be9b-704199b75dbf"}, "payment_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.914007+00	\N	0	\N
d86199b0-c674-4338-83df-e86bcf1f4117	23	LEDGER_TRANSACTION	1c84e910-9a3c-4a13-8229-5ec13ea4718e	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	1c84e910-9a3c-4a13-8229-5ec13ea4718e	ledgerline.ledger.transactions	1c84e910-9a3c-4a13-8229-5ec13ea4718e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "cabe639e-e678-42e2-acad-c332b3132154", "direction": "DEBIT", "account_id": "4bb87285-f48d-4aaf-b744-aab388de9f3e", "amount_minor": 2000, "account_version": 3}, {"currency": "USD", "entry_id": "61beaa57-1c20-48b3-9779-252aec38cd55", "direction": "CREDIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 1912, "account_version": 3}, {"currency": "USD", "entry_id": "0e1cd884-e0ff-4909-bebd-ae52e311ab16", "direction": "CREDIT", "account_id": "3a42da4e-5256-4c02-beb2-52d68d85739d", "amount_minor": 88, "account_version": 2}], "envelope": {"event_id": "d86199b0-c674-4338-83df-e86bcf1f4117", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146046948424, "recorded_at": 1798146046961121, "aggregate_id": "1c84e910-9a3c-4a13-8229-5ec13ea4718e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "85502b26-99bb-4a04-83f5-2c64c0dac004", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 13, "description": {"string": "Capture of payment 1764d109-3bdf-4c3b-8582-418ad6addfaa"}, "effective_at": 1798146046948424, "transaction_id": "1c84e910-9a3c-4a13-8229-5ec13ea4718e", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:46.940842+00	\N	0	\N
53eedf3f-00d8-458f-9e3d-10f598eeb822	24	PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	5	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	dd057061-cb30-46c4-9f0e-103e8703546d	ledgerline.payments	1764d109-3bdf-4c3b-8582-418ad6addfaa	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "53eedf3f-00d8-458f-9e3d-10f598eeb822", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146046940842, "recorded_at": 1798146046969996, "aggregate_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "aggregate_type": "PAYMENT", "correlation_id": "85502b26-99bb-4a04-83f5-2c64c0dac004", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 88}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CAPTURED", "attempt_id": {"string": "85248b90-09aa-4454-be9b-704199b75dbf"}, "payment_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "from_status": {"string": "CAPTURING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:46.940842+00	\N	0	\N
6106a920-fbd4-42a0-a9dc-58b5c558f3f4	25	PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	6	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	3ca22c01-0915-485b-922d-4d555f01e927	ledgerline.payments	1764d109-3bdf-4c3b-8582-418ad6addfaa	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 2000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "6106a920-fbd4-42a0-a9dc-58b5c558f3f4", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "RefundStatusChanged", "occurred_at": 1798146047051538, "recorded_at": 1798146047062640, "aggregate_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "aggregate_type": "PAYMENT", "correlation_id": "5849b988-ef86-4a65-9081-d1eb0fcc8d44", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 88}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "refund_id": "230b5f1d-5216-4d5d-929b-1e0be146a8ce", "attempt_id": {"string": "e24167d7-93e1-4c9d-b81e-95dc7386e16e"}, "payment_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.051538+00	\N	0	\N
0ee164c8-527b-486c-97d1-a100a116743e	26	LEDGER_TRANSACTION	7622a875-f682-4867-b4d1-c598447bf058	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	7622a875-f682-4867-b4d1-c598447bf058	ledgerline.ledger.transactions	7622a875-f682-4867-b4d1-c598447bf058	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "b1c1e02f-5283-4879-81eb-a034e5518837", "direction": "DEBIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 2000, "account_version": 4}, {"currency": "USD", "entry_id": "65040db3-7661-448f-8c1e-924a82178398", "direction": "CREDIT", "account_id": "4bb87285-f48d-4aaf-b744-aab388de9f3e", "amount_minor": 2000, "account_version": 4}], "envelope": {"event_id": "0ee164c8-527b-486c-97d1-a100a116743e", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146047081197, "recorded_at": 1798146047091287, "aggregate_id": "7622a875-f682-4867-b4d1-c598447bf058", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "5849b988-ef86-4a65-9081-d1eb0fcc8d44", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 14, "description": {"string": "Refund 230b5f1d-5216-4d5d-929b-1e0be146a8ce of payment 1764d109-3bdf-4c3b-8582-418ad6addfaa"}, "effective_at": 1798146047081197, "transaction_id": "7622a875-f682-4867-b4d1-c598447bf058", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:47.074376+00	\N	0	\N
285ef3b3-8b31-4316-9409-a24d1725dac5	27	PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	7	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	d202a25e-20ca-424d-8578-220b53e4560e	ledgerline.payments	1764d109-3bdf-4c3b-8582-418ad6addfaa	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 2000}, "currency": "USD", "envelope": {"event_id": "285ef3b3-8b31-4316-9409-a24d1725dac5", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "RefundStatusChanged", "occurred_at": 1798146047074376, "recorded_at": 1798146047100895, "aggregate_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "aggregate_type": "PAYMENT", "correlation_id": "5849b988-ef86-4a65-9081-d1eb0fcc8d44", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 88}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "refund_id": "230b5f1d-5216-4d5d-929b-1e0be146a8ce", "attempt_id": {"string": "e24167d7-93e1-4c9d-b81e-95dc7386e16e"}, "payment_id": "1764d109-3bdf-4c3b-8582-418ad6addfaa", "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "refund_status": "SUCCEEDED", "payment_status": "REFUNDED", "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": {"string": "7622a875-f682-4867-b4d1-c598447bf058"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.074376+00	\N	0	\N
2dc082a2-f494-4f34-9967-5cfa2408acae	28	PAYMENT	16a52196-f4ad-48fe-b4a5-b674db1c996b	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	1d386945-6e7e-43a8-9bfe-07aa822a0d98	ledgerline.payments	16a52196-f4ad-48fe-b4a5-b674db1c996b	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "2dc082a2-f494-4f34-9967-5cfa2408acae", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047154673, "recorded_at": 1798146047163397, "aggregate_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "aggregate_type": "PAYMENT", "correlation_id": "895f0be6-deac-4248-8a2e-7d74ac7d06da", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 5000, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:47.154673+00	\N	0	\N
4dd21e1e-eaa5-4bc1-884e-89e8015eac43	29	PAYMENT	16a52196-f4ad-48fe-b4a5-b674db1c996b	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	65ce9cea-8324-4e78-9501-b304de0be8d1	ledgerline.payments	16a52196-f4ad-48fe-b4a5-b674db1c996b	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4dd21e1e-eaa5-4bc1-884e-89e8015eac43", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047154673, "recorded_at": 1798146047174714, "aggregate_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "aggregate_type": "PAYMENT", "correlation_id": "895f0be6-deac-4248-8a2e-7d74ac7d06da", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZING", "attempt_id": {"string": "1ad9055d-8f61-44cd-9f77-b543ea620aa5"}, "payment_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 5000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.154673+00	\N	0	\N
f597bc70-4a8f-44f5-b9e0-e95eb1ac4ec2	30	PAYMENT	16a52196-f4ad-48fe-b4a5-b674db1c996b	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	824d7a91-b4d8-41c1-a187-ae71843cf3f6	ledgerline.payments	16a52196-f4ad-48fe-b4a5-b674db1c996b	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f597bc70-4a8f-44f5-b9e0-e95eb1ac4ec2", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047187665, "recorded_at": 1798146047196427, "aggregate_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "aggregate_type": "PAYMENT", "correlation_id": "895f0be6-deac-4248-8a2e-7d74ac7d06da", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZED", "attempt_id": {"string": "1ad9055d-8f61-44cd-9f77-b543ea620aa5"}, "payment_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 5000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.187665+00	\N	0	\N
aba4a77f-25a1-4588-a309-ca917927c918	31	PAYMENT	16a52196-f4ad-48fe-b4a5-b674db1c996b	4	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	6d87ec84-d569-44b1-8560-a48d9d57fb06	ledgerline.payments	16a52196-f4ad-48fe-b4a5-b674db1c996b	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "aba4a77f-25a1-4588-a309-ca917927c918", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047263201, "recorded_at": 1798146047279340, "aggregate_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "aggregate_type": "PAYMENT", "correlation_id": "51c869b6-6efb-41d1-aeba-4b7a41d3a658", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CAPTURING", "attempt_id": {"string": "27144dd4-73a2-4ec5-854e-80a77d73fa6a"}, "payment_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 5000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.263201+00	\N	0	\N
8130cda3-0605-4ec2-9ae9-2f4d4123c60f	32	LEDGER_TRANSACTION	1858981d-43b6-4607-9de6-a661773ffe9e	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	1858981d-43b6-4607-9de6-a661773ffe9e	ledgerline.ledger.transactions	1858981d-43b6-4607-9de6-a661773ffe9e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "dd07402e-46f3-4ffb-be89-30ab8c63ff29", "direction": "DEBIT", "account_id": "4bb87285-f48d-4aaf-b744-aab388de9f3e", "amount_minor": 3500, "account_version": 5}, {"currency": "USD", "entry_id": "83810b8a-1f03-4fc4-9516-55a73c45d959", "direction": "CREDIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 3368, "account_version": 5}, {"currency": "USD", "entry_id": "87463e96-ba54-4fdc-98ff-be031665f0cf", "direction": "CREDIT", "account_id": "3a42da4e-5256-4c02-beb2-52d68d85739d", "amount_minor": 132, "account_version": 3}], "envelope": {"event_id": "8130cda3-0605-4ec2-9ae9-2f4d4123c60f", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146047302803, "recorded_at": 1798146047319742, "aggregate_id": "1858981d-43b6-4607-9de6-a661773ffe9e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "51c869b6-6efb-41d1-aeba-4b7a41d3a658", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 15, "description": {"string": "Capture of payment 16a52196-f4ad-48fe-b4a5-b674db1c996b"}, "effective_at": 1798146047302803, "transaction_id": "1858981d-43b6-4607-9de6-a661773ffe9e", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:47.294484+00	\N	0	\N
71351e77-5442-464a-ae04-3501223ecdc7	33	PAYMENT	16a52196-f4ad-48fe-b4a5-b674db1c996b	5	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	3f3b3d96-f7f3-4677-891f-15dd754c5a33	ledgerline.payments	16a52196-f4ad-48fe-b4a5-b674db1c996b	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "71351e77-5442-464a-ae04-3501223ecdc7", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047294484, "recorded_at": 1798146047330596, "aggregate_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "aggregate_type": "PAYMENT", "correlation_id": "51c869b6-6efb-41d1-aeba-4b7a41d3a658", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 132}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CAPTURED", "attempt_id": {"string": "27144dd4-73a2-4ec5-854e-80a77d73fa6a"}, "payment_id": "16a52196-f4ad-48fe-b4a5-b674db1c996b", "from_status": {"string": "CAPTURING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 5000, "captured_amount_minor": {"long": 3500}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.294484+00	\N	0	\N
f649d54f-c20b-4c11-9575-92a1f6d08373	34	PAYMENT	97a80487-b32c-4637-a953-9ded404c1198	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	52d3335e-de76-476b-a46c-53071c3600f3	ledgerline.payments	97a80487-b32c-4637-a953-9ded404c1198	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f649d54f-c20b-4c11-9575-92a1f6d08373", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047398309, "recorded_at": 1798146047413053, "aggregate_id": "97a80487-b32c-4637-a953-9ded404c1198", "aggregate_type": "PAYMENT", "correlation_id": "6a52c116-195d-4cee-86bf-ce112fbb4915", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "97a80487-b32c-4637-a953-9ded404c1198", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 1500, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:47.398309+00	\N	0	\N
16657105-938f-410d-898b-e0538665a2fc	35	PAYMENT	97a80487-b32c-4637-a953-9ded404c1198	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	f649f438-cbb0-43c7-a83f-461657d3c9f4	ledgerline.payments	97a80487-b32c-4637-a953-9ded404c1198	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "16657105-938f-410d-898b-e0538665a2fc", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047398309, "recorded_at": 1798146047426992, "aggregate_id": "97a80487-b32c-4637-a953-9ded404c1198", "aggregate_type": "PAYMENT", "correlation_id": "6a52c116-195d-4cee-86bf-ce112fbb4915", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZING", "attempt_id": {"string": "1adffffa-4fa7-47a1-8894-ad69b14af402"}, "payment_id": "97a80487-b32c-4637-a953-9ded404c1198", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 1500, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.398309+00	\N	0	\N
f157da51-c9f6-4003-bebb-1e060de67c02	36	PAYMENT	97a80487-b32c-4637-a953-9ded404c1198	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	dec813da-5469-4c17-bf61-a609c9d1cd87	ledgerline.payments	97a80487-b32c-4637-a953-9ded404c1198	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f157da51-c9f6-4003-bebb-1e060de67c02", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047443138, "recorded_at": 1798146047455743, "aggregate_id": "97a80487-b32c-4637-a953-9ded404c1198", "aggregate_type": "PAYMENT", "correlation_id": "6a52c116-195d-4cee-86bf-ce112fbb4915", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZED", "attempt_id": {"string": "1adffffa-4fa7-47a1-8894-ad69b14af402"}, "payment_id": "97a80487-b32c-4637-a953-9ded404c1198", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 1500, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.443138+00	\N	0	\N
1864cc03-d65c-4f23-a8e1-986839b750f7	37	PAYMENT	97a80487-b32c-4637-a953-9ded404c1198	4	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	fb930721-8482-4994-8d28-16fc4f3fcec8	ledgerline.payments	97a80487-b32c-4637-a953-9ded404c1198	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "1864cc03-d65c-4f23-a8e1-986839b750f7", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047524340, "recorded_at": 1798146047536368, "aggregate_id": "97a80487-b32c-4637-a953-9ded404c1198", "aggregate_type": "PAYMENT", "correlation_id": "30325ec0-6263-40c4-a024-b16da07fe65c", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CANCELING", "attempt_id": {"string": "7ce55b32-e66d-41ff-a066-71baa0489a8f"}, "payment_id": "97a80487-b32c-4637-a953-9ded404c1198", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 1500, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.52434+00	\N	0	\N
2b9ded94-e0d1-4f6a-8064-8da42ef5e2dd	38	PAYMENT	97a80487-b32c-4637-a953-9ded404c1198	5	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	f08cf966-aa3f-490c-b03b-ba64799ef50c	ledgerline.payments	97a80487-b32c-4637-a953-9ded404c1198	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "2b9ded94-e0d1-4f6a-8064-8da42ef5e2dd", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047548532, "recorded_at": 1798146047555889, "aggregate_id": "97a80487-b32c-4637-a953-9ded404c1198", "aggregate_type": "PAYMENT", "correlation_id": "30325ec0-6263-40c4-a024-b16da07fe65c", "schema_version": 1, "aggregate_version": 5}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CANCELED", "attempt_id": {"string": "7ce55b32-e66d-41ff-a066-71baa0489a8f"}, "payment_id": "97a80487-b32c-4637-a953-9ded404c1198", "from_status": {"string": "CANCELING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 1500, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.548532+00	\N	0	\N
270e6705-db28-48dd-89c3-ae2cc0ead410	39	PAYMENT	d619ecea-b580-4869-8827-6f604f680165	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	3e38907f-b083-4522-b18a-7323d0beb694	ledgerline.payments	d619ecea-b580-4869-8827-6f604f680165	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "270e6705-db28-48dd-89c3-ae2cc0ead410", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047610699, "recorded_at": 1798146047618304, "aggregate_id": "d619ecea-b580-4869-8827-6f604f680165", "aggregate_type": "PAYMENT", "correlation_id": "e1e3a96b-b5bb-4bc0-ab59-8ff8789046b2", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "d619ecea-b580-4869-8827-6f604f680165", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 6000, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:47.610699+00	\N	0	\N
abd7f857-e63e-4f49-97d8-22b1ba02e0f9	40	PAYMENT	d619ecea-b580-4869-8827-6f604f680165	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	fce1deb6-2a12-4afa-b42e-b19d5194ff14	ledgerline.payments	d619ecea-b580-4869-8827-6f604f680165	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "abd7f857-e63e-4f49-97d8-22b1ba02e0f9", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047610699, "recorded_at": 1798146047628734, "aggregate_id": "d619ecea-b580-4869-8827-6f604f680165", "aggregate_type": "PAYMENT", "correlation_id": "e1e3a96b-b5bb-4bc0-ab59-8ff8789046b2", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZING", "attempt_id": {"string": "e7669dc3-d8f0-4dc7-91ae-6ae30409cd3e"}, "payment_id": "d619ecea-b580-4869-8827-6f604f680165", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 6000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.610699+00	\N	0	\N
aba15f34-4fbe-434a-8c6f-65bc5f1e1b2c	41	PAYMENT	d619ecea-b580-4869-8827-6f604f680165	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	0e29b679-93c5-4261-832c-77d680bd7c43	ledgerline.payments	d619ecea-b580-4869-8827-6f604f680165	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "aba15f34-4fbe-434a-8c6f-65bc5f1e1b2c", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047639585, "recorded_at": 1798146047647668, "aggregate_id": "d619ecea-b580-4869-8827-6f604f680165", "aggregate_type": "PAYMENT", "correlation_id": "e1e3a96b-b5bb-4bc0-ab59-8ff8789046b2", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZED", "attempt_id": {"string": "e7669dc3-d8f0-4dc7-91ae-6ae30409cd3e"}, "payment_id": "d619ecea-b580-4869-8827-6f604f680165", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 6000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.639585+00	\N	0	\N
32535b8b-89ef-4058-b9d7-2c1874a186bb	42	PAYMENT	63ef2a53-7598-43e2-81c7-9041f98579b7	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	0dce3915-b2bc-4d6b-bb76-82e6248490fe	ledgerline.payments	63ef2a53-7598-43e2-81c7-9041f98579b7	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "32535b8b-89ef-4058-b9d7-2c1874a186bb", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047698857, "recorded_at": 1798146047707492, "aggregate_id": "63ef2a53-7598-43e2-81c7-9041f98579b7", "aggregate_type": "PAYMENT", "correlation_id": "c1cd68b0-911a-4e94-808d-89beada0943f", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "63ef2a53-7598-43e2-81c7-9041f98579b7", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:47.698857+00	\N	0	\N
c756b6c7-2754-4dec-ab2c-389306f19d09	43	PAYMENT	63ef2a53-7598-43e2-81c7-9041f98579b7	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	1b5271cd-282b-4b76-bad4-175d1f7cca89	ledgerline.payments	63ef2a53-7598-43e2-81c7-9041f98579b7	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c756b6c7-2754-4dec-ab2c-389306f19d09", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047698857, "recorded_at": 1798146047722559, "aggregate_id": "63ef2a53-7598-43e2-81c7-9041f98579b7", "aggregate_type": "PAYMENT", "correlation_id": "c1cd68b0-911a-4e94-808d-89beada0943f", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZING", "attempt_id": {"string": "29f3e9a8-2615-4c07-a384-cad943c3f034"}, "payment_id": "63ef2a53-7598-43e2-81c7-9041f98579b7", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.698857+00	\N	0	\N
e4829194-1919-463f-9bff-0a3b6c9f15c1	44	PAYMENT	63ef2a53-7598-43e2-81c7-9041f98579b7	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	e5864c04-c00f-4e6e-aa3a-42ec83288583	ledgerline.payments	63ef2a53-7598-43e2-81c7-9041f98579b7	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_DECLINED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e4829194-1919-463f-9bff-0a3b6c9f15c1", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047735191, "recorded_at": 1798146047745952, "aggregate_id": "63ef2a53-7598-43e2-81c7-9041f98579b7", "aggregate_type": "PAYMENT", "correlation_id": "c1cd68b0-911a-4e94-808d-89beada0943f", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "DECLINED", "attempt_id": {"string": "29f3e9a8-2615-4c07-a384-cad943c3f034"}, "payment_id": "63ef2a53-7598-43e2-81c7-9041f98579b7", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 2000, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-24 21:00:47.735191+00	\N	0	\N
56b15516-af8f-4da4-86d3-93cb141ec67a	50	LEDGER_TRANSACTION	64ef6d73-fae3-41ea-870d-52ec52192e0b	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	64ef6d73-fae3-41ea-870d-52ec52192e0b	ledgerline.ledger.transactions	64ef6d73-fae3-41ea-870d-52ec52192e0b	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "efff6879-9e7a-4908-8077-7da0a4fc4ff1", "direction": "DEBIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 1000, "account_version": 10}, {"currency": "USD", "entry_id": "bae5d44d-c733-447c-afac-75e591bf65e8", "direction": "CREDIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 1000, "account_version": 15}], "envelope": {"event_id": "56b15516-af8f-4da4-86d3-93cb141ec67a", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146048020820, "recorded_at": 1798146048035310, "aggregate_id": "64ef6d73-fae3-41ea-870d-52ec52192e0b", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "e885a7af-7293-4f00-b281-b727b1898da3", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 19, "description": {"string": "Refund 7a797b01-0b4c-448f-84e2-00c59702363c of payment 5f748a5b-3c40-4d5b-b883-34af69b08da4"}, "effective_at": 1798146048020820, "transaction_id": "64ef6d73-fae3-41ea-870d-52ec52192e0b", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:48.011027+00	\N	0	\N
7fd55007-2f91-45cc-847a-d340e498e5dd	51	PAYMENT	5f748a5b-3c40-4d5b-b883-34af69b08da4	4	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	6f016cb5-8ea2-40a2-959e-f23467828433	ledgerline.payments	5f748a5b-3c40-4d5b-b883-34af69b08da4	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "WALLET_REFUND_SUCCEEDED", "method": "WALLET", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 1000}, "currency": "USD", "envelope": {"event_id": "7fd55007-2f91-45cc-847a-d340e498e5dd", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "RefundStatusChanged", "occurred_at": 1798146048011027, "recorded_at": 1798146048053357, "aggregate_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "aggregate_type": "PAYMENT", "correlation_id": "e885a7af-7293-4f00-b281-b727b1898da3", "schema_version": 1, "aggregate_version": 4}, "fee_minor": {"long": 146}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "refund_id": "7a797b01-0b4c-448f-84e2-00c59702363c", "attempt_id": null, "payment_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 1000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "from_payment_status": "CAPTURED", "payment_amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "refund_transaction_id": {"string": "64ef6d73-fae3-41ea-870d-52ec52192e0b"}, "processor_integration_code": null}	2026-12-24 21:00:48.011027+00	\N	0	\N
de480ee6-b02d-4056-8979-08d696bfccb3	45	PAYMENT	5f748a5b-3c40-4d5b-b883-34af69b08da4	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	07f9809b-9b9e-4496-8ffe-54763f2f0eef	ledgerline.payments	5f748a5b-3c40-4d5b-b883-34af69b08da4	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "de480ee6-b02d-4056-8979-08d696bfccb3", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047805461, "recorded_at": 1798146047818915, "aggregate_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "aggregate_type": "PAYMENT", "correlation_id": "dd0348f3-5732-413e-b04a-804e6ef8fd59", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 4000, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:47.805461+00	\N	0	\N
5f8ebfb6-da79-4612-822c-309ad4db9d03	46	PAYMENT	5f748a5b-3c40-4d5b-b883-34af69b08da4	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	e66f0cb1-f0c5-4179-aa7b-d12314454fe0	ledgerline.payments	5f748a5b-3c40-4d5b-b883-34af69b08da4	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5f8ebfb6-da79-4612-822c-309ad4db9d03", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047805461, "recorded_at": 1798146047851382, "aggregate_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "aggregate_type": "PAYMENT", "correlation_id": "dd0348f3-5732-413e-b04a-804e6ef8fd59", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 4000, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:47.805461+00	\N	0	\N
08d71a04-0e72-46c2-85b5-c55b924c85d3	47	LEDGER_TRANSACTION	aea84cce-b31f-4be6-920a-39d138baf690	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	aea84cce-b31f-4be6-920a-39d138baf690	ledgerline.ledger.transactions	aea84cce-b31f-4be6-920a-39d138baf690	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "c6b526b3-dc76-4b4e-aeec-a10ca054bd6d", "direction": "DEBIT", "account_id": "0f1b3a78-ce8a-4482-8b2a-bd3326cb267c", "amount_minor": 4000, "account_version": 14}, {"currency": "USD", "entry_id": "39501a6f-e5d5-4cd4-9ca1-cad905b55047", "direction": "CREDIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 4000, "account_version": 8}], "envelope": {"event_id": "08d71a04-0e72-46c2-85b5-c55b924c85d3", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146047873701, "recorded_at": 1798146047899247, "aggregate_id": "aea84cce-b31f-4be6-920a-39d138baf690", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "dd0348f3-5732-413e-b04a-804e6ef8fd59", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 17, "description": {"string": "Capture of hold ec3c9fee-0195-4eec-990a-d2f56cad6262"}, "effective_at": 1798146047873701, "transaction_id": "aea84cce-b31f-4be6-920a-39d138baf690", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:47.859983+00	\N	0	\N
54f9469c-ecd3-4a41-9864-9c109580bdfa	48	LEDGER_TRANSACTION	54743732-f203-428d-80f6-6dfe74a50b5e	1	95f4935e-5854-4283-b02c-59591b7fa7c5	ledger_transactions	54743732-f203-428d-80f6-6dfe74a50b5e	ledgerline.ledger.transactions	54743732-f203-428d-80f6-6dfe74a50b5e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "b92eec5b-47c8-4d09-b905-01970b87443a", "direction": "DEBIT", "account_id": "5985758f-6b38-4e58-9500-7f169af0dcc3", "amount_minor": 146, "account_version": 9}, {"currency": "USD", "entry_id": "c0122a9c-8dd7-416f-b4b7-ffd8f91c383d", "direction": "CREDIT", "account_id": "3a42da4e-5256-4c02-beb2-52d68d85739d", "amount_minor": 146, "account_version": 4}], "envelope": {"event_id": "54f9469c-ecd3-4a41-9864-9c109580bdfa", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "LedgerTransactionPosted", "occurred_at": 1798146047865803, "recorded_at": 1798146047925040, "aggregate_id": "54743732-f203-428d-80f6-6dfe74a50b5e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "dd0348f3-5732-413e-b04a-804e6ef8fd59", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "created_by": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "booking_seq": 18, "description": {"string": "Fee of hold capture ec3c9fee-0195-4eec-990a-d2f56cad6262"}, "effective_at": 1798146047865803, "transaction_id": "54743732-f203-428d-80f6-6dfe74a50b5e", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-24 21:00:47.859983+00	\N	0	\N
a1909e5b-5100-48a7-88a2-70d6313bb537	49	PAYMENT	5f748a5b-3c40-4d5b-b883-34af69b08da4	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	db92e722-208f-4203-8924-561d9a7bcc11	ledgerline.payments	5f748a5b-3c40-4d5b-b883-34af69b08da4	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_CAPTURED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a1909e5b-5100-48a7-88a2-70d6313bb537", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146047859983, "recorded_at": 1798146047936267, "aggregate_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "aggregate_type": "PAYMENT", "correlation_id": "dd0348f3-5732-413e-b04a-804e6ef8fd59", "schema_version": 1, "aggregate_version": 3}, "fee_minor": {"long": 146}, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CAPTURED", "attempt_id": null, "payment_id": "5f748a5b-3c40-4d5b-b883-34af69b08da4", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "processor_integration_code": null}	2026-12-24 21:00:47.859983+00	\N	0	\N
b03c5952-0d81-4cfa-8d78-742cf937748a	52	PAYMENT	9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	dfc45442-9325-49cb-b2a6-5754396b2690	ledgerline.payments	9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b03c5952-0d81-4cfa-8d78-742cf937748a", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146048108804, "recorded_at": 1798146048120425, "aggregate_id": "9a26368c-a1aa-4344-9c0a-4b272ddb2b3e", "aggregate_type": "PAYMENT", "correlation_id": "22f5a735-bba4-4db6-af63-4ab003fd10d5", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "9a26368c-a1aa-4344-9c0a-4b272ddb2b3e", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 800, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:48.108804+00	\N	0	\N
15f4cf70-da39-4dde-8e61-6819b587531e	53	PAYMENT	9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	fbc5c696-7e1e-4903-9a6f-b6068bfd850c	ledgerline.payments	9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "15f4cf70-da39-4dde-8e61-6819b587531e", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146048108804, "recorded_at": 1798146048148049, "aggregate_id": "9a26368c-a1aa-4344-9c0a-4b272ddb2b3e", "aggregate_type": "PAYMENT", "correlation_id": "22f5a735-bba4-4db6-af63-4ab003fd10d5", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "9a26368c-a1aa-4344-9c0a-4b272ddb2b3e", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 800, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:48.108804+00	\N	0	\N
df10721e-c413-4df4-b4cb-8b50c6f89d40	54	PAYMENT	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	1	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	91d5a3b7-bfbc-4e1f-84eb-e922f262f499	ledgerline.payments	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "df10721e-c413-4df4-b4cb-8b50c6f89d40", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146048200275, "recorded_at": 1798146048213411, "aggregate_id": "4c9d818d-adb0-4aca-ae90-63429dbfb2eb", "aggregate_type": "PAYMENT", "correlation_id": "bbc65b5b-9e59-4c40-8bfc-f4c93aa51604", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CREATED", "attempt_id": null, "payment_id": "4c9d818d-adb0-4aca-ae90-63429dbfb2eb", "from_status": null, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 600, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:48.200275+00	\N	0	\N
807ca1eb-044e-4b96-bd9b-41ac13c042fc	55	PAYMENT	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	2	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	72482b06-c5f2-41c8-8407-a29194de4ca9	ledgerline.payments	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "807ca1eb-044e-4b96-bd9b-41ac13c042fc", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146048200275, "recorded_at": 1798146048242427, "aggregate_id": "4c9d818d-adb0-4aca-ae90-63429dbfb2eb", "aggregate_type": "PAYMENT", "correlation_id": "bbc65b5b-9e59-4c40-8bfc-f4c93aa51604", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "4c9d818d-adb0-4aca-ae90-63429dbfb2eb", "from_status": {"string": "CREATED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 600, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:48.200275+00	\N	0	\N
7f5833c4-0880-4ebc-b20b-2da94107a9c4	56	PAYMENT	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	3	95f4935e-5854-4283-b02c-59591b7fa7c5	payment_events	ac9853c3-73ba-4ad4-82f3-0a83b8f25ec2	ledgerline.payments	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_RELEASED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7f5833c4-0880-4ebc-b20b-2da94107a9c4", "producer": "ledger-service", "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "event_type": "PaymentStatusChanged", "occurred_at": 1798146048300558, "recorded_at": 1798146048317418, "aggregate_id": "4c9d818d-adb0-4aca-ae90-63429dbfb2eb", "aggregate_type": "PAYMENT", "correlation_id": "daa659b3-f07e-4e3a-a1e8-9f7fa9eb3b07", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "95f4935e-5854-4283-b02c-59591b7fa7c5", "principal": "f5f7968b-9ff3-491c-b4cc-59f920027f9d", "to_status": "CANCELED", "attempt_id": null, "payment_id": "4c9d818d-adb0-4aca-ae90-63429dbfb2eb", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "608b1335-08fc-4514-acde-b86d2e62786a", "amount_minor": 600, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-24 21:00:48.300558+00	\N	0	\N
\.


--
-- Data for Name: parked_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.parked_events (consumer_name, event_id, aggregate_type, aggregate_id, aggregate_version, topic, kafka_partition, kafka_offset, payload, parked_at) FROM stdin;
\.


--
-- Data for Name: payment_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_attempts (id, payment_id, processor_id, operation, request_kind, processor_idempotency_key, attempt_no, amount_minor, sent_at, completed_at, outcome, http_status, error_class, latency_ms, created_at, refund_id) FROM stdin;
bfcbf024-f347-474b-877f-a69cc2bb834e	7e629b50-c2e2-4a06-861a-ae34cb7db98a	a681d51c-6279-4d1a-b7d8-3d4614ca373d	AUTHORIZE	SEND	pay_7e629b50-c2e2-4a06-861a-ae34cb7db98a_authorize_1	1	10000	2026-12-24 21:00:46.375368+00	2026-12-24 21:00:46.491696+00	SUCCEEDED	\N	CALLBACK	0	2026-12-24 21:00:46.285709+00	\N
249a03a6-0d4e-4974-8867-f83eb3e4c516	7e629b50-c2e2-4a06-861a-ae34cb7db98a	a681d51c-6279-4d1a-b7d8-3d4614ca373d	CAPTURE	SEND	pay_7e629b50-c2e2-4a06-861a-ae34cb7db98a_capture_1	2	10000	2026-12-24 21:00:46.532895+00	2026-12-24 21:00:46.552482+00	SUCCEEDED	200	\N	3	2026-12-24 21:00:46.525524+00	\N
db3adb9e-0958-43bc-b8de-dacddae417c2	7e629b50-c2e2-4a06-861a-ae34cb7db98a	a681d51c-6279-4d1a-b7d8-3d4614ca373d	REFUND	SEND	pay_7e629b50-c2e2-4a06-861a-ae34cb7db98a_refund_d2520ad3-61ce-4929-abe7-12a7fd3137e7_1	3	3000	2026-12-24 21:00:46.695959+00	2026-12-24 21:00:46.750955+00	SUCCEEDED	200	\N	4	2026-12-24 21:00:46.68826+00	d2520ad3-61ce-4929-abe7-12a7fd3137e7
104da98a-50b3-4f2c-a5e6-80027a570974	1764d109-3bdf-4c3b-8582-418ad6addfaa	a681d51c-6279-4d1a-b7d8-3d4614ca373d	AUTHORIZE	SEND	pay_1764d109-3bdf-4c3b-8582-418ad6addfaa_authorize_1	1	2000	2026-12-24 21:00:46.876796+00	2026-12-24 21:00:46.899743+00	SUCCEEDED	200	\N	5	2026-12-24 21:00:46.855259+00	\N
85248b90-09aa-4454-be9b-704199b75dbf	1764d109-3bdf-4c3b-8582-418ad6addfaa	a681d51c-6279-4d1a-b7d8-3d4614ca373d	CAPTURE	SEND	pay_1764d109-3bdf-4c3b-8582-418ad6addfaa_capture_1	2	2000	2026-12-24 21:00:46.924066+00	2026-12-24 21:00:46.943352+00	SUCCEEDED	200	\N	4	2026-12-24 21:00:46.914007+00	\N
e24167d7-93e1-4c9d-b81e-95dc7386e16e	1764d109-3bdf-4c3b-8582-418ad6addfaa	a681d51c-6279-4d1a-b7d8-3d4614ca373d	REFUND	SEND	pay_1764d109-3bdf-4c3b-8582-418ad6addfaa_refund_230b5f1d-5216-4d5d-929b-1e0be146a8ce_1	3	2000	2026-12-24 21:00:47.05451+00	2026-12-24 21:00:47.078033+00	SUCCEEDED	200	\N	3	2026-12-24 21:00:47.051538+00	230b5f1d-5216-4d5d-929b-1e0be146a8ce
1ad9055d-8f61-44cd-9f77-b543ea620aa5	16a52196-f4ad-48fe-b4a5-b674db1c996b	a681d51c-6279-4d1a-b7d8-3d4614ca373d	AUTHORIZE	SEND	pay_16a52196-f4ad-48fe-b4a5-b674db1c996b_authorize_1	1	5000	2026-12-24 21:00:47.171502+00	2026-12-24 21:00:47.18993+00	SUCCEEDED	200	\N	4	2026-12-24 21:00:47.154673+00	\N
27144dd4-73a2-4ec5-854e-80a77d73fa6a	16a52196-f4ad-48fe-b4a5-b674db1c996b	a681d51c-6279-4d1a-b7d8-3d4614ca373d	CAPTURE	SEND	pay_16a52196-f4ad-48fe-b4a5-b674db1c996b_capture_1	2	3500	2026-12-24 21:00:47.273878+00	2026-12-24 21:00:47.297471+00	SUCCEEDED	200	\N	4	2026-12-24 21:00:47.263201+00	\N
1adffffa-4fa7-47a1-8894-ad69b14af402	97a80487-b32c-4637-a953-9ded404c1198	a681d51c-6279-4d1a-b7d8-3d4614ca373d	AUTHORIZE	SEND	pay_97a80487-b32c-4637-a953-9ded404c1198_authorize_1	1	1500	2026-12-24 21:00:47.422652+00	2026-12-24 21:00:47.44606+00	SUCCEEDED	200	\N	5	2026-12-24 21:00:47.398309+00	\N
7ce55b32-e66d-41ff-a066-71baa0489a8f	97a80487-b32c-4637-a953-9ded404c1198	a681d51c-6279-4d1a-b7d8-3d4614ca373d	CANCEL	SEND	pay_97a80487-b32c-4637-a953-9ded404c1198_cancel_1	2	\N	2026-12-24 21:00:47.532405+00	2026-12-24 21:00:47.550973+00	SUCCEEDED	200	\N	3	2026-12-24 21:00:47.52434+00	\N
e7669dc3-d8f0-4dc7-91ae-6ae30409cd3e	d619ecea-b580-4869-8827-6f604f680165	a681d51c-6279-4d1a-b7d8-3d4614ca373d	AUTHORIZE	SEND	pay_d619ecea-b580-4869-8827-6f604f680165_authorize_1	1	6000	2026-12-24 21:00:47.625432+00	2026-12-24 21:00:47.64205+00	SUCCEEDED	200	\N	4	2026-12-24 21:00:47.610699+00	\N
29f3e9a8-2615-4c07-a384-cad943c3f034	63ef2a53-7598-43e2-81c7-9041f98579b7	a681d51c-6279-4d1a-b7d8-3d4614ca373d	AUTHORIZE	SEND	pay_63ef2a53-7598-43e2-81c7-9041f98579b7_authorize_1	1	2000	2026-12-24 21:00:47.71746+00	2026-12-24 21:00:47.73811+00	DECLINED	200	\N	4	2026-12-24 21:00:47.698857+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
45c01f43-c919-45b9-9a86-adc7e56f3871	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.285709+00
c248afca-ee91-4288-9d48-bd9b72fa8db8	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	bfcbf024-f347-474b-877f-a69cc2bb834e	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.285709+00
fff5574a-0390-44df-9d68-fe446179dd0c	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	bfcbf024-f347-474b-877f-a69cc2bb834e	00000000-0000-0000-0000-000000000000	2026-12-24 21:00:46.471924+00
093818dd-fa40-4cb4-8686-f3d106b48746	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	249a03a6-0d4e-4974-8867-f83eb3e4c516	00000000-0000-0000-0000-000000000000	2026-12-24 21:00:46.525524+00
78096c38-fcfe-4477-bec8-293bc6a0ddc8	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	249a03a6-0d4e-4974-8867-f83eb3e4c516	00000000-0000-0000-0000-000000000000	2026-12-24 21:00:46.549729+00
774cfa67-1ce7-4299-930e-a25d9c1316f4	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	6	CAPTURED	CAPTURED	REFUND_SENT	db3adb9e-0958-43bc-b8de-dacddae417c2	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.68826+00
017e8dfb-0403-41c9-a92f-5fe17a61e2f0	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	db3adb9e-0958-43bc-b8de-dacddae417c2	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.744292+00
d223b06e-8ebf-480f-b4d7-05515eb3e6ca	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.855259+00
e03e2a99-d573-4ea6-ad36-52b9e842110f	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	104da98a-50b3-4f2c-a5e6-80027a570974	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.855259+00
28be4e14-1946-4db6-b923-074c06c85f62	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	104da98a-50b3-4f2c-a5e6-80027a570974	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.89657+00
88d7e685-12b0-498c-94dc-d6c9dc864001	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	85248b90-09aa-4454-be9b-704199b75dbf	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.914007+00
dd057061-cb30-46c4-9f0e-103e8703546d	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	85248b90-09aa-4454-be9b-704199b75dbf	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.940842+00
3ca22c01-0915-485b-922d-4d555f01e927	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	6	CAPTURED	CAPTURED	REFUND_SENT	e24167d7-93e1-4c9d-b81e-95dc7386e16e	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.051538+00
d202a25e-20ca-424d-8578-220b53e4560e	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	e24167d7-93e1-4c9d-b81e-95dc7386e16e	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.074376+00
1d386945-6e7e-43a8-9bfe-07aa822a0d98	16a52196-f4ad-48fe-b4a5-b674db1c996b	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.154673+00
65ce9cea-8324-4e78-9501-b304de0be8d1	16a52196-f4ad-48fe-b4a5-b674db1c996b	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	1ad9055d-8f61-44cd-9f77-b543ea620aa5	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.154673+00
824d7a91-b4d8-41c1-a187-ae71843cf3f6	16a52196-f4ad-48fe-b4a5-b674db1c996b	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	1ad9055d-8f61-44cd-9f77-b543ea620aa5	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.187665+00
6d87ec84-d569-44b1-8560-a48d9d57fb06	16a52196-f4ad-48fe-b4a5-b674db1c996b	95f4935e-5854-4283-b02c-59591b7fa7c5	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	27144dd4-73a2-4ec5-854e-80a77d73fa6a	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.263201+00
3f3b3d96-f7f3-4677-891f-15dd754c5a33	16a52196-f4ad-48fe-b4a5-b674db1c996b	95f4935e-5854-4283-b02c-59591b7fa7c5	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	27144dd4-73a2-4ec5-854e-80a77d73fa6a	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.294484+00
52d3335e-de76-476b-a46c-53071c3600f3	97a80487-b32c-4637-a953-9ded404c1198	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.398309+00
f649f438-cbb0-43c7-a83f-461657d3c9f4	97a80487-b32c-4637-a953-9ded404c1198	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	1adffffa-4fa7-47a1-8894-ad69b14af402	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.398309+00
dec813da-5469-4c17-bf61-a609c9d1cd87	97a80487-b32c-4637-a953-9ded404c1198	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	1adffffa-4fa7-47a1-8894-ad69b14af402	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.443138+00
fb930721-8482-4994-8d28-16fc4f3fcec8	97a80487-b32c-4637-a953-9ded404c1198	95f4935e-5854-4283-b02c-59591b7fa7c5	4	AUTHORIZED	CANCELING	CANCEL_SENT	7ce55b32-e66d-41ff-a066-71baa0489a8f	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.52434+00
f08cf966-aa3f-490c-b03b-ba64799ef50c	97a80487-b32c-4637-a953-9ded404c1198	95f4935e-5854-4283-b02c-59591b7fa7c5	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	7ce55b32-e66d-41ff-a066-71baa0489a8f	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.548532+00
3e38907f-b083-4522-b18a-7323d0beb694	d619ecea-b580-4869-8827-6f604f680165	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.610699+00
fce1deb6-2a12-4afa-b42e-b19d5194ff14	d619ecea-b580-4869-8827-6f604f680165	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	e7669dc3-d8f0-4dc7-91ae-6ae30409cd3e	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.610699+00
0e29b679-93c5-4261-832c-77d680bd7c43	d619ecea-b580-4869-8827-6f604f680165	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	e7669dc3-d8f0-4dc7-91ae-6ae30409cd3e	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.639585+00
0dce3915-b2bc-4d6b-bb76-82e6248490fe	63ef2a53-7598-43e2-81c7-9041f98579b7	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.698857+00
1b5271cd-282b-4b76-bad4-175d1f7cca89	63ef2a53-7598-43e2-81c7-9041f98579b7	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	29f3e9a8-2615-4c07-a384-cad943c3f034	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.698857+00
e5864c04-c00f-4e6e-aa3a-42ec83288583	63ef2a53-7598-43e2-81c7-9041f98579b7	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	29f3e9a8-2615-4c07-a384-cad943c3f034	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.735191+00
07f9809b-9b9e-4496-8ffe-54763f2f0eef	5f748a5b-3c40-4d5b-b883-34af69b08da4	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.805461+00
e66f0cb1-f0c5-4179-aa7b-d12314454fe0	5f748a5b-3c40-4d5b-b883-34af69b08da4	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.805461+00
db92e722-208f-4203-8924-561d9a7bcc11	5f748a5b-3c40-4d5b-b883-34af69b08da4	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.859983+00
6f016cb5-8ea2-40a2-959e-f23467828433	5f748a5b-3c40-4d5b-b883-34af69b08da4	95f4935e-5854-4283-b02c-59591b7fa7c5	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.011027+00
dfc45442-9325-49cb-b2a6-5754396b2690	9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.108804+00
fbc5c696-7e1e-4903-9a6f-b6068bfd850c	9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.108804+00
91d5a3b7-bfbc-4e1f-84eb-e922f262f499	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	95f4935e-5854-4283-b02c-59591b7fa7c5	1	\N	CREATED	CREATED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.200275+00
72482b06-c5f2-41c8-8407-a29194de4ca9	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	95f4935e-5854-4283-b02c-59591b7fa7c5	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.200275+00
ac9853c3-73ba-4ad4-82f3-0a83b8f25ec2	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	95f4935e-5854-4283-b02c-59591b7fa7c5	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.300558+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
f5f7968b-9ff3-491c-b4cc-59f920027f9d	13b1ddc6-bbb9-45e4-b1d1-b0acc4699348	CREATE_PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	\\x2ca8a48caa7c1a3aadf5823c6dbe25d31e2aff8ba4041f2207ac4dd449e9a4f6	2026-12-24 21:00:46.285709+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	ae898459-7ffd-428a-94d2-cb96cbb6db3c	REFUND_PAYMENT	7e629b50-c2e2-4a06-861a-ae34cb7db98a	\\x36d76ee58329ae207de5985cfca67272bd4cea254bb9c55357965b5bc00942e4	2026-12-24 21:00:46.68826+00	d2520ad3-61ce-4929-abe7-12a7fd3137e7
f5f7968b-9ff3-491c-b4cc-59f920027f9d	d0c7a05d-fb8f-484d-82b1-617a8aa70645	CREATE_PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	\\x88d2d0ab08f4adf19349a71c814002a1c7ee564bb2bed7f34a8641bf305ef630	2026-12-24 21:00:46.855259+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	2073a139-c2d5-4377-a7a7-5e2e2452043a	REFUND_PAYMENT	1764d109-3bdf-4c3b-8582-418ad6addfaa	\\x0deba218fd5cbab372ccdfcff80c1d1a7f971deb8c77a05d14644342e430295c	2026-12-24 21:00:47.051538+00	230b5f1d-5216-4d5d-929b-1e0be146a8ce
f5f7968b-9ff3-491c-b4cc-59f920027f9d	df333163-5a84-4ca5-aef0-dda8acd33507	CREATE_PAYMENT	16a52196-f4ad-48fe-b4a5-b674db1c996b	\\xd1353227df4777978e28e6564b8d417d1bdd82d087b4a4cf0b1c39cf4893644b	2026-12-24 21:00:47.154673+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	700e6f7c-6da3-46f1-b702-e2da40b9d04f	CAPTURE_PAYMENT	16a52196-f4ad-48fe-b4a5-b674db1c996b	\\x2dfbdf0463fb749114e103090b630c711cf8c9a63174cc67cfb07315fe3a5775	2026-12-24 21:00:47.263201+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	5f97b2e6-9afa-4d90-8adf-1cf4f3093643	CREATE_PAYMENT	97a80487-b32c-4637-a953-9ded404c1198	\\x7979b2eaac5aebc2724febc9be4d912756de158c2b0cbbeb57cb58945899c55f	2026-12-24 21:00:47.398309+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	f4f4c912-d86e-4e22-8229-f861e56af297	CANCEL_PAYMENT	97a80487-b32c-4637-a953-9ded404c1198	\\x4108166eb7e69da5bf79f27d61230738a8154a6d4545ee0cfda477da191eb971	2026-12-24 21:00:47.52434+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	953350f6-66af-4752-a467-f2be8a0bd105	CREATE_PAYMENT	d619ecea-b580-4869-8827-6f604f680165	\\xb73b103e1b8361f35a59a9ab4eac54c2fb5fd267991b696b412cea0711e6937a	2026-12-24 21:00:47.610699+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	8efe30ae-8c6f-433b-b710-31b3e585c7c5	CREATE_PAYMENT	63ef2a53-7598-43e2-81c7-9041f98579b7	\\x82d0376fd5d724b38f41df7ebda8e6ec5705068097b7f4faf66250edc008c36c	2026-12-24 21:00:47.698857+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	bc78ea3b-2b73-4874-88f3-a7f8baa403c1	CREATE_PAYMENT	5f748a5b-3c40-4d5b-b883-34af69b08da4	\\xe2caf95e3d14b90641040da22658ddf16e099e1fd4f8de3dd2a52de76362b612	2026-12-24 21:00:47.805461+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	2bda0238-dd10-48cc-bd88-159f154339f0	REFUND_PAYMENT	5f748a5b-3c40-4d5b-b883-34af69b08da4	\\xeb34556b83e6d4acbb7846511e9d0daac3462cb2f27006aab34587b32d7ad6e7	2026-12-24 21:00:48.011027+00	7a797b01-0b4c-448f-84e2-00c59702363c
f5f7968b-9ff3-491c-b4cc-59f920027f9d	4dd93b83-89dd-482f-89ce-fef23245e367	CREATE_PAYMENT	9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	\\x9a66654087223a67576228f3e1d3b06c37fbebb224ce52bced4c92fd15d19741	2026-12-24 21:00:48.108804+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	c9c9e84b-303f-4d80-989d-0aec52de262b	CREATE_PAYMENT	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	\\x0d6b46a5aeaa81ff13685113ab5e7ae81d755e703c05469db48811fb6c88688f	2026-12-24 21:00:48.200275+00	\N
f5f7968b-9ff3-491c-b4cc-59f920027f9d	b5013e4f-b65b-47d0-ba16-21a0d347773b	CANCEL_PAYMENT	4c9d818d-adb0-4aca-ae90-63429dbfb2eb	\\x05c9d26b20ca9963951cbf805f3dca6200ea5a742d3166fa7e4e0cb53b3db6d3	2026-12-24 21:00:48.300558+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	a681d51c-6279-4d1a-b7d8-3d4614ca373d	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	3a42da4e-5256-4c02-beb2-52d68d85739d	252c1493-3cf7-4cae-9cf8-9aaefe37b1a7	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.285709+00	2026-12-24 21:00:46.744292+00	5	\N	2026-12-31 21:00:46.375368+00
1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	a681d51c-6279-4d1a-b7d8-3d4614ca373d	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	3a42da4e-5256-4c02-beb2-52d68d85739d	1c84e910-9a3c-4a13-8229-5ec13ea4718e	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.855259+00	2026-12-24 21:00:47.074376+00	5	\N	2026-12-31 21:00:46.876796+00
16a52196-f4ad-48fe-b4a5-b674db1c996b	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	a681d51c-6279-4d1a-b7d8-3d4614ca373d	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	3a42da4e-5256-4c02-beb2-52d68d85739d	1858981d-43b6-4607-9de6-a661773ffe9e	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.154673+00	2026-12-24 21:00:47.294484+00	4	\N	2026-12-31 21:00:47.171502+00
97a80487-b32c-4637-a953-9ded404c1198	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	a681d51c-6279-4d1a-b7d8-3d4614ca373d	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.398309+00	2026-12-24 21:00:47.548532+00	4	\N	2026-12-31 21:00:47.422652+00
d619ecea-b580-4869-8827-6f604f680165	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	a681d51c-6279-4d1a-b7d8-3d4614ca373d	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.610699+00	2026-12-24 21:00:47.639585+00	2	\N	2026-12-31 21:00:47.625432+00
63ef2a53-7598-43e2-81c7-9041f98579b7	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	a681d51c-6279-4d1a-b7d8-3d4614ca373d	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.698857+00	2026-12-24 21:00:47.735191+00	2	\N	\N
5f748a5b-3c40-4d5b-b883-34af69b08da4	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	WALLET	4000	USD	AUTOMATIC	\N	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	ec3c9fee-0195-4eec-990a-d2f56cad6262	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	3a42da4e-5256-4c02-beb2-52d68d85739d	\N	54743732-f203-428d-80f6-6dfe74a50b5e	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.805461+00	2026-12-24 21:00:48.011027+00	3	\N	2026-12-31 21:00:47.823021+00
9a26368c-a1aa-4344-9c0a-4b272ddb2b3e	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	WALLET	800	USD	MANUAL	\N	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	5979e4b9-9503-4c5a-86d3-270c8b31667e	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.108804+00	2026-12-24 21:00:48.108804+00	1	\N	2026-12-31 21:00:48.123682+00
4c9d818d-adb0-4aca-ae90-63429dbfb2eb	95f4935e-5854-4283-b02c-59591b7fa7c5	608b1335-08fc-4514-acde-b86d2e62786a	WALLET	600	USD	MANUAL	\N	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	6e282352-56da-4dea-91df-ce97c79e6945	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.200275+00	2026-12-24 21:00:48.300558+00	2	\N	2026-12-31 21:00:48.218039+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
d2520ad3-61ce-4929-abe7-12a7fd3137e7	7e629b50-c2e2-4a06-861a-ae34cb7db98a	95f4935e-5854-4283-b02c-59591b7fa7c5	3000	customer request	SUCCEEDED	67ac4999-f450-4f9e-8490-04fc776960c9	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:46.695959+00	2026-12-24 21:00:46.776262+00	2026-12-24 21:00:46.744292+00
230b5f1d-5216-4d5d-929b-1e0be146a8ce	1764d109-3bdf-4c3b-8582-418ad6addfaa	95f4935e-5854-4283-b02c-59591b7fa7c5	2000	customer request	SUCCEEDED	7622a875-f682-4867-b4d1-c598447bf058	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:47.05451+00	2026-12-24 21:00:47.093793+00	2026-12-24 21:00:47.074376+00
7a797b01-0b4c-448f-84e2-00c59702363c	5f748a5b-3c40-4d5b-b883-34af69b08da4	95f4935e-5854-4283-b02c-59591b7fa7c5	1000	customer request	SUCCEEDED	64ef6d73-fae3-41ea-870d-52ec52192e0b	\N	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:48.015363+00	2026-12-24 21:00:48.038739+00	2026-12-24 21:00:48.011027+00
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
c799bc54-452d-44e6-8291-05a39e14b53c	0d1ef6e5-4832-4b01-ba8f-eb30d3cfb292	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	0f1b3a78-ce8a-4482-8b2a-bd3326cb267c	USD	0	2500
c799bc54-452d-44e6-8291-05a39e14b53c	36704499-e682-43c3-abcb-79960301cf74	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	3a42da4e-5256-4c02-beb2-52d68d85739d	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	4bb87285-f48d-4aaf-b744-aab388de9f3e	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	500161b9-52f7-4986-a385-b7eae93830d5	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	5985758f-6b38-4e58-9500-7f169af0dcc3	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	706b839b-6df2-4996-ba85-5fc4c032e595	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	715f8fa3-8d73-4f63-bfad-973242dcc7f4	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	9a8f2b41-adfd-4610-998a-2b83a1f4ad3c	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	a61b2707-f9ba-48c7-b9b1-50f4b60689f6	USD	0	0
c799bc54-452d-44e6-8291-05a39e14b53c	b9eef957-7cbe-4dad-a60b-f79ea272dbf4	USD	2500	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note, integration_id) FROM stdin;
d3abe579-f951-4dd4-a50a-6572b90fa193	SIM-A	evt_59a7a2c7c68240a897369b6b6e79532f	2026-12-24 21:00:46.471924+00	t	{"eventId":"evt_59a7a2c7c68240a897369b6b6e79532f","operation":"AUTHORIZE","idempotencyKey":"pay_7e629b50-c2e2-4a06-861a-ae34cb7db98a_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-24T21:00:46.440239500Z"}	APPLIED	a681d51c-6279-4d1a-b7d8-3d4614ca373d	7e629b50-c2e2-4a06-861a-ae34cb7db98a	bfcbf024-f347-474b-877f-a69cc2bb834e	1	\N	2026-12-24 21:00:46.471924+00	applied as the outcome of AUTHORIZE	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
2f842fe1-e8e7-4e8a-aa99-fb0ed044ddf2	SIM-A	evt_de443f1fc66641dd9f22c7519e7e5452	2026-12-24 21:00:46.561597+00	t	{"eventId":"evt_de443f1fc66641dd9f22c7519e7e5452","operation":"CAPTURE","idempotencyKey":"pay_7e629b50-c2e2-4a06-861a-ae34cb7db98a_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-24T21:00:46.545220Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	7e629b50-c2e2-4a06-861a-ae34cb7db98a	249a03a6-0d4e-4974-8867-f83eb3e4c516	1	\N	2026-12-24 21:00:46.561597+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
5fa7751b-69fa-4105-bc64-8c5a92014c7c	SIM-A	evt_5d8b861687314f4e81b5f5740c888f95	2026-12-24 21:00:46.749369+00	t	{"eventId":"evt_5d8b861687314f4e81b5f5740c888f95","operation":"REFUND","idempotencyKey":"pay_7e629b50-c2e2-4a06-861a-ae34cb7db98a_refund_d2520ad3-61ce-4929-abe7-12a7fd3137e7_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-24T21:00:46.739096500Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	7e629b50-c2e2-4a06-861a-ae34cb7db98a	db3adb9e-0958-43bc-b8de-dacddae417c2	1	\N	2026-12-24 21:00:46.749369+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
9235cae3-10f8-4cc1-80f0-554b99b2102b	SIM-A	evt_1be9c26ab4c943ff8092bf3c78e89b86	2026-12-24 21:00:46.900666+00	t	{"eventId":"evt_1be9c26ab4c943ff8092bf3c78e89b86","operation":"AUTHORIZE","idempotencyKey":"pay_1764d109-3bdf-4c3b-8582-418ad6addfaa_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-24T21:00:46.891581800Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	1764d109-3bdf-4c3b-8582-418ad6addfaa	104da98a-50b3-4f2c-a5e6-80027a570974	1	\N	2026-12-24 21:00:46.900666+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
a1b5e350-5c86-47eb-af00-42c2d174f34b	SIM-A	evt_d8bda10aeafd481482836b9c3c72d20c	2026-12-24 21:00:46.946113+00	t	{"eventId":"evt_d8bda10aeafd481482836b9c3c72d20c","operation":"CAPTURE","idempotencyKey":"pay_1764d109-3bdf-4c3b-8582-418ad6addfaa_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-24T21:00:46.936662500Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	1764d109-3bdf-4c3b-8582-418ad6addfaa	85248b90-09aa-4454-be9b-704199b75dbf	1	\N	2026-12-24 21:00:46.946113+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
f5d3cd81-8678-462a-92bc-00890e2902fe	SIM-A	evt_ddc90fb0021f40cea7f6f1a460b241fa	2026-12-24 21:00:47.077989+00	t	{"eventId":"evt_ddc90fb0021f40cea7f6f1a460b241fa","operation":"REFUND","idempotencyKey":"pay_1764d109-3bdf-4c3b-8582-418ad6addfaa_refund_230b5f1d-5216-4d5d-929b-1e0be146a8ce_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-24T21:00:47.070129700Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	1764d109-3bdf-4c3b-8582-418ad6addfaa	e24167d7-93e1-4c9d-b81e-95dc7386e16e	1	\N	2026-12-24 21:00:47.077989+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
e4e9870d-add7-4358-baae-7a7cd35a0cfa	SIM-A	evt_08947b0bf5ea4c6db41ca3c33916685e	2026-12-24 21:00:47.190656+00	t	{"eventId":"evt_08947b0bf5ea4c6db41ca3c33916685e","operation":"AUTHORIZE","idempotencyKey":"pay_16a52196-f4ad-48fe-b4a5-b674db1c996b_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-24T21:00:47.182657600Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	16a52196-f4ad-48fe-b4a5-b674db1c996b	1ad9055d-8f61-44cd-9f77-b543ea620aa5	1	\N	2026-12-24 21:00:47.190656+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
74dbe760-5c94-4ec9-8634-529bb27d1503	SIM-A	evt_5c11696f668e4185b3947a5f0167157a	2026-12-24 21:00:47.298081+00	t	{"eventId":"evt_5c11696f668e4185b3947a5f0167157a","operation":"CAPTURE","idempotencyKey":"pay_16a52196-f4ad-48fe-b4a5-b674db1c996b_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-24T21:00:47.290272100Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	16a52196-f4ad-48fe-b4a5-b674db1c996b	27144dd4-73a2-4ec5-854e-80a77d73fa6a	1	\N	2026-12-24 21:00:47.298081+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
d3daa66f-1531-43e2-870d-955d66e0ad03	SIM-A	evt_ff20cef750cb414a9c046e02650b4ff2	2026-12-24 21:00:47.445841+00	t	{"eventId":"evt_ff20cef750cb414a9c046e02650b4ff2","operation":"AUTHORIZE","idempotencyKey":"pay_97a80487-b32c-4637-a953-9ded404c1198_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-24T21:00:47.437910500Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	97a80487-b32c-4637-a953-9ded404c1198	1adffffa-4fa7-47a1-8894-ad69b14af402	1	\N	2026-12-24 21:00:47.445841+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
2f390c45-ca1e-4e8e-bc8f-2afba1fa369e	SIM-A	evt_68d04830280745f2b9b752aa7853cf95	2026-12-24 21:00:47.551846+00	t	{"eventId":"evt_68d04830280745f2b9b752aa7853cf95","operation":"CANCEL","idempotencyKey":"pay_97a80487-b32c-4637-a953-9ded404c1198_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-24T21:00:47.544022900Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	97a80487-b32c-4637-a953-9ded404c1198	7ce55b32-e66d-41ff-a066-71baa0489a8f	1	\N	2026-12-24 21:00:47.551846+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
a40cd43a-d35c-47e6-a1b2-4a0ae165e7c6	SIM-A	evt_f4916557f6d8433e948cdee11ff21c20	2026-12-24 21:00:47.642952+00	t	{"eventId":"evt_f4916557f6d8433e948cdee11ff21c20","operation":"AUTHORIZE","idempotencyKey":"pay_d619ecea-b580-4869-8827-6f604f680165_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-24T21:00:47.635253700Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	d619ecea-b580-4869-8827-6f604f680165	e7669dc3-d8f0-4dc7-91ae-6ae30409cd3e	1	\N	2026-12-24 21:00:47.642952+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
e13e281d-bbb4-4a7f-be6b-d058bd151337	SIM-A	evt_f4d6262521ce4d318bce5500d04c0f24	2026-12-24 21:00:47.739202+00	t	{"eventId":"evt_f4d6262521ce4d318bce5500d04c0f24","operation":"AUTHORIZE","idempotencyKey":"pay_63ef2a53-7598-43e2-81c7-9041f98579b7_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-24T21:00:47.730481500Z"}	NO_OP	a681d51c-6279-4d1a-b7d8-3d4614ca373d	63ef2a53-7598-43e2-81c7-9041f98579b7	29f3e9a8-2615-4c07-a384-cad943c3f034	1	\N	2026-12-24 21:00:47.739202+00	agrees with the recorded outcome	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
\.


--
-- Data for Name: processor_integrations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at) FROM stdin;
2754b0ec-3bd4-474c-ab59-a0eb4b162e5d	SIM-A	http://localhost:52352	SIM-A	t	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:44.603826+00
5a4137a6-aab6-44c5-ab7a-ac8971a98334	SIM-B	http://localhost:52358	SIM-B	t	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:44.704189+00
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at, integration_id) FROM stdin;
a681d51c-6279-4d1a-b7d8-3d4614ca373d	95f4935e-5854-4283-b02c-59591b7fa7c5	SIM-A	USD	4bb87285-f48d-4aaf-b744-aab388de9f3e	0	t	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:44.664343+00	2754b0ec-3bd4-474c-ab59-a0eb4b162e5d
02ca8f97-ba81-4b98-a745-113b52d5eaf9	95f4935e-5854-4283-b02c-59591b7fa7c5	SIM-B	USD	715f8fa3-8d73-4f63-bfad-973242dcc7f4	1	t	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:44.732047+00	5a4137a6-aab6-44c5-ab7a-ac8971a98334
\.


--
-- Data for Name: projection_rebuilds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.projection_rebuilds (id, projection_name, projection_version, status, requested_by_api_key_id, started_at, finished_at) FROM stdin;
\.


--
-- Data for Name: projection_state; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.projection_state (projection_name, active_version, building_version, updated_at) FROM stdin;
merchant-activity	1	\N	2026-12-24 21:00:33.661776+00
\.


--
-- Data for Name: schema_info; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.schema_info (id, baseline_version, created_at) FROM stdin;
1	1	2026-12-24 21:00:32.385574+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
0e2a5570-da03-4b25-bef1-c3ee4c4651fc	95f4935e-5854-4283-b02c-59591b7fa7c5	ON_DEMAND	f5f7968b-9ff3-491c-b4cc-59f920027f9d	2026-12-24 21:00:49.451071+00	2026-12-24 21:00:49.55462+00	PASSED	repeatable read, read only	21	47	14	0	[]	[]
\.


--
-- Name: ledger_transactions_booking_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.ledger_transactions_booking_seq_seq', 21, true);


--
-- Name: outbox_events_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.outbox_events_seq_seq', 56, true);


--
-- Name: account_balances account_balances_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.account_balances
    ADD CONSTRAINT account_balances_pkey PRIMARY KEY (account_id);


--
-- Name: accounting_periods accounting_periods_no_overlap; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounting_periods
    ADD CONSTRAINT accounting_periods_no_overlap EXCLUDE USING gist (ledger_id WITH =, tstzrange(starts_at, ends_at, '[)'::text) WITH &&);


--
-- Name: accounting_periods accounting_periods_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounting_periods
    ADD CONSTRAINT accounting_periods_pkey PRIMARY KEY (id);


--
-- Name: accounts accounts_id_ledger_currency_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounts
    ADD CONSTRAINT accounts_id_ledger_currency_key UNIQUE (id, ledger_id, currency);


--
-- Name: accounts accounts_id_normal_allow_negative_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounts
    ADD CONSTRAINT accounts_id_normal_allow_negative_key UNIQUE (id, normal_balance, allow_negative);


--
-- Name: accounts accounts_ledger_code_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounts
    ADD CONSTRAINT accounts_ledger_code_key UNIQUE (ledger_id, code);


--
-- Name: accounts accounts_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounts
    ADD CONSTRAINT accounts_pkey PRIMARY KEY (id);


--
-- Name: api_keys api_keys_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.api_keys
    ADD CONSTRAINT api_keys_pkey PRIMARY KEY (id);


--
-- Name: balance_rebuilds balance_rebuilds_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.balance_rebuilds
    ADD CONSTRAINT balance_rebuilds_pkey PRIMARY KEY (id);


--
-- Name: consumed_events consumed_events_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.consumed_events
    ADD CONSTRAINT consumed_events_pkey PRIMARY KEY (consumer_name, event_id);


--
-- Name: consumer_positions consumer_positions_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.consumer_positions
    ADD CONSTRAINT consumer_positions_pkey PRIMARY KEY (consumer_name, aggregate_type, aggregate_id);


--
-- Name: currencies currencies_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.currencies
    ADD CONSTRAINT currencies_pkey PRIMARY KEY (code);


--
-- Name: dead_letter_replays dead_letter_replays_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.dead_letter_replays
    ADD CONSTRAINT dead_letter_replays_pkey PRIMARY KEY (dlt_topic, kafka_partition, kafka_offset);


--
-- Name: entries entries_account_version_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.entries
    ADD CONSTRAINT entries_account_version_key UNIQUE (account_id, account_version);


--
-- Name: entries entries_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.entries
    ADD CONSTRAINT entries_pkey PRIMARY KEY (id);


--
-- Name: flyway_schema_history flyway_schema_history_pk; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.flyway_schema_history
    ADD CONSTRAINT flyway_schema_history_pk PRIMARY KEY (installed_rank);


--
-- Name: fx_conversions fx_conversions_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_pkey PRIMARY KEY (id);


--
-- Name: fx_conversions fx_conversions_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_transaction_key UNIQUE (transaction_id);


--
-- Name: holds holds_authorization_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_authorization_transaction_key UNIQUE (authorization_transaction_id);


--
-- Name: holds holds_capture_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_capture_transaction_key UNIQUE (capture_transaction_id);


--
-- Name: holds holds_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_pkey PRIMARY KEY (id);


--
-- Name: idempotency_keys idempotency_keys_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.idempotency_keys
    ADD CONSTRAINT idempotency_keys_pkey PRIMARY KEY (api_key_id, idempotency_key);


--
-- Name: ledger_transactions ledger_transactions_booking_seq_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_booking_seq_key UNIQUE (booking_seq);


--
-- Name: ledger_transactions ledger_transactions_id_ledger_effective_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_id_ledger_effective_key UNIQUE (id, ledger_id, effective_at);


--
-- Name: ledger_transactions ledger_transactions_id_ledger_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_id_ledger_key UNIQUE (id, ledger_id);


--
-- Name: ledger_transactions ledger_transactions_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_pkey PRIMARY KEY (id);


--
-- Name: ledgers ledgers_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledgers
    ADD CONSTRAINT ledgers_pkey PRIMARY KEY (id);


--
-- Name: merchant_activity merchant_activity_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_activity
    ADD CONSTRAINT merchant_activity_pkey PRIMARY KEY (projection_version, event_id);


--
-- Name: merchant_activity merchant_activity_version_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_activity
    ADD CONSTRAINT merchant_activity_version_key UNIQUE (projection_version, payment_id, aggregate_version);


--
-- Name: merchants merchants_id_ledger_currency_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_id_ledger_currency_key UNIQUE (id, ledger_id, currency);


--
-- Name: merchants merchants_ledger_code_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_ledger_code_key UNIQUE (ledger_id, code);


--
-- Name: merchants merchants_payable_account_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_payable_account_key UNIQUE (payable_account_id);


--
-- Name: merchants merchants_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_pkey PRIMARY KEY (id);


--
-- Name: outbox_events outbox_events_aggregate_version_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.outbox_events
    ADD CONSTRAINT outbox_events_aggregate_version_key UNIQUE (aggregate_type, aggregate_id, aggregate_version);


--
-- Name: outbox_events outbox_events_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.outbox_events
    ADD CONSTRAINT outbox_events_pkey PRIMARY KEY (id);


--
-- Name: outbox_events outbox_events_seq_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.outbox_events
    ADD CONSTRAINT outbox_events_seq_key UNIQUE (seq);


--
-- Name: outbox_events outbox_events_source_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.outbox_events
    ADD CONSTRAINT outbox_events_source_key UNIQUE (source_table, source_id);


--
-- Name: parked_events parked_events_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.parked_events
    ADD CONSTRAINT parked_events_pkey PRIMARY KEY (consumer_name, event_id);


--
-- Name: parked_events parked_events_version_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.parked_events
    ADD CONSTRAINT parked_events_version_key UNIQUE (consumer_name, aggregate_type, aggregate_id, aggregate_version);


--
-- Name: payment_attempts payment_attempts_number_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_attempts
    ADD CONSTRAINT payment_attempts_number_key UNIQUE (payment_id, attempt_no);


--
-- Name: payment_attempts payment_attempts_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_attempts
    ADD CONSTRAINT payment_attempts_pkey PRIMARY KEY (id);


--
-- Name: payment_events payment_events_id_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_events
    ADD CONSTRAINT payment_events_id_key UNIQUE (id);


--
-- Name: payment_events payment_events_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_events
    ADD CONSTRAINT payment_events_pkey PRIMARY KEY (payment_id, seq);


--
-- Name: payment_idempotency_keys payment_idempotency_keys_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_idempotency_keys
    ADD CONSTRAINT payment_idempotency_keys_pkey PRIMARY KEY (api_key_id, idempotency_key);


--
-- Name: payment_intents payment_intents_capture_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_capture_transaction_key UNIQUE (capture_transaction_id);


--
-- Name: payment_intents payment_intents_fee_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_fee_transaction_key UNIQUE (fee_transaction_id);


--
-- Name: payment_intents payment_intents_hold_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_hold_key UNIQUE (hold_id);


--
-- Name: payment_intents payment_intents_id_ledger_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_id_ledger_key UNIQUE (id, ledger_id);


--
-- Name: payment_intents payment_intents_id_processor_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_id_processor_key UNIQUE (id, processor_id);


--
-- Name: payment_intents payment_intents_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_pkey PRIMARY KEY (id);


--
-- Name: payment_refunds payment_refunds_id_payment_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_refunds
    ADD CONSTRAINT payment_refunds_id_payment_key UNIQUE (id, payment_id);


--
-- Name: payment_refunds payment_refunds_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_refunds
    ADD CONSTRAINT payment_refunds_pkey PRIMARY KEY (id);


--
-- Name: payment_refunds payment_refunds_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_refunds
    ADD CONSTRAINT payment_refunds_transaction_key UNIQUE (refund_transaction_id);


--
-- Name: period_closing_balances period_closing_balances_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.period_closing_balances
    ADD CONSTRAINT period_closing_balances_pkey PRIMARY KEY (period_id, account_id);


--
-- Name: processor_callbacks processor_callbacks_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_callbacks
    ADD CONSTRAINT processor_callbacks_pkey PRIMARY KEY (id);


--
-- Name: processor_integrations processor_integrations_code_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_integrations
    ADD CONSTRAINT processor_integrations_code_key UNIQUE (code);


--
-- Name: processor_integrations processor_integrations_id_code_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_integrations
    ADD CONSTRAINT processor_integrations_id_code_key UNIQUE (id, code);


--
-- Name: processor_integrations processor_integrations_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_integrations
    ADD CONSTRAINT processor_integrations_pkey PRIMARY KEY (id);


--
-- Name: processors processors_id_ledger_currency_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_id_ledger_currency_key UNIQUE (id, ledger_id, currency);


--
-- Name: processors processors_ledger_code_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_ledger_code_key UNIQUE (ledger_id, code);


--
-- Name: processors processors_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_pkey PRIMARY KEY (id);


--
-- Name: processors processors_receivable_account_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_receivable_account_key UNIQUE (receivable_account_id);


--
-- Name: projection_rebuilds projection_rebuilds_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.projection_rebuilds
    ADD CONSTRAINT projection_rebuilds_pkey PRIMARY KEY (id);


--
-- Name: projection_rebuilds projection_rebuilds_version_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.projection_rebuilds
    ADD CONSTRAINT projection_rebuilds_version_key UNIQUE (projection_name, projection_version);


--
-- Name: projection_state projection_state_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.projection_state
    ADD CONSTRAINT projection_state_pkey PRIMARY KEY (projection_name);


--
-- Name: schema_info schema_info_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.schema_info
    ADD CONSTRAINT schema_info_pkey PRIMARY KEY (id);


--
-- Name: verification_runs verification_runs_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.verification_runs
    ADD CONSTRAINT verification_runs_pkey PRIMARY KEY (id);


--
-- Name: accounts_ledger_currency_system_role_key; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX accounts_ledger_currency_system_role_key ON ledger.accounts USING btree (ledger_id, currency, system_role) WHERE (system_role IS NOT NULL);


--
-- Name: balance_rebuilds_ledger_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX balance_rebuilds_ledger_idx ON ledger.balance_rebuilds USING btree (ledger_id, started_at);


--
-- Name: entries_account_effective_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX entries_account_effective_idx ON ledger.entries USING btree (account_id, effective_at);


--
-- Name: entries_transaction_id_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX entries_transaction_id_idx ON ledger.entries USING btree (transaction_id);


--
-- Name: flyway_schema_history_s_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX flyway_schema_history_s_idx ON ledger.flyway_schema_history USING btree (success);


--
-- Name: fx_conversions_ledger_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX fx_conversions_ledger_idx ON ledger.fx_conversions USING btree (ledger_id, created_at);


--
-- Name: holds_authorized_expiry_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX holds_authorized_expiry_idx ON ledger.holds USING btree (expires_at) WHERE (state = 'AUTHORIZED'::text);


--
-- Name: holds_ledger_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX holds_ledger_idx ON ledger.holds USING btree (ledger_id);


--
-- Name: idempotency_keys_ledger_id_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX idempotency_keys_ledger_id_idx ON ledger.idempotency_keys USING btree (ledger_id);


--
-- Name: idempotency_keys_transaction_id_key; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX idempotency_keys_transaction_id_key ON ledger.idempotency_keys USING btree (transaction_id) WHERE (transaction_id IS NOT NULL);


--
-- Name: ledger_transactions_adjusts_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX ledger_transactions_adjusts_idx ON ledger.ledger_transactions USING btree (adjusts_transaction_id) WHERE (adjusts_transaction_id IS NOT NULL);


--
-- Name: ledger_transactions_external_reference_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX ledger_transactions_external_reference_idx ON ledger.ledger_transactions USING btree (ledger_id, external_reference) WHERE (external_reference IS NOT NULL);


--
-- Name: ledger_transactions_reverses_key; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX ledger_transactions_reverses_key ON ledger.ledger_transactions USING btree (reverses_transaction_id) WHERE (reverses_transaction_id IS NOT NULL);


--
-- Name: merchant_activity_merchant_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX merchant_activity_merchant_idx ON ledger.merchant_activity USING btree (projection_version, merchant_id, occurred_at, payment_id, aggregate_version);


--
-- Name: merchant_activity_payment_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX merchant_activity_payment_idx ON ledger.merchant_activity USING btree (projection_version, payment_id, aggregate_version);


--
-- Name: outbox_events_unpublished_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX outbox_events_unpublished_idx ON ledger.outbox_events USING btree (seq) WHERE (published_at IS NULL);


--
-- Name: payment_attempts_one_pending_key; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX payment_attempts_one_pending_key ON ledger.payment_attempts USING btree (payment_id) WHERE ((outcome = 'PENDING'::text) AND (refund_id IS NULL));


--
-- Name: payment_attempts_one_pending_refund_key; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX payment_attempts_one_pending_refund_key ON ledger.payment_attempts USING btree (refund_id) WHERE ((outcome = 'PENDING'::text) AND (refund_id IS NOT NULL));


--
-- Name: payment_attempts_pending_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_attempts_pending_idx ON ledger.payment_attempts USING btree (sent_at) WHERE (outcome = 'PENDING'::text);


--
-- Name: payment_attempts_processor_key_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_attempts_processor_key_idx ON ledger.payment_attempts USING btree (processor_idempotency_key);


--
-- Name: payment_idempotency_keys_payment_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_idempotency_keys_payment_idx ON ledger.payment_idempotency_keys USING btree (payment_id);


--
-- Name: payment_intents_authorization_expiry_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_intents_authorization_expiry_idx ON ledger.payment_intents USING btree (authorization_expires_at) WHERE (status = 'AUTHORIZED'::text);


--
-- Name: payment_intents_fence_pending_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_intents_fence_pending_idx ON ledger.payment_intents USING btree (next_resolution_at) WHERE (fence_state = 'PENDING'::text);


--
-- Name: payment_intents_ledger_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_intents_ledger_idx ON ledger.payment_intents USING btree (ledger_id, created_at);


--
-- Name: payment_intents_unknown_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_intents_unknown_idx ON ledger.payment_intents USING btree (next_resolution_at) WHERE (status = ANY (ARRAY['AUTH_UNKNOWN'::text, 'CAPTURE_UNKNOWN'::text, 'CANCEL_UNKNOWN'::text]));


--
-- Name: payment_refunds_payment_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_refunds_payment_idx ON ledger.payment_refunds USING btree (payment_id, created_at);


--
-- Name: payment_refunds_unknown_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payment_refunds_unknown_idx ON ledger.payment_refunds USING btree (next_resolution_at) WHERE (status = 'UNKNOWN'::text);


--
-- Name: processor_callbacks_event_key; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX processor_callbacks_event_key ON ledger.processor_callbacks USING btree (processor_code, processor_event_id) WHERE (status <> 'DUPLICATE'::text);


--
-- Name: processor_callbacks_payment_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX processor_callbacks_payment_idx ON ledger.processor_callbacks USING btree (payment_id) WHERE (payment_id IS NOT NULL);


--
-- Name: processor_callbacks_retry_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX processor_callbacks_retry_idx ON ledger.processor_callbacks USING btree (next_retry_at) WHERE (status = ANY (ARRAY['PENDING'::text, 'UNMATCHED'::text]));


--
-- Name: processor_callbacks_unmatched_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX processor_callbacks_unmatched_idx ON ledger.processor_callbacks USING btree (integration_id) WHERE (payment_id IS NULL);


--
-- Name: processors_integration_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX processors_integration_idx ON ledger.processors USING btree (integration_id);


--
-- Name: projection_rebuilds_one_building; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX projection_rebuilds_one_building ON ledger.projection_rebuilds USING btree (projection_name) WHERE (status = 'BUILDING'::text);


--
-- Name: verification_runs_ledger_started_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX verification_runs_ledger_started_idx ON ledger.verification_runs USING btree (ledger_id, started_at);


--
-- Name: accounting_periods accounting_periods_guard_insert; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER accounting_periods_guard_insert BEFORE INSERT ON ledger.accounting_periods FOR EACH ROW EXECUTE FUNCTION ledger.guard_period_insert();


--
-- Name: accounting_periods accounting_periods_guard_update; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER accounting_periods_guard_update BEFORE DELETE OR UPDATE ON ledger.accounting_periods FOR EACH ROW EXECUTE FUNCTION ledger.guard_period_update();


--
-- Name: accounting_periods accounting_periods_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER accounting_periods_no_truncate BEFORE TRUNCATE ON ledger.accounting_periods FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: accounting_periods accounting_periods_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER accounting_periods_outbox_complete AFTER UPDATE OF status ON ledger.accounting_periods DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.status = 'CLOSED'::text)) EXECUTE FUNCTION ledger.require_outbox_event('accounting_periods');


--
-- Name: accounts accounts_system_role_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER accounts_system_role_immutable BEFORE UPDATE ON ledger.accounts FOR EACH ROW EXECUTE FUNCTION ledger.guard_account_system_role();


--
-- Name: balance_rebuilds balance_rebuilds_append_only; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER balance_rebuilds_append_only BEFORE DELETE OR UPDATE ON ledger.balance_rebuilds FOR EACH ROW EXECUTE FUNCTION ledger.guard_balance_rebuild();


--
-- Name: balance_rebuilds balance_rebuilds_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER balance_rebuilds_no_truncate BEFORE TRUNCATE ON ledger.balance_rebuilds FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: consumed_events consumed_events_append_only; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER consumed_events_append_only BEFORE DELETE OR UPDATE ON ledger.consumed_events FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();


--
-- Name: consumed_events consumed_events_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER consumed_events_no_truncate BEFORE TRUNCATE ON ledger.consumed_events FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: consumer_positions consumer_positions_forward_only; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER consumer_positions_forward_only BEFORE UPDATE ON ledger.consumer_positions FOR EACH ROW EXECUTE FUNCTION ledger.guard_consumer_position();


--
-- Name: dead_letter_replays dead_letter_replays_append_only; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER dead_letter_replays_append_only BEFORE DELETE OR UPDATE ON ledger.dead_letter_replays FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();


--
-- Name: entries entries_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER entries_immutable BEFORE DELETE OR UPDATE ON ledger.entries FOR EACH ROW EXECUTE FUNCTION ledger.guard_entry_immutability();


--
-- Name: entries entries_linked_transaction_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER entries_linked_transaction_consistent AFTER INSERT OR UPDATE ON ledger.entries DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_linked_transaction_entry();


--
-- Name: entries entries_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER entries_no_truncate BEFORE TRUNCATE ON ledger.entries FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: entries entries_payment_transaction_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER entries_payment_transaction_consistent AFTER INSERT ON ledger.entries DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_entry();


--
-- Name: entries entries_transaction_balanced; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER entries_transaction_balanced AFTER INSERT OR UPDATE ON ledger.entries DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_transaction_balanced();


--
-- Name: fx_conversions fx_conversions_append_only; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER fx_conversions_append_only BEFORE DELETE OR UPDATE ON ledger.fx_conversions FOR EACH ROW EXECUTE FUNCTION ledger.guard_fx_conversion();


--
-- Name: fx_conversions fx_conversions_consistent_with_transaction; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER fx_conversions_consistent_with_transaction AFTER INSERT ON ledger.fx_conversions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_fx_conversion_record_row();


--
-- Name: fx_conversions fx_conversions_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER fx_conversions_no_truncate BEFORE TRUNCATE ON ledger.fx_conversions FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: fx_conversions fx_conversions_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER fx_conversions_outbox_complete AFTER INSERT ON ledger.fx_conversions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('fx_conversions');


--
-- Name: holds holds_consistent_with_transactions; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER holds_consistent_with_transactions AFTER INSERT OR UPDATE ON ledger.holds DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_hold_row();


--
-- Name: holds holds_lifecycle; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER holds_lifecycle BEFORE INSERT OR DELETE OR UPDATE ON ledger.holds FOR EACH ROW EXECUTE FUNCTION ledger.guard_hold_lifecycle();


--
-- Name: holds holds_managed_consistent_with_payment; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER holds_managed_consistent_with_payment AFTER UPDATE ON ledger.holds DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.managed_by IS NOT NULL)) EXECUTE FUNCTION ledger.check_managed_hold_row();


--
-- Name: holds holds_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER holds_no_truncate BEFORE TRUNCATE ON ledger.holds FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: idempotency_keys idempotency_keys_completed_at_commit; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER idempotency_keys_completed_at_commit AFTER INSERT ON ledger.idempotency_keys DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_idempotency_key_completed();


--
-- Name: idempotency_keys idempotency_keys_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER idempotency_keys_immutable BEFORE DELETE OR UPDATE ON ledger.idempotency_keys FOR EACH ROW EXECUTE FUNCTION ledger.guard_idempotency_key_immutability();


--
-- Name: idempotency_keys idempotency_keys_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER idempotency_keys_no_truncate BEFORE TRUNCATE ON ledger.idempotency_keys FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: ledger_transactions ledger_transactions_fx_conversion_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_fx_conversion_recorded AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = 'FX_CONVERSION'::text)) EXECUTE FUNCTION ledger.check_fx_conversion_transaction_row();


--
-- Name: ledger_transactions ledger_transactions_has_entries; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_has_entries AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_transaction_has_entries();


--
-- Name: ledger_transactions ledger_transactions_hold_linked; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_hold_linked AFTER INSERT OR UPDATE ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = ANY (ARRAY['HOLD_AUTHORIZATION'::text, 'HOLD_CAPTURE'::text]))) EXECUTE FUNCTION ledger.check_hold_transaction_row();


--
-- Name: ledger_transactions ledger_transactions_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER ledger_transactions_immutable BEFORE DELETE OR UPDATE ON ledger.ledger_transactions FOR EACH ROW EXECUTE FUNCTION ledger.guard_transaction_immutability();


--
-- Name: ledger_transactions ledger_transactions_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER ledger_transactions_no_truncate BEFORE TRUNCATE ON ledger.ledger_transactions FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: ledger_transactions ledger_transactions_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_outbox_complete AFTER INSERT OR UPDATE OF status ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.status = 'POSTED'::text)) EXECUTE FUNCTION ledger.require_outbox_event('ledger_transactions');


--
-- Name: ledger_transactions ledger_transactions_payment_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_payment_recorded AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = ANY (ARRAY['PAYMENT_CAPTURE'::text, 'PAYMENT_FEE'::text, 'REFUND'::text]))) EXECUTE FUNCTION ledger.check_payment_transaction_row();


--
-- Name: ledger_transactions ledger_transactions_require_open_period; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER ledger_transactions_require_open_period BEFORE INSERT ON ledger.ledger_transactions FOR EACH ROW EXECUTE FUNCTION ledger.require_open_period();


--
-- Name: ledger_transactions ledger_transactions_reversal_mirrors_target; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_reversal_mirrors_target AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = 'REVERSAL'::text)) EXECUTE FUNCTION ledger.check_reversal_on_insert();


--
-- Name: merchants merchants_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER merchants_immutable BEFORE DELETE OR UPDATE ON ledger.merchants FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_party();


--
-- Name: merchants merchants_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER merchants_no_truncate BEFORE TRUNCATE ON ledger.merchants FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: merchants merchants_payable_account_kind; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER merchants_payable_account_kind BEFORE INSERT ON ledger.merchants FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_party_account();


--
-- Name: outbox_events outbox_events_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER outbox_events_guard BEFORE INSERT OR DELETE OR UPDATE ON ledger.outbox_events FOR EACH ROW EXECUTE FUNCTION ledger.guard_outbox_event();


--
-- Name: outbox_events outbox_events_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER outbox_events_no_truncate BEFORE TRUNCATE ON ledger.outbox_events FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: outbox_events outbox_events_source_exists; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER outbox_events_source_exists AFTER INSERT ON ledger.outbox_events DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_source();


--
-- Name: payment_attempts payment_attempts_append_only; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_attempts_append_only BEFORE DELETE OR UPDATE ON ledger.payment_attempts FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_attempt();


--
-- Name: payment_attempts payment_attempts_fence_target; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_attempts_fence_target BEFORE INSERT ON ledger.payment_attempts FOR EACH ROW EXECUTE FUNCTION ledger.check_fence_attempt();


--
-- Name: payment_attempts payment_attempts_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_attempts_no_truncate BEFORE TRUNCATE ON ledger.payment_attempts FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: payment_events payment_events_append_only; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_events_append_only BEFORE DELETE OR UPDATE ON ledger.payment_events FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_event();


--
-- Name: payment_events payment_events_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_events_no_truncate BEFORE TRUNCATE ON ledger.payment_events FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: payment_events payment_events_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payment_events_outbox_complete AFTER INSERT ON ledger.payment_events DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('payment_events');


--
-- Name: payment_idempotency_keys payment_idempotency_keys_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_idempotency_keys_immutable BEFORE DELETE OR UPDATE ON ledger.payment_idempotency_keys FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_idempotency_key();


--
-- Name: payment_idempotency_keys payment_idempotency_keys_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_idempotency_keys_no_truncate BEFORE TRUNCATE ON ledger.payment_idempotency_keys FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: payment_intents payment_intents_consistent_with_ledger; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payment_intents_consistent_with_ledger AFTER INSERT OR UPDATE ON ledger.payment_intents DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_row();


--
-- Name: payment_intents payment_intents_lifecycle; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_intents_lifecycle BEFORE INSERT OR DELETE OR UPDATE ON ledger.payment_intents FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_intent();


--
-- Name: payment_intents payment_intents_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_intents_no_truncate BEFORE TRUNCATE ON ledger.payment_intents FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: payment_refunds payment_refunds_consistent_with_payment; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payment_refunds_consistent_with_payment AFTER INSERT OR UPDATE ON ledger.payment_refunds DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_refund_row();


--
-- Name: payment_refunds payment_refunds_lifecycle; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_refunds_lifecycle BEFORE INSERT OR DELETE OR UPDATE ON ledger.payment_refunds FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_refund();


--
-- Name: payment_refunds payment_refunds_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payment_refunds_no_truncate BEFORE TRUNCATE ON ledger.payment_refunds FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: period_closing_balances period_closing_balances_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER period_closing_balances_guard BEFORE INSERT OR DELETE OR UPDATE ON ledger.period_closing_balances FOR EACH ROW EXECUTE FUNCTION ledger.guard_closing_balance();


--
-- Name: period_closing_balances period_closing_balances_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER period_closing_balances_no_truncate BEFORE TRUNCATE ON ledger.period_closing_balances FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: processor_callbacks processor_callbacks_lifecycle; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processor_callbacks_lifecycle BEFORE INSERT OR DELETE OR UPDATE ON ledger.processor_callbacks FOR EACH ROW EXECUTE FUNCTION ledger.guard_processor_callback();


--
-- Name: processor_callbacks processor_callbacks_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processor_callbacks_no_truncate BEFORE TRUNCATE ON ledger.processor_callbacks FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: processor_integrations processor_integrations_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processor_integrations_immutable BEFORE DELETE OR UPDATE ON ledger.processor_integrations FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_party();


--
-- Name: processor_integrations processor_integrations_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processor_integrations_no_truncate BEFORE TRUNCATE ON ledger.processor_integrations FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: processors processors_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processors_immutable BEFORE DELETE OR UPDATE ON ledger.processors FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_party();


--
-- Name: processors processors_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processors_no_truncate BEFORE TRUNCATE ON ledger.processors FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: processors processors_receivable_account_kind; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processors_receivable_account_kind BEFORE INSERT ON ledger.processors FOR EACH ROW EXECUTE FUNCTION ledger.check_payment_party_account();


--
-- Name: account_balances account_balances_account_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.account_balances
    ADD CONSTRAINT account_balances_account_fk FOREIGN KEY (account_id, normal_balance, allow_negative) REFERENCES ledger.accounts(id, normal_balance, allow_negative);


--
-- Name: accounting_periods accounting_periods_closed_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounting_periods
    ADD CONSTRAINT accounting_periods_closed_by_api_key_id_fkey FOREIGN KEY (closed_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: accounting_periods accounting_periods_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounting_periods
    ADD CONSTRAINT accounting_periods_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: accounts accounts_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounts
    ADD CONSTRAINT accounts_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: accounts accounts_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.accounts
    ADD CONSTRAINT accounts_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: api_keys api_keys_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.api_keys
    ADD CONSTRAINT api_keys_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: balance_rebuilds balance_rebuilds_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.balance_rebuilds
    ADD CONSTRAINT balance_rebuilds_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: balance_rebuilds balance_rebuilds_requested_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.balance_rebuilds
    ADD CONSTRAINT balance_rebuilds_requested_by_api_key_id_fkey FOREIGN KEY (requested_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: dead_letter_replays dead_letter_replays_replayed_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.dead_letter_replays
    ADD CONSTRAINT dead_letter_replays_replayed_by_api_key_id_fkey FOREIGN KEY (replayed_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: entries entries_account_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.entries
    ADD CONSTRAINT entries_account_fk FOREIGN KEY (account_id, ledger_id, currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: entries entries_transaction_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.entries
    ADD CONSTRAINT entries_transaction_fk FOREIGN KEY (transaction_id, ledger_id, effective_at) REFERENCES ledger.ledger_transactions(id, ledger_id, effective_at);


--
-- Name: fx_conversions fx_conversions_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: fx_conversions fx_conversions_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: fx_conversions fx_conversions_source_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_source_currency_fkey FOREIGN KEY (source_currency) REFERENCES ledger.currencies(code);


--
-- Name: fx_conversions fx_conversions_source_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_source_fk FOREIGN KEY (source_account_id, ledger_id, source_currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: fx_conversions fx_conversions_target_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_target_currency_fkey FOREIGN KEY (target_currency) REFERENCES ledger.currencies(code);


--
-- Name: fx_conversions fx_conversions_target_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_target_fk FOREIGN KEY (target_account_id, ledger_id, target_currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: fx_conversions fx_conversions_transaction_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.fx_conversions
    ADD CONSTRAINT fx_conversions_transaction_fk FOREIGN KEY (transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: holds holds_authorization_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_authorization_fk FOREIGN KEY (authorization_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: holds holds_capture_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_capture_fk FOREIGN KEY (capture_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: holds holds_closed_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_closed_by_api_key_id_fkey FOREIGN KEY (closed_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: holds holds_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: holds holds_destination_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_destination_fk FOREIGN KEY (destination_account_id, ledger_id, currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: holds holds_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: holds holds_source_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.holds
    ADD CONSTRAINT holds_source_fk FOREIGN KEY (source_account_id, ledger_id, currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: idempotency_keys idempotency_keys_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.idempotency_keys
    ADD CONSTRAINT idempotency_keys_api_key_id_fkey FOREIGN KEY (api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: idempotency_keys idempotency_keys_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.idempotency_keys
    ADD CONSTRAINT idempotency_keys_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: idempotency_keys idempotency_keys_transaction_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.idempotency_keys
    ADD CONSTRAINT idempotency_keys_transaction_id_fkey FOREIGN KEY (transaction_id) REFERENCES ledger.ledger_transactions(id);


--
-- Name: ledger_transactions ledger_transactions_adjusts_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_adjusts_fk FOREIGN KEY (adjusts_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: ledger_transactions ledger_transactions_created_by_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_created_by_fk FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: ledger_transactions ledger_transactions_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: ledger_transactions ledger_transactions_reverses_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_reverses_fk FOREIGN KEY (reverses_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: ledgers ledgers_default_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledgers
    ADD CONSTRAINT ledgers_default_currency_fkey FOREIGN KEY (default_currency) REFERENCES ledger.currencies(code);


--
-- Name: merchants merchants_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: merchants merchants_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: merchants merchants_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: merchants merchants_payable_account_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_payable_account_fk FOREIGN KEY (payable_account_id, ledger_id, currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: outbox_events outbox_events_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.outbox_events
    ADD CONSTRAINT outbox_events_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: payment_attempts payment_attempts_payment_processor_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_attempts
    ADD CONSTRAINT payment_attempts_payment_processor_fk FOREIGN KEY (payment_id, processor_id) REFERENCES ledger.payment_intents(id, processor_id);


--
-- Name: payment_attempts payment_attempts_refund_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_attempts
    ADD CONSTRAINT payment_attempts_refund_fk FOREIGN KEY (refund_id, payment_id) REFERENCES ledger.payment_refunds(id, payment_id);


--
-- Name: payment_events payment_events_attempt_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_events
    ADD CONSTRAINT payment_events_attempt_id_fkey FOREIGN KEY (attempt_id) REFERENCES ledger.payment_attempts(id);


--
-- Name: payment_events payment_events_payment_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_events
    ADD CONSTRAINT payment_events_payment_fk FOREIGN KEY (payment_id, ledger_id) REFERENCES ledger.payment_intents(id, ledger_id);


--
-- Name: payment_events payment_events_principal_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_events
    ADD CONSTRAINT payment_events_principal_api_key_id_fkey FOREIGN KEY (principal_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: payment_idempotency_keys payment_idempotency_keys_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_idempotency_keys
    ADD CONSTRAINT payment_idempotency_keys_api_key_id_fkey FOREIGN KEY (api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: payment_idempotency_keys payment_idempotency_keys_payment_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_idempotency_keys
    ADD CONSTRAINT payment_idempotency_keys_payment_fk FOREIGN KEY (payment_id) REFERENCES ledger.payment_intents(id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: payment_idempotency_keys payment_idempotency_keys_refund_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_idempotency_keys
    ADD CONSTRAINT payment_idempotency_keys_refund_fk FOREIGN KEY (refund_id, payment_id) REFERENCES ledger.payment_refunds(id, payment_id) DEFERRABLE INITIALLY DEFERRED;


--
-- Name: payment_intents payment_intents_capture_transaction_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_capture_transaction_fk FOREIGN KEY (capture_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: payment_intents payment_intents_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: payment_intents payment_intents_fee_account_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_fee_account_fk FOREIGN KEY (fee_account_id, ledger_id, currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: payment_intents payment_intents_fee_transaction_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_fee_transaction_fk FOREIGN KEY (fee_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: payment_intents payment_intents_hold_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_hold_id_fkey FOREIGN KEY (hold_id) REFERENCES ledger.holds(id);


--
-- Name: payment_intents payment_intents_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: payment_intents payment_intents_merchant_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_merchant_fk FOREIGN KEY (merchant_id, ledger_id, currency) REFERENCES ledger.merchants(id, ledger_id, currency);


--
-- Name: payment_intents payment_intents_processor_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_processor_fk FOREIGN KEY (processor_id, ledger_id, currency) REFERENCES ledger.processors(id, ledger_id, currency);


--
-- Name: payment_intents payment_intents_wallet_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_intents
    ADD CONSTRAINT payment_intents_wallet_fk FOREIGN KEY (wallet_account_id, ledger_id, currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: payment_refunds payment_refunds_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_refunds
    ADD CONSTRAINT payment_refunds_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: payment_refunds payment_refunds_payment_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_refunds
    ADD CONSTRAINT payment_refunds_payment_fk FOREIGN KEY (payment_id, ledger_id) REFERENCES ledger.payment_intents(id, ledger_id);


--
-- Name: payment_refunds payment_refunds_transaction_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payment_refunds
    ADD CONSTRAINT payment_refunds_transaction_fk FOREIGN KEY (refund_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: period_closing_balances period_closing_balances_account_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.period_closing_balances
    ADD CONSTRAINT period_closing_balances_account_id_fkey FOREIGN KEY (account_id) REFERENCES ledger.accounts(id);


--
-- Name: period_closing_balances period_closing_balances_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.period_closing_balances
    ADD CONSTRAINT period_closing_balances_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: period_closing_balances period_closing_balances_period_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.period_closing_balances
    ADD CONSTRAINT period_closing_balances_period_id_fkey FOREIGN KEY (period_id) REFERENCES ledger.accounting_periods(id);


--
-- Name: processor_callbacks processor_callbacks_attempt_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_callbacks
    ADD CONSTRAINT processor_callbacks_attempt_id_fkey FOREIGN KEY (attempt_id) REFERENCES ledger.payment_attempts(id);


--
-- Name: processor_callbacks processor_callbacks_integration_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_callbacks
    ADD CONSTRAINT processor_callbacks_integration_fk FOREIGN KEY (integration_id, processor_code) REFERENCES ledger.processor_integrations(id, code);


--
-- Name: processor_callbacks processor_callbacks_payment_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_callbacks
    ADD CONSTRAINT processor_callbacks_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES ledger.payment_intents(id);


--
-- Name: processor_callbacks processor_callbacks_processor_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_callbacks
    ADD CONSTRAINT processor_callbacks_processor_id_fkey FOREIGN KEY (processor_id) REFERENCES ledger.processors(id);


--
-- Name: processor_integrations processor_integrations_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_integrations
    ADD CONSTRAINT processor_integrations_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: processors processors_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: processors processors_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: processors processors_integration_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_integration_fk FOREIGN KEY (integration_id, code) REFERENCES ledger.processor_integrations(id, code);


--
-- Name: processors processors_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: processors processors_receivable_account_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processors
    ADD CONSTRAINT processors_receivable_account_fk FOREIGN KEY (receivable_account_id, ledger_id, currency) REFERENCES ledger.accounts(id, ledger_id, currency);


--
-- Name: projection_rebuilds projection_rebuilds_projection_name_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.projection_rebuilds
    ADD CONSTRAINT projection_rebuilds_projection_name_fkey FOREIGN KEY (projection_name) REFERENCES ledger.projection_state(projection_name);


--
-- Name: projection_rebuilds projection_rebuilds_requested_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.projection_rebuilds
    ADD CONSTRAINT projection_rebuilds_requested_by_api_key_id_fkey FOREIGN KEY (requested_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: verification_runs verification_runs_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.verification_runs
    ADD CONSTRAINT verification_runs_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: verification_runs verification_runs_requested_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.verification_runs
    ADD CONSTRAINT verification_runs_requested_by_api_key_id_fkey FOREIGN KEY (requested_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: SCHEMA ledger; Type: ACL; Schema: -; Owner: ledgerline_owner
--

GRANT USAGE ON SCHEMA ledger TO ledgerline_app;


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: pg_database_owner
--

REVOKE USAGE ON SCHEMA public FROM PUBLIC;


--
-- Name: FUNCTION archive_hold_authorization(p_transaction_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.archive_hold_authorization(p_transaction_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.archive_hold_authorization(p_transaction_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_fence_attempt(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_fence_attempt() FROM PUBLIC;


--
-- Name: FUNCTION check_fx_conversion(p_transaction_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_fx_conversion(p_transaction_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_fx_conversion(p_transaction_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_fx_conversion_record_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_fx_conversion_record_row() FROM PUBLIC;


--
-- Name: FUNCTION check_fx_conversion_transaction_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_fx_conversion_transaction_row() FROM PUBLIC;


--
-- Name: FUNCTION check_hold(p_hold_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_hold(p_hold_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_hold(p_hold_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_hold_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_hold_row() FROM PUBLIC;


--
-- Name: FUNCTION check_hold_transaction(p_transaction_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_hold_transaction(p_transaction_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_hold_transaction(p_transaction_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_hold_transaction_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_hold_transaction_row() FROM PUBLIC;


--
-- Name: FUNCTION check_idempotency_key_completed(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_idempotency_key_completed() FROM PUBLIC;


--
-- Name: FUNCTION check_linked_transaction_entry(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_linked_transaction_entry() FROM PUBLIC;


--
-- Name: FUNCTION check_managed_hold_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_managed_hold_row() FROM PUBLIC;


--
-- Name: FUNCTION check_payment(p_payment_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payment(p_payment_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_payment(p_payment_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_payment_entry(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payment_entry() FROM PUBLIC;


--
-- Name: FUNCTION check_payment_party_account(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payment_party_account() FROM PUBLIC;


--
-- Name: FUNCTION check_payment_refund_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payment_refund_row() FROM PUBLIC;


--
-- Name: FUNCTION check_payment_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payment_row() FROM PUBLIC;


--
-- Name: FUNCTION check_payment_transaction(p_transaction_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payment_transaction(p_transaction_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_payment_transaction(p_transaction_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_payment_transaction_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payment_transaction_row() FROM PUBLIC;


--
-- Name: FUNCTION check_reversal(p_reversal_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_reversal(p_reversal_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_reversal(p_reversal_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_reversal_on_insert(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_reversal_on_insert() FROM PUBLIC;


--
-- Name: FUNCTION check_transaction_balanced(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_transaction_balanced() FROM PUBLIC;


--
-- Name: FUNCTION check_transaction_has_entries(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_transaction_has_entries() FROM PUBLIC;


--
-- Name: FUNCTION guard_account_system_role(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_account_system_role() FROM PUBLIC;


--
-- Name: FUNCTION guard_balance_rebuild(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_balance_rebuild() FROM PUBLIC;


--
-- Name: FUNCTION guard_closing_balance(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_closing_balance() FROM PUBLIC;


--
-- Name: FUNCTION guard_consumer_position(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_consumer_position() FROM PUBLIC;


--
-- Name: FUNCTION guard_entry_immutability(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_entry_immutability() FROM PUBLIC;


--
-- Name: FUNCTION guard_fx_conversion(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_fx_conversion() FROM PUBLIC;


--
-- Name: FUNCTION guard_hold_lifecycle(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_hold_lifecycle() FROM PUBLIC;


--
-- Name: FUNCTION guard_idempotency_key_immutability(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_idempotency_key_immutability() FROM PUBLIC;


--
-- Name: FUNCTION guard_outbox_event(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_outbox_event() FROM PUBLIC;


--
-- Name: FUNCTION guard_payment_attempt(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payment_attempt() FROM PUBLIC;


--
-- Name: FUNCTION guard_payment_event(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payment_event() FROM PUBLIC;


--
-- Name: FUNCTION guard_payment_idempotency_key(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payment_idempotency_key() FROM PUBLIC;


--
-- Name: FUNCTION guard_payment_intent(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payment_intent() FROM PUBLIC;


--
-- Name: FUNCTION guard_payment_party(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payment_party() FROM PUBLIC;


--
-- Name: FUNCTION guard_payment_refund(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payment_refund() FROM PUBLIC;


--
-- Name: FUNCTION guard_period_insert(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_period_insert() FROM PUBLIC;


--
-- Name: FUNCTION guard_period_update(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_period_update() FROM PUBLIC;


--
-- Name: FUNCTION guard_processor_callback(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_processor_callback() FROM PUBLIC;


--
-- Name: FUNCTION guard_transaction_immutability(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_transaction_immutability() FROM PUBLIC;


--
-- Name: FUNCTION lock_period_administration(p_ledger_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.lock_period_administration(p_ledger_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.lock_period_administration(p_ledger_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION lock_period_gate(p_period_id uuid, p_exclusive boolean); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.lock_period_gate(p_period_id uuid, p_exclusive boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.lock_period_gate(p_period_id uuid, p_exclusive boolean) TO ledgerline_app;


--
-- Name: FUNCTION payment_transition_allowed(p_method text, p_from text, p_to text); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.payment_transition_allowed(p_method text, p_from text, p_to text) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.payment_transition_allowed(p_method text, p_from text, p_to text) TO ledgerline_app;


--
-- Name: FUNCTION reject_change(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.reject_change() FROM PUBLIC;


--
-- Name: FUNCTION reject_truncate(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.reject_truncate() FROM PUBLIC;


--
-- Name: FUNCTION require_open_period(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.require_open_period() FROM PUBLIC;


--
-- Name: FUNCTION require_outbox_event(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.require_outbox_event() FROM PUBLIC;


--
-- Name: FUNCTION require_outbox_source(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.require_outbox_source() FROM PUBLIC;


--
-- Name: TABLE account_balances; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.account_balances TO ledgerline_app;


--
-- Name: COLUMN account_balances.posted_debits; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(posted_debits) ON TABLE ledger.account_balances TO ledgerline_app;


--
-- Name: COLUMN account_balances.posted_credits; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(posted_credits) ON TABLE ledger.account_balances TO ledgerline_app;


--
-- Name: COLUMN account_balances.pending_debits; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(pending_debits) ON TABLE ledger.account_balances TO ledgerline_app;


--
-- Name: COLUMN account_balances.pending_credits; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(pending_credits) ON TABLE ledger.account_balances TO ledgerline_app;


--
-- Name: COLUMN account_balances.version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(version) ON TABLE ledger.account_balances TO ledgerline_app;


--
-- Name: COLUMN account_balances.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.account_balances TO ledgerline_app;


--
-- Name: TABLE accounting_periods; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.accounting_periods TO ledgerline_app;


--
-- Name: COLUMN accounting_periods.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.accounting_periods TO ledgerline_app;


--
-- Name: COLUMN accounting_periods.closed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(closed_at) ON TABLE ledger.accounting_periods TO ledgerline_app;


--
-- Name: COLUMN accounting_periods.closed_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(closed_by_api_key_id) ON TABLE ledger.accounting_periods TO ledgerline_app;


--
-- Name: TABLE accounts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.accounts TO ledgerline_app;


--
-- Name: TABLE api_keys; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.api_keys TO ledgerline_app;


--
-- Name: TABLE balance_rebuilds; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.balance_rebuilds TO ledgerline_app;


--
-- Name: TABLE consumed_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.consumed_events TO ledgerline_app;


--
-- Name: TABLE consumer_positions; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.consumer_positions TO ledgerline_app;


--
-- Name: COLUMN consumer_positions.last_version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(last_version) ON TABLE ledger.consumer_positions TO ledgerline_app;


--
-- Name: COLUMN consumer_positions.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.consumer_positions TO ledgerline_app;


--
-- Name: TABLE currencies; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.currencies TO ledgerline_app;


--
-- Name: TABLE dead_letter_replays; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.dead_letter_replays TO ledgerline_app;


--
-- Name: TABLE entries; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.entries TO ledgerline_app;


--
-- Name: TABLE flyway_schema_history; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.flyway_schema_history TO ledgerline_app;


--
-- Name: TABLE fx_conversions; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.fx_conversions TO ledgerline_app;


--
-- Name: TABLE holds; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.holds TO ledgerline_app;


--
-- Name: COLUMN holds.state; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(state) ON TABLE ledger.holds TO ledgerline_app;


--
-- Name: COLUMN holds.captured_amount_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(captured_amount_minor) ON TABLE ledger.holds TO ledgerline_app;


--
-- Name: COLUMN holds.capture_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(capture_transaction_id) ON TABLE ledger.holds TO ledgerline_app;


--
-- Name: COLUMN holds.closed_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(closed_by_api_key_id) ON TABLE ledger.holds TO ledgerline_app;


--
-- Name: COLUMN holds.closed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(closed_at) ON TABLE ledger.holds TO ledgerline_app;


--
-- Name: TABLE idempotency_keys; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN idempotency_keys.transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(transaction_id) ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN idempotency_keys.response_status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(response_status) ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN idempotency_keys.response_body; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(response_body) ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN idempotency_keys.completed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(completed_at) ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN idempotency_keys.resource_type; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resource_type) ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN idempotency_keys.resource_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resource_id) ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN idempotency_keys.response_location; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(response_location) ON TABLE ledger.idempotency_keys TO ledgerline_app;


--
-- Name: TABLE ledger_transactions; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.ledger_transactions TO ledgerline_app;


--
-- Name: SEQUENCE ledger_transactions_booking_seq_seq; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,USAGE ON SEQUENCE ledger.ledger_transactions_booking_seq_seq TO ledgerline_app;


--
-- Name: TABLE ledgers; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.ledgers TO ledgerline_app;


--
-- Name: TABLE merchant_activity; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,DELETE ON TABLE ledger.merchant_activity TO ledgerline_app;


--
-- Name: TABLE merchants; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.merchants TO ledgerline_app;


--
-- Name: TABLE outbox_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.outbox_events TO ledgerline_app;


--
-- Name: COLUMN outbox_events.published_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(published_at) ON TABLE ledger.outbox_events TO ledgerline_app;


--
-- Name: COLUMN outbox_events.publish_attempts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(publish_attempts) ON TABLE ledger.outbox_events TO ledgerline_app;


--
-- Name: COLUMN outbox_events.last_error; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(last_error) ON TABLE ledger.outbox_events TO ledgerline_app;


--
-- Name: SEQUENCE outbox_events_seq_seq; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,USAGE ON SEQUENCE ledger.outbox_events_seq_seq TO ledgerline_app;


--
-- Name: TABLE parked_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,DELETE ON TABLE ledger.parked_events TO ledgerline_app;


--
-- Name: TABLE payment_attempts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payment_attempts TO ledgerline_app;


--
-- Name: COLUMN payment_attempts.completed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(completed_at) ON TABLE ledger.payment_attempts TO ledgerline_app;


--
-- Name: COLUMN payment_attempts.outcome; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(outcome) ON TABLE ledger.payment_attempts TO ledgerline_app;


--
-- Name: COLUMN payment_attempts.http_status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(http_status) ON TABLE ledger.payment_attempts TO ledgerline_app;


--
-- Name: COLUMN payment_attempts.error_class; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(error_class) ON TABLE ledger.payment_attempts TO ledgerline_app;


--
-- Name: COLUMN payment_attempts.latency_ms; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(latency_ms) ON TABLE ledger.payment_attempts TO ledgerline_app;


--
-- Name: TABLE payment_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payment_events TO ledgerline_app;


--
-- Name: TABLE payment_idempotency_keys; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payment_idempotency_keys TO ledgerline_app;


--
-- Name: TABLE payment_intents; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.hold_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(hold_id) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.processor_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(processor_id) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.processor_reference; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(processor_reference) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.failure_code; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(failure_code) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.captured_amount_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(captured_amount_minor) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.fee_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(fee_minor) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.fee_account_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(fee_account_id) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.capture_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(capture_transaction_id) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.fee_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(fee_transaction_id) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.next_resolution_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(next_resolution_at) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(version) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.fence_state; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(fence_state) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: COLUMN payment_intents.authorization_expires_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(authorization_expires_at) ON TABLE ledger.payment_intents TO ledgerline_app;


--
-- Name: TABLE payment_refunds; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payment_refunds TO ledgerline_app;


--
-- Name: COLUMN payment_refunds.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.payment_refunds TO ledgerline_app;


--
-- Name: COLUMN payment_refunds.refund_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(refund_transaction_id) ON TABLE ledger.payment_refunds TO ledgerline_app;


--
-- Name: COLUMN payment_refunds.next_resolution_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(next_resolution_at) ON TABLE ledger.payment_refunds TO ledgerline_app;


--
-- Name: COLUMN payment_refunds.completed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(completed_at) ON TABLE ledger.payment_refunds TO ledgerline_app;


--
-- Name: COLUMN payment_refunds.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.payment_refunds TO ledgerline_app;


--
-- Name: TABLE period_closing_balances; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.period_closing_balances TO ledgerline_app;


--
-- Name: TABLE processor_callbacks; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.processor_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(processor_id) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.payment_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(payment_id) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.attempt_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(attempt_id) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.processing_attempts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(processing_attempts) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.next_retry_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(next_retry_at) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.processed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(processed_at) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: COLUMN processor_callbacks.note; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(note) ON TABLE ledger.processor_callbacks TO ledgerline_app;


--
-- Name: TABLE processor_integrations; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.processor_integrations TO ledgerline_app;


--
-- Name: TABLE processors; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.processors TO ledgerline_app;


--
-- Name: TABLE projection_rebuilds; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.projection_rebuilds TO ledgerline_app;


--
-- Name: COLUMN projection_rebuilds.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.projection_rebuilds TO ledgerline_app;


--
-- Name: COLUMN projection_rebuilds.finished_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(finished_at) ON TABLE ledger.projection_rebuilds TO ledgerline_app;


--
-- Name: TABLE projection_state; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.projection_state TO ledgerline_app;


--
-- Name: COLUMN projection_state.active_version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(active_version) ON TABLE ledger.projection_state TO ledgerline_app;


--
-- Name: COLUMN projection_state.building_version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(building_version) ON TABLE ledger.projection_state TO ledgerline_app;


--
-- Name: COLUMN projection_state.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.projection_state TO ledgerline_app;


--
-- Name: TABLE schema_info; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.schema_info TO ledgerline_app;


--
-- Name: TABLE verification_runs; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.verification_runs TO ledgerline_app;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: ledger; Owner: ledgerline_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE ledgerline_owner IN SCHEMA ledger GRANT SELECT,USAGE ON SEQUENCES TO ledgerline_app;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: ledger; Owner: ledgerline_owner
--

ALTER DEFAULT PRIVILEGES FOR ROLE ledgerline_owner IN SCHEMA ledger GRANT SELECT,INSERT ON TABLES TO ledgerline_app;


--
-- PostgreSQL database dump complete
--

\unrestrict klvJBwBOwVgiEYbP13KjkiC1WvJiCvZrnWcACBCOUzJMrb0WfiwsnLDnXXzLrSj

