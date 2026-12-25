--
-- PostgreSQL database dump
--

\restrict ERnDM2DEPSEjMscQbYuyXDSzeysywsG291aytlu3MUsXcoG5MQv83IISx1GPdfR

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
-- Name: batch; Type: SCHEMA; Schema: -; Owner: ledgerline_owner
--

CREATE SCHEMA batch;


ALTER SCHEMA batch OWNER TO ledgerline_owner;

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
DECLARE
    txn_kind text;
BEGIN
    SELECT kind INTO txn_kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id;
    IF txn_kind IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE', 'REFUND') THEN
        PERFORM ledger.check_payment_transaction(NEW.transaction_id);
    ELSIF txn_kind = 'SETTLEMENT' THEN
        PERFORM ledger.check_settlement_transaction(NEW.transaction_id);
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

    IF target.status <> 'POSTED' OR target.kind IN ('REVERSAL', 'SETTLEMENT')
       OR reversal.status <> 'POSTED' OR reversal.effective_at < target.effective_at THEN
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
-- Name: check_settlement_batch(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_settlement_batch(p_batch_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    b          record;
    sums       record;
    txn        record;
    receivable uuid;
    clearing   uuid;
    expense    uuid;
    mismatches bigint;
BEGIN
    SELECT * INTO b FROM ledger.settlement_batches WHERE id = p_batch_id;
    IF b.status = 'CLOSING' THEN
        RAISE EXCEPTION 'settlement batch % committed while CLOSING', b.id USING ERRCODE = 'LL143';
    END IF;
    IF b.status <> 'CLOSED' THEN
        RETURN;
    END IF;
    SELECT coalesce(sum(gross_minor), 0) AS gross, coalesce(sum(processor_fee_minor), 0) AS fee,
           count(*) AS items
    INTO sums
    FROM ledger.settlement_items WHERE batch_id = b.id;
    IF sums.gross <> b.gross_minor OR sums.fee <> b.fee_minor OR sums.items <> b.item_count THEN
        RAISE EXCEPTION 'settlement batch %: totals (%, %, %) differ from its items (%, %, %)', b.id,
            b.gross_minor, b.fee_minor, b.item_count, sums.gross, sums.fee, sums.items
            USING ERRCODE = 'LL143';
    END IF;
    IF b.settlement_transaction_id IS NULL THEN
        RETURN;
    END IF;
    SELECT status, kind, ledger_id INTO txn
    FROM ledger.ledger_transactions WHERE id = b.settlement_transaction_id;
    IF txn.status <> 'POSTED' OR txn.kind <> 'SETTLEMENT' OR txn.ledger_id <> b.ledger_id THEN
        RAISE EXCEPTION 'settlement batch %: transaction % is not a POSTED SETTLEMENT of its ledger',
            b.id, b.settlement_transaction_id USING ERRCODE = 'LL143';
    END IF;
    SELECT receivable_account_id INTO receivable FROM ledger.processors WHERE id = b.processor_id;
    SELECT id INTO clearing FROM ledger.accounts
    WHERE ledger_id = b.ledger_id AND currency = b.currency AND system_role = 'SETTLEMENT_CLEARING';
    SELECT id INTO expense FROM ledger.accounts
    WHERE ledger_id = b.ledger_id AND currency = b.currency AND system_role = 'PROCESSOR_FEE_EXPENSE';
    WITH expected AS (
        SELECT receivable AS account_id,
               CASE WHEN b.gross_minor > 0 THEN 'CREDIT' ELSE 'DEBIT' END AS direction,
               abs(b.gross_minor) AS amount_minor
        WHERE b.gross_minor <> 0
        UNION ALL
        SELECT clearing, CASE WHEN b.net_minor > 0 THEN 'DEBIT' ELSE 'CREDIT' END, abs(b.net_minor)
        WHERE b.net_minor <> 0
        UNION ALL
        SELECT expense, 'DEBIT', b.fee_minor
        WHERE b.fee_minor <> 0),
    actual AS (
        SELECT account_id, direction, amount_minor
        FROM ledger.entries
        WHERE transaction_id = b.settlement_transaction_id AND status = 'POSTED'
          AND currency = b.currency)
    SELECT count(*) INTO mismatches
    FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
    IF mismatches > 0 OR clearing IS NULL OR (b.fee_minor <> 0 AND expense IS NULL)
       OR (SELECT count(*) FROM ledger.entries WHERE transaction_id = b.settlement_transaction_id)
          <> (SELECT count(*) FROM ledger.entries WHERE transaction_id = b.settlement_transaction_id
                AND status = 'POSTED' AND currency = b.currency) THEN
        RAISE EXCEPTION 'settlement batch %: transaction % does not move its totals (% differences)',
            b.id, b.settlement_transaction_id, mismatches USING ERRCODE = 'LL143';
    END IF;
END;
$$;


ALTER FUNCTION ledger.check_settlement_batch(p_batch_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_settlement_batch_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_settlement_batch_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_settlement_batch(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_settlement_batch_row() OWNER TO ledgerline_owner;

--
-- Name: check_settlement_item(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_settlement_item() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    b   record;
    src record;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'settlement items are immutable; % rejected', TG_OP USING ERRCODE = 'LL142';
    END IF;
    SELECT id, status, integration_id, ledger_id, processor_id, currency INTO b
    FROM ledger.settlement_batches WHERE id = NEW.batch_id FOR SHARE;
    IF b.status <> 'OPEN' THEN
        RAISE EXCEPTION 'settlement batch % is %; items enter only OPEN batches', b.id, b.status
            USING ERRCODE = 'LL142';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM ledger.settlement_terms t
                   WHERE t.integration_id = b.integration_id AND t.currency = b.currency) THEN
        RAISE EXCEPTION 'integration % has no settlement terms for %', b.integration_id, b.currency
            USING ERRCODE = 'LL142';
    END IF;
    IF NEW.kind = 'CAPTURE' THEN
        SELECT p.method, p.processor_id, p.ledger_id, p.currency, p.captured_amount_minor AS amount,
               p.capture_transaction_id AS transaction_id, t.effective_at, t.status AS txn_status
        INTO src
        FROM ledger.payment_intents p
        JOIN ledger.ledger_transactions t ON t.id = p.capture_transaction_id
        WHERE p.id = NEW.payment_id;
    ELSE
        SELECT p.method, p.processor_id, p.ledger_id, p.currency, r.amount_minor AS amount,
               r.refund_transaction_id AS transaction_id, t.effective_at, t.status AS txn_status
        INTO src
        FROM ledger.payment_refunds r
        JOIN ledger.payment_intents p ON p.id = r.payment_id
        JOIN ledger.ledger_transactions t ON t.id = r.refund_transaction_id
        WHERE r.id = NEW.refund_id AND r.status = 'SUCCEEDED';
    END IF;
    IF src.transaction_id IS NULL OR src.method <> 'CARD' OR src.txn_status <> 'POSTED'
       OR src.transaction_id <> NEW.source_transaction_id
       OR src.processor_id <> b.processor_id OR src.ledger_id <> b.ledger_id
       OR src.currency <> b.currency
       OR NEW.gross_minor <> (CASE NEW.kind WHEN 'CAPTURE' THEN src.amount ELSE -src.amount END)
       OR NEW.captured_or_refunded_at <> src.effective_at THEN
        RAISE EXCEPTION 'settlement item %: transaction % is not a settleable % of batch %',
            NEW.id, NEW.source_transaction_id, NEW.kind, b.id USING ERRCODE = 'LL142';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.check_settlement_item() OWNER TO ledgerline_owner;

--
-- Name: check_settlement_transaction(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_settlement_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    batch_id uuid;
BEGIN
    SELECT id INTO batch_id FROM ledger.settlement_batches
    WHERE settlement_transaction_id = p_transaction_id AND status = 'CLOSED';
    IF batch_id IS NULL THEN
        RAISE EXCEPTION 'SETTLEMENT transaction % has no closed batch recording it', p_transaction_id
            USING ERRCODE = 'LL144';
    END IF;
    PERFORM ledger.check_settlement_batch(batch_id);
END;
$$;


ALTER FUNCTION ledger.check_settlement_transaction(p_transaction_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_settlement_transaction_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_settlement_transaction_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_settlement_transaction(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_settlement_transaction_row() OWNER TO ledgerline_owner;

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
-- Name: guard_settlement_batch(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_settlement_batch() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    identity text[] := ARRAY['id', 'integration_id', 'ledger_id', 'processor_id', 'currency',
                             'settlement_date', 'created_at'];
    keep     text[] := ARRAY['status', 'gross_minor', 'fee_minor', 'net_minor', 'item_count',
                             'settlement_transaction_id', 'closed_by_api_key_id', 'closed_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'settlement batches are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL141';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'OPEN' THEN
            RAISE EXCEPTION 'a settlement batch is created OPEN' USING ERRCODE = 'LL141';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM ledger.processors p
                       WHERE p.id = NEW.processor_id AND p.integration_id = NEW.integration_id) THEN
            RAISE EXCEPTION 'processor % does not belong to integration %', NEW.processor_id,
                NEW.integration_id USING ERRCODE = 'LL141';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status = 'CLOSED' THEN
        RAISE EXCEPTION 'settlement batch % is closed and immutable', OLD.id USING ERRCODE = 'LL141';
    END IF;
    IF (to_jsonb(NEW) - keep) IS DISTINCT FROM (to_jsonb(OLD) - keep) THEN
        RAISE EXCEPTION 'settlement batch %: identity columns are immutable', OLD.id
            USING ERRCODE = 'LL141';
    END IF;
    IF NOT ((OLD.status = 'OPEN' AND NEW.status = 'CLOSING')
            OR (OLD.status = 'CLOSING' AND NEW.status = 'CLOSED')) THEN
        RAISE EXCEPTION 'settlement batch %: % -> % is not a legal transition', OLD.id, OLD.status,
            NEW.status USING ERRCODE = 'LL141';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_settlement_batch() OWNER TO ledgerline_owner;

--
-- Name: guard_settlement_reference(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_settlement_reference() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    mutable text[];
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF TG_TABLE_NAME = 'business_calendars'
           AND NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = NEW.time_zone) THEN
            RAISE EXCEPTION 'unknown time zone %', NEW.time_zone USING ERRCODE = 'LL140';
        END IF;
        RETURN NEW;
    END IF;
    IF TG_OP = 'DELETE' THEN
        IF TG_TABLE_NAME = 'calendar_holidays' THEN
            RETURN OLD;
        END IF;
        RAISE EXCEPTION '% rows are retained; delete rejected', TG_TABLE_NAME USING ERRCODE = 'LL140';
    END IF;
    mutable := CASE TG_TABLE_NAME
        WHEN 'settlement_terms' THEN ARRAY['calendar_code', 'cutoff_local_time',
            'settlement_lag_business_days', 'updated_by_api_key_id', 'updated_at']
        WHEN 'processor_fee_schedules' THEN ARRAY['fee_bps', 'fee_fixed_minor', 'refund_fee_policy',
            'updated_by_api_key_id', 'updated_at']
        ELSE ARRAY[]::text[]
    END;
    IF (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION '% row: only % may change', TG_TABLE_NAME, mutable USING ERRCODE = 'LL140';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_settlement_reference() OWNER TO ledgerline_owner;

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
-- Name: guard_webhook_attempt(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_webhook_attempt() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    outcome_columns text[] := ARRAY['finished_at', 'http_status', 'latency_ms', 'error_class',
                                    'response_excerpt'];
BEGIN
    IF OLD.finished_at IS NULL AND NEW.finished_at IS NOT NULL
       AND (to_jsonb(NEW) - outcome_columns) = (to_jsonb(OLD) - outcome_columns) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'webhook delivery attempt % is finished once and otherwise append-only', OLD.id
        USING ERRCODE = 'LL130';
END;
$$;


ALTER FUNCTION ledger.guard_webhook_attempt() OWNER TO ledgerline_owner;

--
-- Name: guard_webhook_delivery(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_webhook_delivery() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.id <> OLD.id OR NEW.endpoint_id <> OLD.endpoint_id OR NEW.event_id <> OLD.event_id
       OR NEW.event_type <> OLD.event_type OR NEW.payload <> OLD.payload
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'webhook delivery % identity and payload are immutable', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.attempt_count < OLD.attempt_count OR NEW.redeliveries < OLD.redeliveries THEN
        RAISE EXCEPTION 'webhook delivery % counters cannot decrease', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.status <> OLD.status OR NEW.status = 'DELIVERING' THEN
        IF NOT ledger.webhook_delivery_transition_allowed(OLD.status, NEW.status) THEN
            RAISE EXCEPTION 'webhook delivery % cannot move from % to %', OLD.id, OLD.status,
                NEW.status USING ERRCODE = 'LL129';
        END IF;
    END IF;
    IF NEW.status = 'DELIVERING'
       AND (NEW.attempt_count <> OLD.attempt_count + 1
            OR NEW.cycle_attempts <> OLD.cycle_attempts + 1
            OR NEW.redeliveries <> OLD.redeliveries
            OR NEW.lease_id = OLD.lease_id) THEN
        RAISE EXCEPTION 'webhook delivery % must start a new attempt under a new lease', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.status = 'DELIVERING' AND NEW.cycle_attempts > OLD.max_attempts THEN
        RAISE EXCEPTION 'webhook delivery % has used all % attempts of its cycle', OLD.id,
            OLD.max_attempts USING ERRCODE = 'LL132';
    END IF;
    IF OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING'
       AND (NEW.redeliveries <> OLD.redeliveries + 1 OR NEW.cycle_attempts <> 0) THEN
        RAISE EXCEPTION 'webhook delivery % is redelivered only with a new attempt cycle', OLD.id
            USING ERRCODE = 'LL129';
    END IF;
    IF NEW.max_attempts <> OLD.max_attempts
       AND NOT (OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING') THEN
        RAISE EXCEPTION 'webhook delivery % attempt cap changes only with a redelivery', OLD.id
            USING ERRCODE = 'LL132';
    END IF;
    IF NEW.status <> 'DELIVERING'
       AND (NEW.attempt_count <> OLD.attempt_count
            OR (NEW.redeliveries <> OLD.redeliveries
                AND NOT (OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING'))
            OR (NEW.cycle_attempts <> OLD.cycle_attempts
                AND NOT (OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING'))) THEN
        RAISE EXCEPTION 'webhook delivery % counters change only with an attempt or a redelivery',
            OLD.id USING ERRCODE = 'LL129';
    END IF;
    IF OLD.status = NEW.status AND OLD.status IN ('SUCCEEDED', 'FAILED', 'CANCELED')
       AND to_jsonb(NEW) <> to_jsonb(OLD) THEN
        RAISE EXCEPTION 'webhook delivery % is complete', OLD.id USING ERRCODE = 'LL129';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_webhook_delivery() OWNER TO ledgerline_owner;

--
-- Name: guard_webhook_endpoint(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_webhook_endpoint() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.id <> OLD.id OR NEW.ledger_id <> OLD.ledger_id OR NEW.merchant_id <> OLD.merchant_id
       OR NEW.created_by_api_key_id <> OLD.created_by_api_key_id
       OR NEW.created_at <> OLD.created_at THEN
        RAISE EXCEPTION 'webhook endpoint % identity is immutable', OLD.id USING ERRCODE = 'LL127';
    END IF;
    IF NEW.updated_at < OLD.updated_at THEN
        RAISE EXCEPTION 'webhook endpoint % update time moved backwards', OLD.id
            USING ERRCODE = 'LL127';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_webhook_endpoint() OWNER TO ledgerline_owner;

--
-- Name: guard_webhook_idempotency_key(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_webhook_idempotency_key() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    completion_columns text[] := ARRAY['resource_id', 'response_status', 'response_body',
                                       'response_location', 'completed_at'];
BEGIN
    IF OLD.completed_at IS NULL AND NEW.completed_at IS NOT NULL
       AND (to_jsonb(NEW) - completion_columns) = (to_jsonb(OLD) - completion_columns) THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'webhook idempotency key % is completed once and otherwise immutable',
        OLD.idempotency_key USING ERRCODE = 'LL131';
END;
$$;


ALTER FUNCTION ledger.guard_webhook_idempotency_key() OWNER TO ledgerline_owner;

--
-- Name: guard_webhook_secret(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_webhook_secret() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF (to_jsonb(NEW) - ARRAY['status', 'retires_at'])
       <> (to_jsonb(OLD) - ARRAY['status', 'retires_at']) THEN
        RAISE EXCEPTION 'webhook secret % is immutable except for its status', OLD.id
            USING ERRCODE = 'LL128';
    END IF;
    IF NOT ((OLD.status = 'ACTIVE' AND NEW.status = 'RETIRING')
            OR (OLD.status = 'RETIRING' AND NEW.status = 'RETIRED'
                AND NEW.retires_at = OLD.retires_at)
            OR (OLD.status = NEW.status AND NEW.retires_at IS NOT DISTINCT FROM OLD.retires_at)) THEN
        RAISE EXCEPTION 'webhook secret % cannot move from % to %', OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL128';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_webhook_secret() OWNER TO ledgerline_owner;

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
        WHEN 'settlement_batches' THEN EXISTS (
            SELECT 1 FROM ledger.settlement_batches s
            WHERE s.id = NEW.source_id AND s.id = NEW.aggregate_id
              AND s.ledger_id = NEW.ledger_id AND s.status = 'CLOSED')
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

--
-- Name: webhook_delivery_transition_allowed(text, text); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.webhook_delivery_transition_allowed(from_status text, to_status text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    AS $$
SELECT (from_status, to_status) IN (
    ('PENDING', 'DELIVERING'), ('PENDING', 'CANCELED'),
    ('DELIVERING', 'DELIVERING'), ('DELIVERING', 'SUCCEEDED'), ('DELIVERING', 'PENDING'),
    ('DELIVERING', 'FAILED'), ('DELIVERING', 'CANCELED'),
    ('FAILED', 'PENDING'), ('CANCELED', 'PENDING'))
$$;


ALTER FUNCTION ledger.webhook_delivery_transition_allowed(from_status text, to_status text) OWNER TO ledgerline_owner;

--
-- Name: webhook_event_types(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.webhook_event_types() RETURNS text[]
    LANGUAGE sql IMMUTABLE
    AS $$
SELECT ARRAY['payment.authorized', 'payment.captured', 'payment.canceled', 'payment.declined',
             'payment.failed', 'payment.expired', 'payment.refunded',
             'payment.partially_refunded', 'refund.succeeded', 'refund.failed', 'webhook.ping']
$$;


ALTER FUNCTION ledger.webhook_event_types() OWNER TO ledgerline_owner;

SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: batch_job_execution; Type: TABLE; Schema: batch; Owner: ledgerline_owner
--

CREATE TABLE batch.batch_job_execution (
    job_execution_id bigint NOT NULL,
    version bigint,
    job_instance_id bigint NOT NULL,
    create_time timestamp without time zone NOT NULL,
    start_time timestamp without time zone,
    end_time timestamp without time zone,
    status character varying(10),
    exit_code character varying(2500),
    exit_message character varying(2500),
    last_updated timestamp without time zone
);


ALTER TABLE batch.batch_job_execution OWNER TO ledgerline_owner;

--
-- Name: batch_job_execution_context; Type: TABLE; Schema: batch; Owner: ledgerline_owner
--

CREATE TABLE batch.batch_job_execution_context (
    job_execution_id bigint NOT NULL,
    short_context character varying(2500) NOT NULL,
    serialized_context text
);


ALTER TABLE batch.batch_job_execution_context OWNER TO ledgerline_owner;

--
-- Name: batch_job_execution_params; Type: TABLE; Schema: batch; Owner: ledgerline_owner
--

CREATE TABLE batch.batch_job_execution_params (
    job_execution_id bigint NOT NULL,
    parameter_name character varying(100) NOT NULL,
    parameter_type character varying(100) NOT NULL,
    parameter_value character varying(2500),
    identifying character(1) NOT NULL
);


ALTER TABLE batch.batch_job_execution_params OWNER TO ledgerline_owner;

--
-- Name: batch_job_execution_seq; Type: SEQUENCE; Schema: batch; Owner: ledgerline_owner
--

CREATE SEQUENCE batch.batch_job_execution_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE batch.batch_job_execution_seq OWNER TO ledgerline_owner;

--
-- Name: batch_job_instance; Type: TABLE; Schema: batch; Owner: ledgerline_owner
--

CREATE TABLE batch.batch_job_instance (
    job_instance_id bigint NOT NULL,
    version bigint,
    job_name character varying(100) NOT NULL,
    job_key character varying(32) NOT NULL
);


ALTER TABLE batch.batch_job_instance OWNER TO ledgerline_owner;

--
-- Name: batch_job_instance_seq; Type: SEQUENCE; Schema: batch; Owner: ledgerline_owner
--

CREATE SEQUENCE batch.batch_job_instance_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE batch.batch_job_instance_seq OWNER TO ledgerline_owner;

--
-- Name: batch_step_execution; Type: TABLE; Schema: batch; Owner: ledgerline_owner
--

CREATE TABLE batch.batch_step_execution (
    step_execution_id bigint NOT NULL,
    version bigint NOT NULL,
    step_name character varying(100) NOT NULL,
    job_execution_id bigint NOT NULL,
    create_time timestamp without time zone NOT NULL,
    start_time timestamp without time zone,
    end_time timestamp without time zone,
    status character varying(10),
    commit_count bigint,
    read_count bigint,
    filter_count bigint,
    write_count bigint,
    read_skip_count bigint,
    write_skip_count bigint,
    process_skip_count bigint,
    rollback_count bigint,
    exit_code character varying(2500),
    exit_message character varying(2500),
    last_updated timestamp without time zone
);


ALTER TABLE batch.batch_step_execution OWNER TO ledgerline_owner;

--
-- Name: batch_step_execution_context; Type: TABLE; Schema: batch; Owner: ledgerline_owner
--

CREATE TABLE batch.batch_step_execution_context (
    step_execution_id bigint NOT NULL,
    short_context character varying(2500) NOT NULL,
    serialized_context text
);


ALTER TABLE batch.batch_step_execution_context OWNER TO ledgerline_owner;

--
-- Name: batch_step_execution_seq; Type: SEQUENCE; Schema: batch; Owner: ledgerline_owner
--

CREATE SEQUENCE batch.batch_step_execution_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE batch.batch_step_execution_seq OWNER TO ledgerline_owner;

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
    CONSTRAINT accounts_processor_fee_expense_kind CHECK (((system_role IS DISTINCT FROM 'PROCESSOR_FEE_EXPENSE'::text) OR ((type = 'EXPENSE'::text) AND (normal_balance = 'DEBIT'::text)))),
    CONSTRAINT accounts_settlement_clearing_kind CHECK (((system_role IS DISTINCT FROM 'SETTLEMENT_CLEARING'::text) OR ((type = 'ASSET'::text) AND (normal_balance = 'DEBIT'::text) AND allow_negative))),
    CONSTRAINT accounts_system_role_valid CHECK ((system_role = ANY (ARRAY['FX_POSITION'::text, 'FEE_REVENUE'::text, 'SETTLEMENT_CLEARING'::text, 'PROCESSOR_FEE_EXPENSE'::text]))),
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
-- Name: business_calendars; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.business_calendars (
    code text NOT NULL,
    time_zone text NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT business_calendars_code_format CHECK ((code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'::text)),
    CONSTRAINT business_calendars_time_zone_length CHECK (((length(time_zone) >= 1) AND (length(time_zone) <= 64)))
);


ALTER TABLE ledger.business_calendars OWNER TO ledgerline_owner;

--
-- Name: calendar_holidays; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.calendar_holidays (
    calendar_code text NOT NULL,
    holiday_date date NOT NULL,
    name text NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT calendar_holidays_name_valid CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 200)))
);


ALTER TABLE ledger.calendar_holidays OWNER TO ledgerline_owner;

--
-- Name: TABLE calendar_holidays; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.calendar_holidays IS 'Non-business days besides weekends. Holidays may be added or removed; a change affects settlement dates computed afterwards, never the settlement date of an existing batch.';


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
    CONSTRAINT ledger_transactions_kind_valid CHECK ((kind = ANY (ARRAY['STANDARD'::text, 'HOLD_AUTHORIZATION'::text, 'HOLD_CAPTURE'::text, 'REVERSAL'::text, 'ADJUSTMENT'::text, 'FX_CONVERSION'::text, 'PAYMENT_CAPTURE'::text, 'PAYMENT_FEE'::text, 'REFUND'::text, 'SETTLEMENT'::text]))),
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
    CONSTRAINT outbox_events_kind CHECK ((((((((aggregate_type = 'LEDGER_TRANSACTION'::text) AND (source_table = 'ledger_transactions'::text) AND (topic = 'ledgerline.ledger.transactions'::text) AND (event_type = 'LedgerTransactionPosted'::text)) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'PaymentStatusChanged'::text))) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'RefundStatusChanged'::text))) OR ((aggregate_type = 'FX_CONVERSION'::text) AND (source_table = 'fx_conversions'::text) AND (topic = 'ledgerline.fx'::text) AND (event_type = 'FxConversionExecuted'::text))) OR ((aggregate_type = 'ACCOUNTING_PERIOD'::text) AND (source_table = 'accounting_periods'::text) AND (topic = 'ledgerline.periods'::text) AND (event_type = 'AccountingPeriodClosed'::text))) OR ((aggregate_type = 'SETTLEMENT_BATCH'::text) AND (source_table = 'settlement_batches'::text) AND (topic = 'ledgerline.settlement'::text) AND (event_type = 'SettlementBatchClosed'::text)))),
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
-- Name: processor_fee_schedules; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.processor_fee_schedules (
    integration_id uuid NOT NULL,
    currency character(3) NOT NULL,
    fee_bps integer NOT NULL,
    fee_fixed_minor bigint NOT NULL,
    refund_fee_policy text NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    updated_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT processor_fee_schedules_bps_range CHECK (((fee_bps >= 0) AND (fee_bps <= 10000))),
    CONSTRAINT processor_fee_schedules_fixed_non_negative CHECK ((fee_fixed_minor >= 0)),
    CONSTRAINT processor_fee_schedules_refund_policy_valid CHECK ((refund_fee_policy = ANY (ARRAY['NONE'::text, 'CHARGE'::text])))
);


ALTER TABLE ledger.processor_fee_schedules OWNER TO ledgerline_owner;

--
-- Name: TABLE processor_fee_schedules; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.processor_fee_schedules IS 'The fee a processor withholds per settled item. Each item stores the fee computed when it was assigned to a batch, so a schedule change affects only items assigned afterwards.';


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
-- Name: settlement_batches; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.settlement_batches (
    id uuid NOT NULL,
    integration_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    processor_id uuid NOT NULL,
    currency character(3) NOT NULL,
    settlement_date date NOT NULL,
    status text NOT NULL,
    gross_minor bigint,
    fee_minor bigint,
    net_minor bigint,
    item_count integer,
    settlement_transaction_id uuid,
    closed_by_api_key_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    closed_at timestamp with time zone,
    CONSTRAINT settlement_batches_status_valid CHECK ((status = ANY (ARRAY['OPEN'::text, 'CLOSING'::text, 'CLOSED'::text]))),
    CONSTRAINT settlement_batches_totals_valid CHECK (((status <> 'CLOSED'::text) OR ((fee_minor >= 0) AND (item_count >= 0) AND (net_minor = (gross_minor - fee_minor))))),
    CONSTRAINT settlement_batches_totals_when_closed CHECK (((status = 'CLOSED'::text) = ((gross_minor IS NOT NULL) AND (fee_minor IS NOT NULL) AND (net_minor IS NOT NULL) AND (item_count IS NOT NULL) AND (closed_at IS NOT NULL) AND (closed_by_api_key_id IS NOT NULL)))),
    CONSTRAINT settlement_batches_transaction_only_closed CHECK (((settlement_transaction_id IS NULL) OR (status = 'CLOSED'::text))),
    CONSTRAINT settlement_batches_transaction_when_moved CHECK (((status <> 'CLOSED'::text) OR ((settlement_transaction_id IS NULL) = ((gross_minor = 0) AND (fee_minor = 0)))))
);


ALTER TABLE ledger.settlement_batches OWNER TO ledgerline_owner;

--
-- Name: TABLE settlement_batches; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.settlement_batches IS 'One per integration, ledger, currency and settlement date. OPEN takes items; CLOSING and CLOSED exist only inside and after the closing transaction, which freezes the totals and posts the SETTLEMENT transaction. A closed batch with no movement has no transaction.';


--
-- Name: settlement_items; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.settlement_items (
    id uuid NOT NULL,
    batch_id uuid NOT NULL,
    payment_id uuid,
    refund_id uuid,
    source_transaction_id uuid NOT NULL,
    kind text NOT NULL,
    gross_minor bigint NOT NULL,
    processor_fee_minor bigint NOT NULL,
    net_minor bigint NOT NULL,
    captured_or_refunded_at timestamp with time zone NOT NULL,
    late boolean NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT settlement_items_fee_range CHECK (((processor_fee_minor >= 0) AND (processor_fee_minor <= abs(gross_minor)))),
    CONSTRAINT settlement_items_gross_sign CHECK (
CASE kind
    WHEN 'CAPTURE'::text THEN (gross_minor > 0)
    ELSE (gross_minor < 0)
END),
    CONSTRAINT settlement_items_kind_valid CHECK ((kind = ANY (ARRAY['CAPTURE'::text, 'REFUND'::text]))),
    CONSTRAINT settlement_items_net CHECK ((net_minor = (gross_minor - processor_fee_minor))),
    CONSTRAINT settlement_items_one_source CHECK ((((kind = 'CAPTURE'::text) AND (payment_id IS NOT NULL) AND (refund_id IS NULL)) OR ((kind = 'REFUND'::text) AND (refund_id IS NOT NULL) AND (payment_id IS NULL))))
);


ALTER TABLE ledger.settlement_items OWNER TO ledgerline_owner;

--
-- Name: COLUMN settlement_items.late; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.settlement_items.late IS 'The item belongs to an earlier settlement date whose batch was already closed (or had been assembled) when the item was recorded, so it settles in this later batch.';


--
-- Name: settlement_terms; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.settlement_terms (
    integration_id uuid NOT NULL,
    currency character(3) NOT NULL,
    calendar_code text NOT NULL,
    cutoff_local_time time without time zone NOT NULL,
    settlement_lag_business_days smallint NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    updated_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT settlement_terms_cutoff_minutes CHECK ((EXTRACT(second FROM cutoff_local_time) = (0)::numeric)),
    CONSTRAINT settlement_terms_lag_range CHECK (((settlement_lag_business_days >= 0) AND (settlement_lag_business_days <= 30)))
);


ALTER TABLE ledger.settlement_terms OWNER TO ledgerline_owner;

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
-- Name: webhook_deliveries; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.webhook_deliveries (
    id uuid NOT NULL,
    endpoint_id uuid NOT NULL,
    event_id uuid NOT NULL,
    event_type text NOT NULL,
    payload text NOT NULL,
    status text NOT NULL,
    attempt_count integer DEFAULT 0 NOT NULL,
    cycle_attempts integer DEFAULT 0 NOT NULL,
    redeliveries integer DEFAULT 0 NOT NULL,
    next_attempt_at timestamp with time zone,
    lease_id uuid,
    lease_until timestamp with time zone,
    last_http_status integer,
    last_error_class text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    max_attempts integer NOT NULL,
    CONSTRAINT webhook_deliveries_cap_valid CHECK ((((max_attempts >= 1) AND (max_attempts <= 33)) AND (cycle_attempts <= max_attempts))),
    CONSTRAINT webhook_deliveries_counts_valid CHECK (((attempt_count >= 0) AND (cycle_attempts >= 0) AND (cycle_attempts <= attempt_count) AND (redeliveries >= 0))),
    CONSTRAINT webhook_deliveries_payload_json CHECK (((payload IS JSON OBJECT) AND (octet_length(payload) <= 65536))),
    CONSTRAINT webhook_deliveries_state_consistent CHECK ((((status = 'PENDING'::text) AND (next_attempt_at IS NOT NULL) AND (lease_id IS NULL) AND (lease_until IS NULL) AND (completed_at IS NULL)) OR ((status = 'DELIVERING'::text) AND (lease_id IS NOT NULL) AND (lease_until IS NOT NULL) AND (completed_at IS NULL) AND (cycle_attempts > 0)) OR ((status = ANY (ARRAY['SUCCEEDED'::text, 'FAILED'::text, 'CANCELED'::text])) AND (lease_id IS NULL) AND (lease_until IS NULL) AND (next_attempt_at IS NULL) AND (completed_at IS NOT NULL)))),
    CONSTRAINT webhook_deliveries_status_valid CHECK ((status = ANY (ARRAY['PENDING'::text, 'DELIVERING'::text, 'SUCCEEDED'::text, 'FAILED'::text, 'CANCELED'::text]))),
    CONSTRAINT webhook_deliveries_succeeded_attempted CHECK (((status <> 'SUCCEEDED'::text) OR (attempt_count > 0))),
    CONSTRAINT webhook_deliveries_type_valid CHECK ((event_type = ANY (ledger.webhook_event_types())))
);


ALTER TABLE ledger.webhook_deliveries OWNER TO ledgerline_owner;

--
-- Name: TABLE webhook_deliveries; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.webhook_deliveries IS 'One webhook per endpoint and public event, with the exact body sent on every attempt.';


--
-- Name: COLUMN webhook_deliveries.max_attempts; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.webhook_deliveries.max_attempts IS 'Attempt cap of the current attempt cycle, from the retry schedule when the cycle started.';


--
-- Name: webhook_delivery_attempts; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.webhook_delivery_attempts (
    id uuid NOT NULL,
    delivery_id uuid NOT NULL,
    attempt_no integer NOT NULL,
    lease_id uuid NOT NULL,
    signed_with uuid[] NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    http_status integer,
    latency_ms integer,
    error_class text,
    response_excerpt text,
    CONSTRAINT webhook_delivery_attempts_error_class_format CHECK (((error_class IS NULL) OR (error_class ~ '^[A-Z][A-Z0-9_]{0,63}$'::text))),
    CONSTRAINT webhook_delivery_attempts_excerpt_length CHECK (((response_excerpt IS NULL) OR (octet_length(response_excerpt) <= 1024))),
    CONSTRAINT webhook_delivery_attempts_number_positive CHECK ((attempt_no > 0)),
    CONSTRAINT webhook_delivery_attempts_outcome_consistent CHECK ((((finished_at IS NULL) AND (http_status IS NULL) AND (latency_ms IS NULL) AND (error_class IS NULL) AND (response_excerpt IS NULL)) OR ((finished_at IS NOT NULL) AND (latency_ms IS NOT NULL) AND (latency_ms >= 0) AND ((http_status IS NOT NULL) OR (error_class IS NOT NULL))))),
    CONSTRAINT webhook_delivery_attempts_signed CHECK (((cardinality(signed_with) >= 1) AND (cardinality(signed_with) <= 8))),
    CONSTRAINT webhook_delivery_attempts_status_range CHECK (((http_status IS NULL) OR ((http_status >= 100) AND (http_status <= 599))))
);


ALTER TABLE ledger.webhook_delivery_attempts OWNER TO ledgerline_owner;

--
-- Name: webhook_endpoints; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.webhook_endpoints (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    merchant_id uuid NOT NULL,
    url text NOT NULL,
    enabled_events text[] NOT NULL,
    status text NOT NULL,
    disabled_reason text,
    created_by_api_key_id uuid NOT NULL,
    updated_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT webhook_endpoints_events_valid CHECK ((((cardinality(enabled_events) >= 1) AND (cardinality(enabled_events) <= 16)) AND (enabled_events <@ ledger.webhook_event_types()) AND (NOT ('webhook.ping'::text = ANY (enabled_events))))),
    CONSTRAINT webhook_endpoints_reason_valid CHECK ((((status = 'ENABLED'::text) AND (disabled_reason IS NULL)) OR ((status = 'DISABLED'::text) AND (disabled_reason IS NOT NULL) AND (disabled_reason = ANY (ARRAY['MANUAL'::text, 'GONE'::text, 'FAILING'::text]))))),
    CONSTRAINT webhook_endpoints_status_valid CHECK ((status = ANY (ARRAY['ENABLED'::text, 'DISABLED'::text]))),
    CONSTRAINT webhook_endpoints_url_valid CHECK ((((length(url) >= 10) AND (length(url) <= 2048)) AND (url ~ '^https?://[^/?#@]+'::text)))
);


ALTER TABLE ledger.webhook_endpoints OWNER TO ledgerline_owner;

--
-- Name: TABLE webhook_endpoints; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.webhook_endpoints IS 'Merchant URLs that receive signed webhooks for the public event types they subscribe to. Managed by ledger administrators until merchants have their own credentials.';


--
-- Name: webhook_idempotency_keys; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.webhook_idempotency_keys (
    api_key_id uuid NOT NULL,
    idempotency_key text NOT NULL,
    operation text NOT NULL,
    request_fingerprint bytea NOT NULL,
    resource_id uuid,
    response_status integer,
    response_body text,
    response_location text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    completed_at timestamp with time zone,
    CONSTRAINT webhook_idempotency_keys_completion_consistent CHECK ((((completed_at IS NULL) AND (resource_id IS NULL) AND (response_status IS NULL) AND (response_body IS NULL) AND (response_location IS NULL)) OR ((completed_at IS NOT NULL) AND (resource_id IS NOT NULL) AND (response_status IS NOT NULL) AND (response_body IS NOT NULL) AND (response_body IS JSON OBJECT) AND (response_location IS NOT NULL) AND (response_location ~ '^/v1/[A-Za-z0-9/_-]+$'::text)))),
    CONSTRAINT webhook_idempotency_keys_fingerprint_sha256 CHECK ((octet_length(request_fingerprint) = 32)),
    CONSTRAINT webhook_idempotency_keys_key_format CHECK ((idempotency_key ~ '^[\x21-\x7E]{1,255}$'::text)),
    CONSTRAINT webhook_idempotency_keys_no_secret CHECK (((response_body IS NULL) OR (POSITION(('whsec_'::text) IN (response_body)) = 0))),
    CONSTRAINT webhook_idempotency_keys_operation_valid CHECK ((operation = ANY (ARRAY['CREATE_ENDPOINT'::text, 'ROTATE_SECRET'::text, 'REDELIVER'::text])))
);


ALTER TABLE ledger.webhook_idempotency_keys OWNER TO ledgerline_owner;

--
-- Name: webhook_secrets; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.webhook_secrets (
    id uuid NOT NULL,
    endpoint_id uuid NOT NULL,
    key_id text NOT NULL,
    nonce bytea NOT NULL,
    secret_ciphertext bytea NOT NULL,
    status text NOT NULL,
    retires_at timestamp with time zone,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT webhook_secrets_ciphertext_length CHECK (((octet_length(secret_ciphertext) >= 48) AND (octet_length(secret_ciphertext) <= 512))),
    CONSTRAINT webhook_secrets_key_id_format CHECK ((key_id ~ '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$'::text)),
    CONSTRAINT webhook_secrets_nonce_length CHECK ((octet_length(nonce) = 12)),
    CONSTRAINT webhook_secrets_retirement_consistent CHECK (((status = 'ACTIVE'::text) = (retires_at IS NULL))),
    CONSTRAINT webhook_secrets_status_valid CHECK ((status = ANY (ARRAY['ACTIVE'::text, 'RETIRING'::text, 'RETIRED'::text])))
);


ALTER TABLE ledger.webhook_secrets OWNER TO ledgerline_owner;

--
-- Data for Name: batch_job_execution; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_execution (job_execution_id, version, job_instance_id, create_time, start_time, end_time, status, exit_code, exit_message, last_updated) FROM stdin;
1	3	1	2026-12-25 18:30:07.553709	2026-12-25 18:30:07.569207	2026-12-25 18:30:07.733419	COMPLETED	COMPLETED		2026-12-25 18:30:07.736015
\.


--
-- Data for Name: batch_job_execution_context; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_execution_context (job_execution_id, short_context, serialized_context) FROM stdin;
1	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
\.


--
-- Data for Name: batch_job_execution_params; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_execution_params (job_execution_id, parameter_name, parameter_type, parameter_value, identifying) FROM stdin;
1	ledger	java.lang.String	fb5fafb5-6f61-48ad-bed1-8fe029a21567	Y
1	principal	java.lang.String	00000000-0000-0000-0000-000000000000	N
1	integration	java.lang.String	SIM-A	Y
1	currency	java.lang.String	USD	Y
1	settlementDate	java.time.LocalDate	2026-12-25	Y
\.


--
-- Data for Name: batch_job_instance; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_instance (job_instance_id, version, job_name, job_key) FROM stdin;
1	0	settlementAssignmentJob	b73270301591c6d04b312aa0aab919fb
\.


--
-- Data for Name: batch_step_execution; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution (step_execution_id, version, step_name, job_execution_id, create_time, start_time, end_time, status, commit_count, read_count, filter_count, write_count, read_skip_count, write_skip_count, process_skip_count, rollback_count, exit_code, exit_message, last_updated) FROM stdin;
1	4	assignItemsStep	1	2026-12-25 18:30:07.579128	2026-12-25 18:30:07.58325	2026-12-25 18:30:07.635519	COMPLETED	1	5	0	5	0	0	0	0	COMPLETED		2026-12-25 18:30:07.642361
2	4	closeBatchStep	1	2026-12-25 18:30:07.656815	2026-12-25 18:30:07.660448	2026-12-25 18:30:07.724128	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-25 18:30:07.728729
\.


--
-- Data for Name: batch_step_execution_context; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution_context (step_execution_id, short_context, serialized_context) FROM stdin;
1	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAAEdAAcc2V0dGxlYWJsZS5sYXN0VHJhbnNhY3Rpb25JZHQAJDMwMmUwYzdkLWVjOTktNDI2YS1iOWU5LTJjNzY4NThkNzI1M3QAGXNldHRsZWFibGUubGFzdFJlY29yZGVkQXR0ABsyMDI2LTEyLTI1VDIzOjMwOjA1LjE4MjA0OFp0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAOm9yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLml0ZW0uQ2h1bmtPcmllbnRlZFN0ZXB4	\N
2	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGdjb20ubGVkZ2VybGluZS5zZXR0bGVtZW50LmFwcGxpY2F0aW9uLlNldHRsZW1lbnRKb2JDb25maWd1cmF0aW9uJFNldHRsZW1lbnRDbG9zZVRhc2tsZXQkJFNwcmluZ0NHTElCJCQwdAANYmF0Y2gudmVyc2lvbnQABTYuMC43dAAOYmF0Y2guc3RlcFR5cGV0ADdvcmcuc3ByaW5nZnJhbWV3b3JrLmJhdGNoLmNvcmUuc3RlcC50YXNrbGV0LlRhc2tsZXRTdGVweA==	\N
\.


--
-- Data for Name: account_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.account_balances (account_id, normal_balance, allow_negative, posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at) FROM stdin;
62c38d4a-6622-4842-8911-99471fb52a65	DEBIT	t	0	0	0	0	0	2026-12-25 23:30:02.856105+00
aa097607-906f-43fc-bb4a-6699ccb3ac1f	DEBIT	t	0	0	0	0	0	2026-12-25 23:30:03.195736+00
ef2dd44d-e266-48da-9173-b0f85c91b776	CREDIT	t	0	10	0	0	1	2026-12-25 23:30:03.604331+00
9106e147-d056-4d62-b8f5-f816bfbe638f	DEBIT	t	10	0	0	0	1	2026-12-25 23:30:03.604331+00
232333ea-eebf-4169-8f32-f8989d2a8ba6	CREDIT	t	0	900	0	300	6	2026-12-25 23:30:03.89382+00
c1224ef7-cd54-4077-a87e-2c237733a601	DEBIT	t	56500	4000	0	0	4	2026-12-25 23:30:03.960437+00
36054563-0908-4195-9959-d69742fd6997	DEBIT	t	0	1000	0	0	1	2026-12-25 23:30:04.146772+00
a85ffa17-9c49-4130-882d-13b4952a79bc	DEBIT	t	1084	0	0	0	1	2026-12-25 23:30:04.146772+00
0cd95849-3a9a-4e8d-9494-f20e545f3a4c	CREDIT	f	0	1084	0	0	1	2026-12-25 23:30:04.146772+00
0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	CREDIT	t	0	686	0	0	4	2026-12-25 23:30:05.566464+00
e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	CREDIT	f	9900	57500	1100	0	18	2026-12-25 23:30:05.881645+00
97a62b5c-9ab8-403c-87e0-0341135d2e02	CREDIT	t	6146	18960	0	800	13	2026-12-25 23:30:05.881645+00
78e7cff0-dd21-453e-b0d6-0f8e0ba57160	DEBIT	t	15500	15500	0	0	6	2026-12-25 23:30:07.675134+00
e05ea326-a749-4782-b0cf-da2619e6ecd3	DEBIT	t	10238	0	0	0	1	2026-12-25 23:30:07.675134+00
ef86b8da-92e8-4924-bd52-a8e9f409ad4b	DEBIT	t	262	0	0	0	1	2026-12-25 23:30:07.675134+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
75c99bd9-7cd6-4a1b-8ff2-226d5f7ae484	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-25 23:30:02.856105+00	\N	\N
f7f2d71b-164c-4dd6-b94b-5a6f77141ae7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-25 23:30:02.856105+00	\N	\N
e949f0cb-0bee-4491-8cab-c3a6b658522a	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-25 23:30:03.93401+00	2026-12-25 23:30:04.005989+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
c1224ef7-cd54-4077-a87e-2c237733a601	fb5fafb5-6f61-48ad-bed1-8fe029a21567	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-25 23:30:02.856105+00	\N
62c38d4a-6622-4842-8911-99471fb52a65	fb5fafb5-6f61-48ad-bed1-8fe029a21567	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-25 23:30:02.856105+00	\N
e05ea326-a749-4782-b0cf-da2619e6ecd3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-25 23:30:02.856105+00	SETTLEMENT_CLEARING
232333ea-eebf-4169-8f32-f8989d2a8ba6	fb5fafb5-6f61-48ad-bed1-8fe029a21567	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-25 23:30:02.856105+00	\N
e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	fb5fafb5-6f61-48ad-bed1-8fe029a21567	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-25 23:30:02.856105+00	\N
0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	fb5fafb5-6f61-48ad-bed1-8fe029a21567	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-25 23:30:02.856105+00	FEE_REVENUE
36054563-0908-4195-9959-d69742fd6997	fb5fafb5-6f61-48ad-bed1-8fe029a21567	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-25 23:30:02.856105+00	FX_POSITION
ef2dd44d-e266-48da-9173-b0f85c91b776	fb5fafb5-6f61-48ad-bed1-8fe029a21567	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-25 23:30:02.856105+00	\N
9106e147-d056-4d62-b8f5-f816bfbe638f	fb5fafb5-6f61-48ad-bed1-8fe029a21567	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-25 23:30:02.856105+00	\N
ef86b8da-92e8-4924-bd52-a8e9f409ad4b	fb5fafb5-6f61-48ad-bed1-8fe029a21567	PROCESSOR_FEE_EXPENSE	Processor fee expense	EXPENSE	DEBIT	USD	t	2026-12-25 23:30:02.856105+00	PROCESSOR_FEE_EXPENSE
97a62b5c-9ab8-403c-87e0-0341135d2e02	fb5fafb5-6f61-48ad-bed1-8fe029a21567	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-25 23:30:03.012658+00	\N
78e7cff0-dd21-453e-b0d6-0f8e0ba57160	fb5fafb5-6f61-48ad-bed1-8fe029a21567	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-25 23:30:03.148726+00	\N
aa097607-906f-43fc-bb4a-6699ccb3ac1f	fb5fafb5-6f61-48ad-bed1-8fe029a21567	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-25 23:30:03.195736+00	\N
0cd95849-3a9a-4e8d-9494-f20e545f3a4c	fb5fafb5-6f61-48ad-bed1-8fe029a21567	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-25 23:30:04.087652+00	\N
a85ffa17-9c49-4130-882d-13b4952a79bc	fb5fafb5-6f61-48ad-bed1-8fe029a21567	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-25 23:30:04.111287+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-25 23:29:55.674496+00	2026-12-25 23:29:55.674496+00
24a4b4fd-0f1a-464b-8e3f-2015a2262886	test-ab3c7ae0-a4e1-4bac-a285-452247e661dc	\\x7a7742ee3254d54d55a4c587ab1840873d42d21a5f84740198fb448423544609	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-25 23:30:02.540864+00	\N
\.


--
-- Data for Name: balance_rebuilds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.balance_rebuilds (id, ledger_id, mode, requested_by_api_key_id, started_at, finished_at, accounts_checked, differences, repaired_accounts) FROM stdin;
\.


--
-- Data for Name: business_calendars; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.business_calendars (code, time_zone, created_by_api_key_id, created_at) FROM stdin;
FIX-UTC	UTC	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.411072+00
\.


--
-- Data for Name: calendar_holidays; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.calendar_holidays (calendar_code, holiday_date, name, created_by_api_key_id, created_at) FROM stdin;
FIX-UTC	2027-12-25	Fixture holiday	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.475391+00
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
3b50a74d-830a-436d-870b-ed42f6e64fc1	1ca072aa-4d08-4183-b550-fda638c5caf9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	c1224ef7-cd54-4077-a87e-2c237733a601	USD	DEBIT	50000	POSTED	2026-12-25 23:30:03.305086+00	1	2026-12-25 23:30:03.29132+00
c02fc55a-c530-4429-9cb2-579dca1e0160	1ca072aa-4d08-4183-b550-fda638c5caf9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	CREDIT	50000	POSTED	2026-12-25 23:30:03.305086+00	1	2026-12-25 23:30:03.29132+00
6cc6a8f4-2faa-4663-afc2-806cfe82b6e4	f6dcc444-ea6b-4a27-8988-252166a0b841	fb5fafb5-6f61-48ad-bed1-8fe029a21567	c1224ef7-cd54-4077-a87e-2c237733a601	USD	DEBIT	4000	POSTED	2026-12-25 23:30:03.485426+00	2	2026-12-25 23:30:03.480376+00
b55dc340-cc3f-458c-8bc7-0182dc9dc34e	f6dcc444-ea6b-4a27-8988-252166a0b841	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	CREDIT	4000	POSTED	2026-12-25 23:30:03.485426+00	2	2026-12-25 23:30:03.480376+00
4da6bc0c-e9df-43ad-9dd5-c9b090b2f8ea	2a707446-3cbe-429d-aefc-43ae1e3fbfc5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	c1224ef7-cd54-4077-a87e-2c237733a601	USD	CREDIT	4000	POSTED	2026-12-25 23:30:03.556338+00	3	2026-12-25 23:30:03.544773+00
4e314f9e-767c-428f-ba6a-1705bc130f53	2a707446-3cbe-429d-aefc-43ae1e3fbfc5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	4000	POSTED	2026-12-25 23:30:03.556338+00	3	2026-12-25 23:30:03.544773+00
c18d6248-311f-4d72-a275-504e0cb3b3e0	2785000d-44a7-49e8-bbbe-e8328875936c	fb5fafb5-6f61-48ad-bed1-8fe029a21567	9106e147-d056-4d62-b8f5-f816bfbe638f	USD	DEBIT	10	POSTED	2026-12-25 23:30:03.611926+00	1	2026-12-25 23:30:03.604331+00
f35fcda4-efc1-4345-b643-00a0420ccd70	2785000d-44a7-49e8-bbbe-e8328875936c	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ef2dd44d-e266-48da-9173-b0f85c91b776	USD	CREDIT	10	POSTED	2026-12-25 23:30:03.611926+00	1	2026-12-25 23:30:03.604331+00
85e2ec16-d3be-4b04-a628-ab58ef319ba2	d272da2a-f19c-4a20-a427-01cbb8e43895	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	1200	DISCARDED	2026-12-25 23:30:03.692512+00	4	2026-12-25 23:30:03.684574+00
6b53286c-56c7-47a4-9613-dd913d62087f	d272da2a-f19c-4a20-a427-01cbb8e43895	fb5fafb5-6f61-48ad-bed1-8fe029a21567	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	CREDIT	1200	DISCARDED	2026-12-25 23:30:03.692512+00	1	2026-12-25 23:30:03.684574+00
90a2e123-ea42-49d6-b792-7c944c080dc3	e02c8f54-daa9-44a5-bae0-6a3c15b01fea	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	900	POSTED	2026-12-25 23:30:03.757015+00	6	2026-12-25 23:30:03.752528+00
7613c8fa-9faa-4985-8b56-ff9b05cafd54	e02c8f54-daa9-44a5-bae0-6a3c15b01fea	fb5fafb5-6f61-48ad-bed1-8fe029a21567	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	CREDIT	900	POSTED	2026-12-25 23:30:03.757015+00	3	2026-12-25 23:30:03.752528+00
a03b17e4-8094-4a6f-bc10-8b5dfda68330	91571789-4190-4c11-b195-7f46a8b94a02	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	700	DISCARDED	2026-12-25 23:30:03.821941+00	7	2026-12-25 23:30:03.816649+00
d5e496c5-e5be-4e3b-ad50-c9461f41a57c	91571789-4190-4c11-b195-7f46a8b94a02	fb5fafb5-6f61-48ad-bed1-8fe029a21567	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	CREDIT	700	DISCARDED	2026-12-25 23:30:03.821941+00	4	2026-12-25 23:30:03.816649+00
0f189b45-5d89-4913-be42-8750d3d0d883	67451d2e-5d10-4dbd-bd15-77377c6f471a	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	300	PENDING	2026-12-25 23:30:03.898292+00	9	2026-12-25 23:30:03.89382+00
9122fe8f-12b0-42f5-ba5d-4211180337b5	67451d2e-5d10-4dbd-bd15-77377c6f471a	fb5fafb5-6f61-48ad-bed1-8fe029a21567	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	CREDIT	300	PENDING	2026-12-25 23:30:03.898292+00	6	2026-12-25 23:30:03.89382+00
d3ea3bd7-eef6-46c5-84b4-ca8678134bc9	beec0b2c-7023-4027-a6aa-8cad773cb7ab	fb5fafb5-6f61-48ad-bed1-8fe029a21567	c1224ef7-cd54-4077-a87e-2c237733a601	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-25 23:30:03.960437+00
6042368c-352e-4678-8fa7-da791287091e	beec0b2c-7023-4027-a6aa-8cad773cb7ab	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-25 23:30:03.960437+00
637452b9-c85b-4f70-bd2e-677eb1e4d13d	1bc2b783-3646-4f8e-aad5-256e60bcba72	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	1000	POSTED	2026-12-25 23:30:04.165858+00	11	2026-12-25 23:30:04.146772+00
14d4e7e3-6343-4ae1-a0ea-c49602478abf	1bc2b783-3646-4f8e-aad5-256e60bcba72	fb5fafb5-6f61-48ad-bed1-8fe029a21567	36054563-0908-4195-9959-d69742fd6997	USD	CREDIT	1000	POSTED	2026-12-25 23:30:04.165858+00	1	2026-12-25 23:30:04.146772+00
8b0074bf-bf4e-4a85-aea7-cf284e47ba39	1bc2b783-3646-4f8e-aad5-256e60bcba72	fb5fafb5-6f61-48ad-bed1-8fe029a21567	a85ffa17-9c49-4130-882d-13b4952a79bc	EUR	DEBIT	1084	POSTED	2026-12-25 23:30:04.165858+00	1	2026-12-25 23:30:04.146772+00
dfc4c14b-52d7-4c22-95c8-2b49866e1408	1bc2b783-3646-4f8e-aad5-256e60bcba72	fb5fafb5-6f61-48ad-bed1-8fe029a21567	0cd95849-3a9a-4e8d-9494-f20e545f3a4c	EUR	CREDIT	1084	POSTED	2026-12-25 23:30:04.165858+00	1	2026-12-25 23:30:04.146772+00
36bb27ae-75d8-4577-951f-8222a1ba929b	af4e1d2d-3089-4ce3-91d0-2368f183f916	fb5fafb5-6f61-48ad-bed1-8fe029a21567	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	USD	DEBIT	10000	POSTED	2026-12-25 23:30:04.530556+00	1	2026-12-25 23:30:04.51421+00
4edc01ee-02c2-4416-a34f-8f229c55a88f	af4e1d2d-3089-4ce3-91d0-2368f183f916	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	CREDIT	9680	POSTED	2026-12-25 23:30:04.530556+00	1	2026-12-25 23:30:04.51421+00
8bb81efe-2611-4b72-bb82-9e79fc71f772	af4e1d2d-3089-4ce3-91d0-2368f183f916	fb5fafb5-6f61-48ad-bed1-8fe029a21567	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	USD	CREDIT	320	POSTED	2026-12-25 23:30:04.530556+00	1	2026-12-25 23:30:04.51421+00
d8b8fe05-eba5-4f59-9f96-a1acb20be02e	65ddc9c0-4b18-4070-91ac-72e93df31445	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	DEBIT	3000	POSTED	2026-12-25 23:30:04.749675+00	2	2026-12-25 23:30:04.734802+00
e3201297-3b2e-4d4b-a700-111422edcf83	65ddc9c0-4b18-4070-91ac-72e93df31445	fb5fafb5-6f61-48ad-bed1-8fe029a21567	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	USD	CREDIT	3000	POSTED	2026-12-25 23:30:04.749675+00	2	2026-12-25 23:30:04.734802+00
772e7630-9c0b-4109-9c61-f92c88cb7352	36895639-7594-45d5-858b-afbb0ace3c36	fb5fafb5-6f61-48ad-bed1-8fe029a21567	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	USD	DEBIT	2000	POSTED	2026-12-25 23:30:04.908341+00	3	2026-12-25 23:30:04.900705+00
a106a7c4-dab6-426b-9ec0-78c624e6e0ef	36895639-7594-45d5-858b-afbb0ace3c36	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	CREDIT	1912	POSTED	2026-12-25 23:30:04.908341+00	3	2026-12-25 23:30:04.900705+00
6109862e-75b8-47af-8cee-b42b77771281	36895639-7594-45d5-858b-afbb0ace3c36	fb5fafb5-6f61-48ad-bed1-8fe029a21567	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	USD	CREDIT	88	POSTED	2026-12-25 23:30:04.908341+00	2	2026-12-25 23:30:04.900705+00
6324e28c-5307-4659-a29f-e30b1ee09f7c	f970b9f8-b8ab-4423-90b5-2f02312d9ba9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	DEBIT	2000	POSTED	2026-12-25 23:30:05.013982+00	4	2026-12-25 23:30:05.007256+00
10a758ef-ae7e-45bd-974e-d5ef5fcb6e51	f970b9f8-b8ab-4423-90b5-2f02312d9ba9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	USD	CREDIT	2000	POSTED	2026-12-25 23:30:05.013982+00	4	2026-12-25 23:30:05.007256+00
d5196e9d-47a3-42bf-b6e1-058da23949f0	302e0c7d-ec99-426a-b9e9-2c76858d7253	fb5fafb5-6f61-48ad-bed1-8fe029a21567	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	USD	DEBIT	3500	POSTED	2026-12-25 23:30:05.182048+00	5	2026-12-25 23:30:05.174637+00
a73b122a-df53-407f-9ac6-bbfc3e299f60	302e0c7d-ec99-426a-b9e9-2c76858d7253	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	CREDIT	3368	POSTED	2026-12-25 23:30:05.182048+00	5	2026-12-25 23:30:05.174637+00
9106818e-eadd-46fc-a007-32e6e4da244c	302e0c7d-ec99-426a-b9e9-2c76858d7253	fb5fafb5-6f61-48ad-bed1-8fe029a21567	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	USD	CREDIT	132	POSTED	2026-12-25 23:30:05.182048+00	3	2026-12-25 23:30:05.174637+00
88b05989-3161-45b5-8fc9-07dd9fd2513b	83a06c35-0fbb-45f4-991c-d9a6ec976496	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	4000	DISCARDED	2026-12-25 23:30:05.538985+00	12	2026-12-25 23:30:05.525202+00
5674570b-cf22-4879-b0ba-fd0523c3ad45	83a06c35-0fbb-45f4-991c-d9a6ec976496	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	CREDIT	4000	DISCARDED	2026-12-25 23:30:05.538985+00	6	2026-12-25 23:30:05.525202+00
60529cad-2536-48e8-ae1e-6f15f906921a	67529800-69b6-4c24-b3c1-85300e53e819	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	4000	POSTED	2026-12-25 23:30:05.575157+00	14	2026-12-25 23:30:05.566464+00
be3d2793-62d8-42d0-a735-5ce21fa8195a	67529800-69b6-4c24-b3c1-85300e53e819	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	CREDIT	4000	POSTED	2026-12-25 23:30:05.575157+00	8	2026-12-25 23:30:05.566464+00
7b7934d8-c372-4100-afd0-02374af16778	fcc92961-2bd3-425c-ac1f-fbe45ea29537	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	DEBIT	146	POSTED	2026-12-25 23:30:05.56955+00	9	2026-12-25 23:30:05.566464+00
d823d144-6d27-45c4-b713-11b02a031b32	fcc92961-2bd3-425c-ac1f-fbe45ea29537	fb5fafb5-6f61-48ad-bed1-8fe029a21567	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	USD	CREDIT	146	POSTED	2026-12-25 23:30:05.56955+00	4	2026-12-25 23:30:05.566464+00
1c43a35a-f734-4c97-a6bc-29736718a7a8	c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	DEBIT	1000	POSTED	2026-12-25 23:30:05.672164+00	10	2026-12-25 23:30:05.660795+00
4ea2cd3f-af8a-45af-9412-b867aa01b22b	c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	CREDIT	1000	POSTED	2026-12-25 23:30:05.672164+00	15	2026-12-25 23:30:05.660795+00
399dd53e-eb98-4197-aeab-b4661f1b3940	34e5d3df-db33-4378-9a5e-6b335fc4f7cf	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	800	PENDING	2026-12-25 23:30:05.748134+00	16	2026-12-25 23:30:05.734497+00
9f56b453-7a37-4685-84ba-7b8fccf04402	34e5d3df-db33-4378-9a5e-6b335fc4f7cf	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	CREDIT	800	PENDING	2026-12-25 23:30:05.748134+00	11	2026-12-25 23:30:05.734497+00
ae7a0398-341b-4218-98da-70d0d7a9a75a	47ed0899-291e-48ea-bed8-e202ae10e9c2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	DEBIT	600	DISCARDED	2026-12-25 23:30:05.829077+00	17	2026-12-25 23:30:05.815651+00
65d7bdee-27f7-46f0-812a-25b6ca844009	47ed0899-291e-48ea-bed8-e202ae10e9c2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	CREDIT	600	DISCARDED	2026-12-25 23:30:05.829077+00	12	2026-12-25 23:30:05.815651+00
c3ccb43e-f42c-4acf-8fa9-45324eb82a25	4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	USD	CREDIT	10500	POSTED	2026-12-25 23:30:07.690947+00	6	2026-12-25 23:30:07.675134+00
5194ab26-8fcc-41a4-8dda-2ea055380ed6	4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	e05ea326-a749-4782-b0cf-da2619e6ecd3	USD	DEBIT	10238	POSTED	2026-12-25 23:30:07.690947+00	1	2026-12-25 23:30:07.675134+00
25e1ad83-4f28-4ac6-a420-40f86b654668	4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ef86b8da-92e8-4924-bd52-a8e9f409ad4b	USD	DEBIT	262	POSTED	2026-12-25 23:30:07.690947+00	1	2026-12-25 23:30:07.675134+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-25 18:29:55.444214	12	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-25 18:29:55.496771	12	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-25 18:29:55.531616	46	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-25 18:29:55.6045	20	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-25 18:29:55.644741	8	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-25 18:29:55.667319	17	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-25 18:29:55.699149	22	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-25 18:29:55.736918	12	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-25 18:29:55.763151	23	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-25 18:29:55.802218	69	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-25 18:29:55.893424	39	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-25 18:29:55.954163	12	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-25 18:29:55.980465	4	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-25 18:29:55.99749	42	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-25 18:29:56.059931	98	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-25 18:29:56.189136	12	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-25 18:29:56.213031	13	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-25 18:29:56.23809	37	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-25 18:29:56.293084	28	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-25 18:29:56.3359	28	t
21	21	processor integrations	SQL	V21__processor_integrations.sql	1628882992	ledgerline_owner	2026-12-25 18:29:56.37928	28	t
22	22	transactional outbox	SQL	V22__transactional_outbox.sql	1325958976	ledgerline_owner	2026-12-25 18:29:56.419555	23	t
23	23	event consumers	SQL	V23__event_consumers.sql	-848130060	ledgerline_owner	2026-12-25 18:29:56.456765	43	t
24	24	merchant webhooks	SQL	V24__merchant_webhooks.sql	-1999924359	ledgerline_owner	2026-12-25 18:29:56.512428	64	t
25	25	webhook attempt cap	SQL	V25__webhook_attempt_cap.sql	-140314948	ledgerline_owner	2026-12-25 18:29:56.607522	12	t
26	26	settlement	SQL	V26__settlement.sql	383661700	ledgerline_owner	2026-12-25 18:29:56.630095	108	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
089d0d92-8c5a-41c9-a516-9a12f709bd69	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1bc2b783-3646-4f8e-aad5-256e60bcba72	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	0cd95849-3a9a-4e8d-9494-f20e545f3a4c	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.146772+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
e493db2d-5126-4512-a6fc-890cc30e66f5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d272da2a-f19c-4a20-a427-01cbb8e43895	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	1200	CAPTURED	900	e02c8f54-daa9-44a5-bae0-6a3c15b01fea	2026-12-26 23:30:03.642006+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:03.684574+00	2026-12-25 23:30:03.752528+00	\N
ea2dab88-6e6b-4111-83e0-fff78b333d86	fb5fafb5-6f61-48ad-bed1-8fe029a21567	91571789-4190-4c11-b195-7f46a8b94a02	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	700	RELEASED	\N	\N	2026-12-26 23:30:03.803124+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:03.816649+00	2026-12-25 23:30:03.861544+00	\N
d46e50e1-5a12-4808-995f-5fe2d9b5ffb7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	67451d2e-5d10-4dbd-bd15-77377c6f471a	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	300	AUTHORIZED	\N	\N	2026-12-26 23:30:03.881552+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	2026-12-25 23:30:03.89382+00	\N	\N
8a409db4-9cbe-45ca-8c0d-32e0439ce639	fb5fafb5-6f61-48ad-bed1-8fe029a21567	83a06c35-0fbb-45f4-991c-d9a6ec976496	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	4000	CAPTURED	4000	67529800-69b6-4c24-b3c1-85300e53e819	2027-01-01 23:30:05.537421+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.525202+00	2026-12-25 23:30:05.566464+00	PAYMENTS
b79a7615-54a5-4a92-b68b-b04766b8786f	fb5fafb5-6f61-48ad-bed1-8fe029a21567	34e5d3df-db33-4378-9a5e-6b335fc4f7cf	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	800	AUTHORIZED	\N	\N	2027-01-01 23:30:05.746526+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	2026-12-25 23:30:05.734497+00	\N	PAYMENTS
178ad1c7-fd35-4726-a434-0cfa2e75c0c8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	47ed0899-291e-48ea-bed8-e202ae10e9c2	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	600	RELEASED	\N	\N	2027-01-01 23:30:05.826837+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.815651+00	2026-12-25 23:30:05.881645+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
24a4b4fd-0f1a-464b-8e3f-2015a2262886	a0df4bd0-c821-4d9b-82c5-8d5019ce4b03	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\xbc1d55e5356adf168749c6dcd9db2ae338b8701b816e2d2ebf18524a149aa475	1ca072aa-4d08-4183-b550-fda638c5caf9	201	{"id":"1ca072aa-4d08-4183-b550-fda638c5caf9","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T23:30:03.305086Z","createdAt":"2026-12-25T23:30:03.291320Z","bookingSeq":1,"createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"1ca072aa-4d08-4183-b550-fda638c5caf9","accountId":"c1224ef7-cd54-4077-a87e-2c237733a601","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T23:30:03.305086Z"},{"transactionId":"1ca072aa-4d08-4183-b550-fda638c5caf9","accountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T23:30:03.305086Z"}]}	2026-12-25 23:30:03.29132+00	2026-12-25 23:30:03.29132+00	POST_TRANSACTION	TRANSACTION	1ca072aa-4d08-4183-b550-fda638c5caf9	/v1/transactions/1ca072aa-4d08-4183-b550-fda638c5caf9
24a4b4fd-0f1a-464b-8e3f-2015a2262886	6b97b59e-ad87-4bf0-8a4c-9d5908c512d5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x758496d36b20153098950a70a7d3addb521e4d2fe9aa8c7586628284cdd9943d	f6dcc444-ea6b-4a27-8988-252166a0b841	201	{"id":"f6dcc444-ea6b-4a27-8988-252166a0b841","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T23:30:03.485426Z","createdAt":"2026-12-25T23:30:03.480376Z","bookingSeq":2,"createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"f6dcc444-ea6b-4a27-8988-252166a0b841","accountId":"c1224ef7-cd54-4077-a87e-2c237733a601","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-25T23:30:03.485426Z"},{"transactionId":"f6dcc444-ea6b-4a27-8988-252166a0b841","accountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-25T23:30:03.485426Z"}]}	2026-12-25 23:30:03.480376+00	2026-12-25 23:30:03.480376+00	POST_TRANSACTION	TRANSACTION	f6dcc444-ea6b-4a27-8988-252166a0b841	/v1/transactions/f6dcc444-ea6b-4a27-8988-252166a0b841
24a4b4fd-0f1a-464b-8e3f-2015a2262886	3868dc4d-d5d7-4357-9d61-103d29f701e3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\xc4ab6c8fe88e02113e0b0f43ec34b02b2e5a3fbd04f2c62084884754e2e3370e	2a707446-3cbe-429d-aefc-43ae1e3fbfc5	201	{"id":"2a707446-3cbe-429d-aefc-43ae1e3fbfc5","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","status":"POSTED","kind":"REVERSAL","description":"Reversal of f6dcc444-ea6b-4a27-8988-252166a0b841","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T23:30:03.556338Z","createdAt":"2026-12-25T23:30:03.544773Z","bookingSeq":3,"createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","reversesTransactionId":"f6dcc444-ea6b-4a27-8988-252166a0b841","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"2a707446-3cbe-429d-aefc-43ae1e3fbfc5","accountId":"c1224ef7-cd54-4077-a87e-2c237733a601","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-25T23:30:03.556338Z"},{"transactionId":"2a707446-3cbe-429d-aefc-43ae1e3fbfc5","accountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-25T23:30:03.556338Z"}]}	2026-12-25 23:30:03.544773+00	2026-12-25 23:30:03.544773+00	REVERSE_TRANSACTION	TRANSACTION	2a707446-3cbe-429d-aefc-43ae1e3fbfc5	/v1/transactions/2a707446-3cbe-429d-aefc-43ae1e3fbfc5
24a4b4fd-0f1a-464b-8e3f-2015a2262886	08efab42-2732-486b-8943-76a8f2033d95	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x091b7b3cc7ab1142d7ad5cba98f474be84e71e3ecbd35ec8aa5f02f460b18188	2785000d-44a7-49e8-bbbe-e8328875936c	201	{"id":"2785000d-44a7-49e8-bbbe-e8328875936c","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T23:30:03.611926Z","createdAt":"2026-12-25T23:30:03.604331Z","bookingSeq":4,"createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","reversesTransactionId":null,"adjustsTransactionId":"f6dcc444-ea6b-4a27-8988-252166a0b841","reason":"bank fee correction","entries":[{"transactionId":"2785000d-44a7-49e8-bbbe-e8328875936c","accountId":"9106e147-d056-4d62-b8f5-f816bfbe638f","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T23:30:03.611926Z"},{"transactionId":"2785000d-44a7-49e8-bbbe-e8328875936c","accountId":"ef2dd44d-e266-48da-9173-b0f85c91b776","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T23:30:03.611926Z"}]}	2026-12-25 23:30:03.604331+00	2026-12-25 23:30:03.604331+00	POST_TRANSACTION	TRANSACTION	2785000d-44a7-49e8-bbbe-e8328875936c	/v1/transactions/2785000d-44a7-49e8-bbbe-e8328875936c
24a4b4fd-0f1a-464b-8e3f-2015a2262886	30b38587-89c8-4101-b179-9afff2fcd38b	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x04bcec2414a7ef6174770963f3ce7bbd8a4276ca7882e4dba3470564893a9cbd	d272da2a-f19c-4a20-a427-01cbb8e43895	201	{"id":"e493db2d-5126-4512-a6fc-890cc30e66f5","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","state":"AUTHORIZED","sourceAccountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","destinationAccountId":"232333ea-eebf-4169-8f32-f8989d2a8ba6","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"d272da2a-f19c-4a20-a427-01cbb8e43895","captureTransactionId":null,"expiresAt":"2026-12-26T23:30:03.642006Z","createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","closedBy":null,"createdAt":"2026-12-25T23:30:03.684574Z","closedAt":null}	2026-12-25 23:30:03.684574+00	2026-12-25 23:30:03.684574+00	AUTHORIZE_HOLD	HOLD	e493db2d-5126-4512-a6fc-890cc30e66f5	/v1/holds/e493db2d-5126-4512-a6fc-890cc30e66f5
24a4b4fd-0f1a-464b-8e3f-2015a2262886	8ff1bc68-071e-4963-a3bd-4c3eb2e8731a	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x8f53fa77b2786c187e64c78b358cb8cf2f49f2df68048463078ece03677b3be9	e02c8f54-daa9-44a5-bae0-6a3c15b01fea	200	{"id":"e493db2d-5126-4512-a6fc-890cc30e66f5","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","state":"CAPTURED","sourceAccountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","destinationAccountId":"232333ea-eebf-4169-8f32-f8989d2a8ba6","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"d272da2a-f19c-4a20-a427-01cbb8e43895","captureTransactionId":"e02c8f54-daa9-44a5-bae0-6a3c15b01fea","expiresAt":"2026-12-26T23:30:03.642006Z","createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","closedBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","createdAt":"2026-12-25T23:30:03.684574Z","closedAt":"2026-12-25T23:30:03.752528Z"}	2026-12-25 23:30:03.752528+00	2026-12-25 23:30:03.752528+00	CAPTURE_HOLD	HOLD	e493db2d-5126-4512-a6fc-890cc30e66f5	/v1/holds/e493db2d-5126-4512-a6fc-890cc30e66f5
24a4b4fd-0f1a-464b-8e3f-2015a2262886	dc61ccc5-851a-40ef-889c-5737c37009d9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\xcbcf1c4d4014bef869820f63c504de8aa0d8917a2485b8ef8fbf091d70aa3b83	91571789-4190-4c11-b195-7f46a8b94a02	201	{"id":"ea2dab88-6e6b-4111-83e0-fff78b333d86","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","state":"AUTHORIZED","sourceAccountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","destinationAccountId":"232333ea-eebf-4169-8f32-f8989d2a8ba6","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"91571789-4190-4c11-b195-7f46a8b94a02","captureTransactionId":null,"expiresAt":"2026-12-26T23:30:03.803124Z","createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","closedBy":null,"createdAt":"2026-12-25T23:30:03.816649Z","closedAt":null}	2026-12-25 23:30:03.816649+00	2026-12-25 23:30:03.816649+00	AUTHORIZE_HOLD	HOLD	ea2dab88-6e6b-4111-83e0-fff78b333d86	/v1/holds/ea2dab88-6e6b-4111-83e0-fff78b333d86
24a4b4fd-0f1a-464b-8e3f-2015a2262886	acf288e1-5fa7-4cea-a3ab-5c79c3e333ae	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x102dda2e5d0319edc601a6b6717be9108e78cc591be343643cb2d98ce5b843fd	\N	200	{"id":"ea2dab88-6e6b-4111-83e0-fff78b333d86","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","state":"RELEASED","sourceAccountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","destinationAccountId":"232333ea-eebf-4169-8f32-f8989d2a8ba6","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"91571789-4190-4c11-b195-7f46a8b94a02","captureTransactionId":null,"expiresAt":"2026-12-26T23:30:03.803124Z","createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","closedBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","createdAt":"2026-12-25T23:30:03.816649Z","closedAt":"2026-12-25T23:30:03.861544Z"}	2026-12-25 23:30:03.861544+00	2026-12-25 23:30:03.861544+00	RELEASE_HOLD	HOLD	ea2dab88-6e6b-4111-83e0-fff78b333d86	/v1/holds/ea2dab88-6e6b-4111-83e0-fff78b333d86
24a4b4fd-0f1a-464b-8e3f-2015a2262886	8aa4effe-291c-44aa-9ecb-61bc9566eae3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x653c02d59371944ce656fba83b1c3d639ea5cdebef386587169da39e6852302a	67451d2e-5d10-4dbd-bd15-77377c6f471a	201	{"id":"d46e50e1-5a12-4808-995f-5fe2d9b5ffb7","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","state":"AUTHORIZED","sourceAccountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","destinationAccountId":"232333ea-eebf-4169-8f32-f8989d2a8ba6","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"67451d2e-5d10-4dbd-bd15-77377c6f471a","captureTransactionId":null,"expiresAt":"2026-12-26T23:30:03.881552Z","createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","closedBy":null,"createdAt":"2026-12-25T23:30:03.893820Z","closedAt":null}	2026-12-25 23:30:03.89382+00	2026-12-25 23:30:03.89382+00	AUTHORIZE_HOLD	HOLD	d46e50e1-5a12-4808-995f-5fe2d9b5ffb7	/v1/holds/d46e50e1-5a12-4808-995f-5fe2d9b5ffb7
24a4b4fd-0f1a-464b-8e3f-2015a2262886	4702bb8f-f059-440f-bf6c-5782304d615c	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x84f8898231fd6eb4ae334af1dbd29ae71201b3360ba4f004dfdf0fd0ba8c4286	beec0b2c-7023-4027-a6aa-8cad773cb7ab	201	{"id":"beec0b2c-7023-4027-a6aa-8cad773cb7ab","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-25T23:30:03.960437Z","bookingSeq":9,"createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"beec0b2c-7023-4027-a6aa-8cad773cb7ab","accountId":"c1224ef7-cd54-4077-a87e-2c237733a601","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"beec0b2c-7023-4027-a6aa-8cad773cb7ab","accountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-25 23:30:03.960437+00	2026-12-25 23:30:03.960437+00	POST_TRANSACTION	TRANSACTION	beec0b2c-7023-4027-a6aa-8cad773cb7ab	/v1/transactions/beec0b2c-7023-4027-a6aa-8cad773cb7ab
24a4b4fd-0f1a-464b-8e3f-2015a2262886	3088a470-f59f-4bf9-8c74-229cc6df138c	fb5fafb5-6f61-48ad-bed1-8fe029a21567	\\x490784be32e65738476669bfeddb41aefa3b1cc222a1ee8299a8dd636da4e277	1bc2b783-3646-4f8e-aad5-256e60bcba72	201	{"id":"089d0d92-8c5a-41c9-a516-9a12f709bd69","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","transactionId":"1bc2b783-3646-4f8e-aad5-256e60bcba72","sourceAccountId":"e7cc3843-3b7b-4ca5-b610-5f734d2b5fac","targetAccountId":"0cd95849-3a9a-4e8d-9494-f20e545f3a4c","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"24a4b4fd-0f1a-464b-8e3f-2015a2262886","createdAt":"2026-12-25T23:30:04.146772Z"}	2026-12-25 23:30:04.146772+00	2026-12-25 23:30:04.146772+00	CONVERT_FX	FX_CONVERSION	089d0d92-8c5a-41c9-a516-9a12f709bd69	/v1/fx-conversions/089d0d92-8c5a-41c9-a516-9a12f709bd69
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason) FROM stdin;
1ca072aa-4d08-4183-b550-fda638c5caf9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	transfer	2026-12-25 23:30:03.305086+00	2026-12-25 23:30:03.29132+00	1	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	STANDARD	\N	\N	\N
f6dcc444-ea6b-4a27-8988-252166a0b841	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	transfer	2026-12-25 23:30:03.485426+00	2026-12-25 23:30:03.480376+00	2	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	STANDARD	\N	\N	\N
2a707446-3cbe-429d-aefc-43ae1e3fbfc5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Reversal of f6dcc444-ea6b-4a27-8988-252166a0b841	2026-12-25 23:30:03.556338+00	2026-12-25 23:30:03.544773+00	3	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	REVERSAL	f6dcc444-ea6b-4a27-8988-252166a0b841	\N	\N
2785000d-44a7-49e8-bbbe-e8328875936c	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	\N	2026-12-25 23:30:03.611926+00	2026-12-25 23:30:03.604331+00	4	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	ADJUSTMENT	\N	f6dcc444-ea6b-4a27-8988-252166a0b841	bank fee correction
d272da2a-f19c-4a20-a427-01cbb8e43895	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ARCHIVED	\N	2026-12-25 23:30:03.692512+00	2026-12-25 23:30:03.684574+00	5	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
e02c8f54-daa9-44a5-bae0-6a3c15b01fea	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Capture of hold e493db2d-5126-4512-a6fc-890cc30e66f5	2026-12-25 23:30:03.757015+00	2026-12-25 23:30:03.752528+00	6	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_CAPTURE	\N	\N	\N
91571789-4190-4c11-b195-7f46a8b94a02	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ARCHIVED	\N	2026-12-25 23:30:03.821941+00	2026-12-25 23:30:03.816649+00	7	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
67451d2e-5d10-4dbd-bd15-77377c6f471a	fb5fafb5-6f61-48ad-bed1-8fe029a21567	PENDING	\N	2026-12-25 23:30:03.898292+00	2026-12-25 23:30:03.89382+00	8	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
beec0b2c-7023-4027-a6aa-8cad773cb7ab	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-25 23:30:03.960437+00	9	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	STANDARD	\N	\N	\N
1bc2b783-3646-4f8e-aad5-256e60bcba72	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	\N	2026-12-25 23:30:04.165858+00	2026-12-25 23:30:04.146772+00	10	24a4b4fd-0f1a-464b-8e3f-2015a2262886	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N
af4e1d2d-3089-4ce3-91d0-2368f183f916	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Capture of payment 1b3b1d93-cc82-47de-9369-278389efdd78	2026-12-25 23:30:04.530556+00	2026-12-25 23:30:04.51421+00	11	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
65ddc9c0-4b18-4070-91ac-72e93df31445	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Refund 18717ea0-165c-4ded-b806-3a7fb0336c7c of payment 1b3b1d93-cc82-47de-9369-278389efdd78	2026-12-25 23:30:04.749675+00	2026-12-25 23:30:04.734802+00	12	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	REFUND	\N	\N	\N
36895639-7594-45d5-858b-afbb0ace3c36	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Capture of payment 6fac1496-9a4a-4241-9cb9-0ed99206b45e	2026-12-25 23:30:04.908341+00	2026-12-25 23:30:04.900705+00	13	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
f970b9f8-b8ab-4423-90b5-2f02312d9ba9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Refund 731c1b13-7a57-46a7-ace2-ae56593d2e07 of payment 6fac1496-9a4a-4241-9cb9-0ed99206b45e	2026-12-25 23:30:05.013982+00	2026-12-25 23:30:05.007256+00	14	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	REFUND	\N	\N	\N
302e0c7d-ec99-426a-b9e9-2c76858d7253	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Capture of payment 7d83d7ce-93ae-4fda-997b-ca7956c3c395	2026-12-25 23:30:05.182048+00	2026-12-25 23:30:05.174637+00	15	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
83a06c35-0fbb-45f4-991c-d9a6ec976496	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ARCHIVED	Payment 9945000a-90c7-4b8c-912c-57b093de17e8	2026-12-25 23:30:05.538985+00	2026-12-25 23:30:05.525202+00	16	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
67529800-69b6-4c24-b3c1-85300e53e819	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Capture of hold 8a409db4-9cbe-45ca-8c0d-32e0439ce639	2026-12-25 23:30:05.575157+00	2026-12-25 23:30:05.566464+00	17	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_CAPTURE	\N	\N	\N
fcc92961-2bd3-425c-ac1f-fbe45ea29537	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Fee of hold capture 8a409db4-9cbe-45ca-8c0d-32e0439ce639	2026-12-25 23:30:05.56955+00	2026-12-25 23:30:05.566464+00	18	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	PAYMENT_FEE	\N	\N	\N
c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Refund b96ade08-623b-43c3-a715-86f9aadae8dd of payment 9945000a-90c7-4b8c-912c-57b093de17e8	2026-12-25 23:30:05.672164+00	2026-12-25 23:30:05.660795+00	19	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	REFUND	\N	\N	\N
34e5d3df-db33-4378-9a5e-6b335fc4f7cf	fb5fafb5-6f61-48ad-bed1-8fe029a21567	PENDING	Payment a4efd932-2182-4ebc-a137-4c5cc98e6254	2026-12-25 23:30:05.748134+00	2026-12-25 23:30:05.734497+00	20	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
47ed0899-291e-48ea-bed8-e202ae10e9c2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ARCHIVED	Payment 3a70ced0-7f66-4092-8056-9690ddcf19e0	2026-12-25 23:30:05.829077+00	2026-12-25 23:30:05.815651+00	21	24a4b4fd-0f1a-464b-8e3f-2015a2262886	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	POSTED	Settlement SIM-A USD 2026-12-25	2026-12-25 23:30:07.690947+00	2026-12-25 23:30:07.675134+00	22	00000000-0000-0000-0000-000000000000	settlement:ca5536a8-73fa-4779-a993-43f0feb3c9af	\N	SETTLEMENT	\N	\N	\N
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger-e7ef99ef-1d6d-4c6d-8981-ba66d98fd5f6	USD	2026-12-25 23:30:02.856105+00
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
d38f8377-4155-4410-812d-c6df4b689384	fb5fafb5-6f61-48ad-bed1-8fe029a21567	M1	Merchant one	USD	97a62b5c-9ab8-403c-87e0-0341135d2e02	290	30	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:03.012658+00
\.


--
-- Data for Name: outbox_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.outbox_events (id, seq, aggregate_type, aggregate_id, aggregate_version, ledger_id, source_table, source_id, topic, partition_key, event_type, schema_subject, payload_json, created_at, published_at, publish_attempts, last_error) FROM stdin;
4d4b7362-72ad-4f1d-86f7-349fde056290	1	LEDGER_TRANSACTION	1ca072aa-4d08-4183-b550-fda638c5caf9	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	1ca072aa-4d08-4183-b550-fda638c5caf9	ledgerline.ledger.transactions	1ca072aa-4d08-4183-b550-fda638c5caf9	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "3b50a74d-830a-436d-870b-ed42f6e64fc1", "direction": "DEBIT", "account_id": "c1224ef7-cd54-4077-a87e-2c237733a601", "amount_minor": 50000, "account_version": 1}, {"currency": "USD", "entry_id": "c02fc55a-c530-4429-9cb2-579dca1e0160", "direction": "CREDIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 50000, "account_version": 1}], "envelope": {"event_id": "4d4b7362-72ad-4f1d-86f7-349fde056290", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241403305086, "recorded_at": 1798241403417023, "aggregate_id": "1ca072aa-4d08-4183-b550-fda638c5caf9", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "1b9f2ae7-8cae-47e9-b2ef-2d7257b2b093", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 1, "description": {"string": "transfer"}, "effective_at": 1798241403305086, "transaction_id": "1ca072aa-4d08-4183-b550-fda638c5caf9", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:03.29132+00	\N	0	\N
5b29015f-eed0-46c4-b64f-46aa1fca3809	2	LEDGER_TRANSACTION	f6dcc444-ea6b-4a27-8988-252166a0b841	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	f6dcc444-ea6b-4a27-8988-252166a0b841	ledgerline.ledger.transactions	f6dcc444-ea6b-4a27-8988-252166a0b841	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "6cc6a8f4-2faa-4663-afc2-806cfe82b6e4", "direction": "DEBIT", "account_id": "c1224ef7-cd54-4077-a87e-2c237733a601", "amount_minor": 4000, "account_version": 2}, {"currency": "USD", "entry_id": "b55dc340-cc3f-458c-8bc7-0182dc9dc34e", "direction": "CREDIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 4000, "account_version": 2}], "envelope": {"event_id": "5b29015f-eed0-46c4-b64f-46aa1fca3809", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241403485426, "recorded_at": 1798241403498826, "aggregate_id": "f6dcc444-ea6b-4a27-8988-252166a0b841", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "32067530-859d-4311-a209-40038dad3967", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 2, "description": {"string": "transfer"}, "effective_at": 1798241403485426, "transaction_id": "f6dcc444-ea6b-4a27-8988-252166a0b841", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:03.480376+00	\N	0	\N
15f4d9ad-fc40-4b5c-8c0e-a9124f1d43c7	3	LEDGER_TRANSACTION	2a707446-3cbe-429d-aefc-43ae1e3fbfc5	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	2a707446-3cbe-429d-aefc-43ae1e3fbfc5	ledgerline.ledger.transactions	2a707446-3cbe-429d-aefc-43ae1e3fbfc5	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "4da6bc0c-e9df-43ad-9dd5-c9b090b2f8ea", "direction": "CREDIT", "account_id": "c1224ef7-cd54-4077-a87e-2c237733a601", "amount_minor": 4000, "account_version": 3}, {"currency": "USD", "entry_id": "4e314f9e-767c-428f-ba6a-1705bc130f53", "direction": "DEBIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 4000, "account_version": 3}], "envelope": {"event_id": "15f4d9ad-fc40-4b5c-8c0e-a9124f1d43c7", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241403556338, "recorded_at": 1798241403573038, "aggregate_id": "2a707446-3cbe-429d-aefc-43ae1e3fbfc5", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a23e31a1-1960-44c1-8812-58a694368ef5", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 3, "description": {"string": "Reversal of f6dcc444-ea6b-4a27-8988-252166a0b841"}, "effective_at": 1798241403556338, "transaction_id": "2a707446-3cbe-429d-aefc-43ae1e3fbfc5", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": {"string": "f6dcc444-ea6b-4a27-8988-252166a0b841"}}	2026-12-25 23:30:03.544773+00	\N	0	\N
ae42729a-3e3e-4951-b361-0306f291fca6	4	LEDGER_TRANSACTION	2785000d-44a7-49e8-bbbe-e8328875936c	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	2785000d-44a7-49e8-bbbe-e8328875936c	ledgerline.ledger.transactions	2785000d-44a7-49e8-bbbe-e8328875936c	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "bank fee correction"}, "entries": [{"currency": "USD", "entry_id": "c18d6248-311f-4d72-a275-504e0cb3b3e0", "direction": "DEBIT", "account_id": "9106e147-d056-4d62-b8f5-f816bfbe638f", "amount_minor": 10, "account_version": 1}, {"currency": "USD", "entry_id": "f35fcda4-efc1-4345-b643-00a0420ccd70", "direction": "CREDIT", "account_id": "ef2dd44d-e266-48da-9173-b0f85c91b776", "amount_minor": 10, "account_version": 1}], "envelope": {"event_id": "ae42729a-3e3e-4951-b361-0306f291fca6", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241403611926, "recorded_at": 1798241403627451, "aggregate_id": "2785000d-44a7-49e8-bbbe-e8328875936c", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "c6a3a996-f251-4d68-8104-f557fbb4bb66", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 4, "description": null, "effective_at": 1798241403611926, "transaction_id": "2785000d-44a7-49e8-bbbe-e8328875936c", "external_reference": null, "adjusts_transaction_id": {"string": "f6dcc444-ea6b-4a27-8988-252166a0b841"}, "reverses_transaction_id": null}	2026-12-25 23:30:03.604331+00	\N	0	\N
8cd56d5a-4d12-4c4e-bd7f-7ebdb1d1577a	5	LEDGER_TRANSACTION	e02c8f54-daa9-44a5-bae0-6a3c15b01fea	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	e02c8f54-daa9-44a5-bae0-6a3c15b01fea	ledgerline.ledger.transactions	e02c8f54-daa9-44a5-bae0-6a3c15b01fea	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "90a2e123-ea42-49d6-b792-7c944c080dc3", "direction": "DEBIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 900, "account_version": 6}, {"currency": "USD", "entry_id": "7613c8fa-9faa-4985-8b56-ff9b05cafd54", "direction": "CREDIT", "account_id": "232333ea-eebf-4169-8f32-f8989d2a8ba6", "amount_minor": 900, "account_version": 3}], "envelope": {"event_id": "8cd56d5a-4d12-4c4e-bd7f-7ebdb1d1577a", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241403757015, "recorded_at": 1798241403783264, "aggregate_id": "e02c8f54-daa9-44a5-bae0-6a3c15b01fea", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "38778f75-e5b8-4710-8f01-6c18af3f7854", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 6, "description": {"string": "Capture of hold e493db2d-5126-4512-a6fc-890cc30e66f5"}, "effective_at": 1798241403757015, "transaction_id": "e02c8f54-daa9-44a5-bae0-6a3c15b01fea", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:03.752528+00	\N	0	\N
c75b8e67-43d4-40dd-adfd-d5148818a777	6	LEDGER_TRANSACTION	beec0b2c-7023-4027-a6aa-8cad773cb7ab	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	beec0b2c-7023-4027-a6aa-8cad773cb7ab	ledgerline.ledger.transactions	beec0b2c-7023-4027-a6aa-8cad773cb7ab	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "d3ea3bd7-eef6-46c5-84b4-ca8678134bc9", "direction": "DEBIT", "account_id": "c1224ef7-cd54-4077-a87e-2c237733a601", "amount_minor": 2500, "account_version": 4}, {"currency": "USD", "entry_id": "6042368c-352e-4678-8fa7-da791287091e", "direction": "CREDIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 2500, "account_version": 10}], "envelope": {"event_id": "c75b8e67-43d4-40dd-adfd-d5148818a777", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1794355200000000, "recorded_at": 1798241403974500, "aggregate_id": "beec0b2c-7023-4027-a6aa-8cad773cb7ab", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "99077783-7d26-4a73-89af-d57ac9648ca9", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 9, "description": {"string": "transfer"}, "effective_at": 1794355200000000, "transaction_id": "beec0b2c-7023-4027-a6aa-8cad773cb7ab", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:03.960437+00	\N	0	\N
f25e8de0-4669-494d-a32c-83d93cd9fa6a	7	ACCOUNTING_PERIOD	e949f0cb-0bee-4491-8cab-c3a6b658522a	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	accounting_periods	e949f0cb-0bee-4491-8cab-c3a6b658522a	ledgerline.periods	e949f0cb-0bee-4491-8cab-c3a6b658522a	AccountingPeriodClosed	com.ledgerline.events.v1.AccountingPeriodClosed	{"ends_at": 1796083200000000, "envelope": {"event_id": "f25e8de0-4669-494d-a32c-83d93cd9fa6a", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "AccountingPeriodClosed", "occurred_at": 1798241404005989, "recorded_at": 1798241404021177, "aggregate_id": "e949f0cb-0bee-4491-8cab-c3a6b658522a", "aggregate_type": "ACCOUNTING_PERIOD", "correlation_id": "64bd2d00-4cc3-4e7b-bbbc-bd49a458b721", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798241404005989, "closed_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "period_id": "e949f0cb-0bee-4491-8cab-c3a6b658522a", "starts_at": 1793491200000000, "closing_balances": [{"currency": "USD", "account_id": "0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "232333ea-eebf-4169-8f32-f8989d2a8ba6", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "36054563-0908-4195-9959-d69742fd6997", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "62c38d4a-6622-4842-8911-99471fb52a65", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "78e7cff0-dd21-453e-b0d6-0f8e0ba57160", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "9106e147-d056-4d62-b8f5-f816bfbe638f", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "aa097607-906f-43fc-bb4a-6699ccb3ac1f", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "c1224ef7-cd54-4077-a87e-2c237733a601", "posted_debits_minor": 2500, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "e05ea326-a749-4782-b0cf-da2619e6ecd3", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "posted_debits_minor": 0, "posted_credits_minor": 2500}, {"currency": "USD", "account_id": "ef2dd44d-e266-48da-9173-b0f85c91b776", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "ef86b8da-92e8-4924-bd52-a8e9f409ad4b", "posted_debits_minor": 0, "posted_credits_minor": 0}]}	2026-12-25 23:30:03.998647+00	\N	0	\N
0d62b6d2-6756-4a99-88dd-ec1e4e9b1854	8	LEDGER_TRANSACTION	1bc2b783-3646-4f8e-aad5-256e60bcba72	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	1bc2b783-3646-4f8e-aad5-256e60bcba72	ledgerline.ledger.transactions	1bc2b783-3646-4f8e-aad5-256e60bcba72	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "FX_CONVERSION", "reason": null, "entries": [{"currency": "USD", "entry_id": "637452b9-c85b-4f70-bd2e-677eb1e4d13d", "direction": "DEBIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 1000, "account_version": 11}, {"currency": "USD", "entry_id": "14d4e7e3-6343-4ae1-a0ea-c49602478abf", "direction": "CREDIT", "account_id": "36054563-0908-4195-9959-d69742fd6997", "amount_minor": 1000, "account_version": 1}, {"currency": "EUR", "entry_id": "8b0074bf-bf4e-4a85-aea7-cf284e47ba39", "direction": "DEBIT", "account_id": "a85ffa17-9c49-4130-882d-13b4952a79bc", "amount_minor": 1084, "account_version": 1}, {"currency": "EUR", "entry_id": "dfc4c14b-52d7-4c22-95c8-2b49866e1408", "direction": "CREDIT", "account_id": "0cd95849-3a9a-4e8d-9494-f20e545f3a4c", "amount_minor": 1084, "account_version": 1}], "envelope": {"event_id": "0d62b6d2-6756-4a99-88dd-ec1e4e9b1854", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241404165858, "recorded_at": 1798241404180346, "aggregate_id": "1bc2b783-3646-4f8e-aad5-256e60bcba72", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "65d1d8b8-6616-43eb-85ee-527b4ed4617d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 10, "description": null, "effective_at": 1798241404165858, "transaction_id": "1bc2b783-3646-4f8e-aad5-256e60bcba72", "external_reference": {"string": "fx-upgrade"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:04.146772+00	\N	0	\N
7bf38718-5dc9-464b-bf1c-35004c8b0fb1	9	FX_CONVERSION	089d0d92-8c5a-41c9-a516-9a12f709bd69	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	fx_conversions	089d0d92-8c5a-41c9-a516-9a12f709bd69	ledgerline.fx	089d0d92-8c5a-41c9-a516-9a12f709bd69	FxConversionExecuted	com.ledgerline.events.v1.FxConversionExecuted	{"rate": "1.0845", "envelope": {"event_id": "7bf38718-5dc9-464b-bf1c-35004c8b0fb1", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "FxConversionExecuted", "occurred_at": 1798241404165858, "recorded_at": 1798241404192970, "aggregate_id": "089d0d92-8c5a-41c9-a516-9a12f709bd69", "aggregate_type": "FX_CONVERSION", "correlation_id": "65d1d8b8-6616-43eb-85ee-527b4ed4617d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "rate_source": "treasury-desk", "effective_at": 1798241404165858, "conversion_id": "089d0d92-8c5a-41c9-a516-9a12f709bd69", "rounding_mode": "HALF_EVEN", "residual_minor": "0.5", "transaction_id": "1bc2b783-3646-4f8e-aad5-256e60bcba72", "quote_reference": "quote-upgrade", "source_currency": "USD", "target_currency": "EUR", "source_account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "target_account_id": "0cd95849-3a9a-4e8d-9494-f20e545f3a4c", "source_amount_minor": 1000, "target_amount_minor": 1084, "unrounded_target_minor": "1084.5"}	2026-12-25 23:30:04.146772+00	\N	0	\N
9674f47c-4848-4ac6-9735-0d95c3d3b6b7	10	PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	a701def2-f990-4a9b-a0b8-7fa5018cf7b7	ledgerline.payments	1b3b1d93-cc82-47de-9369-278389efdd78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "9674f47c-4848-4ac6-9735-0d95c3d3b6b7", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404249550, "recorded_at": 1798241404276554, "aggregate_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "aggregate_type": "PAYMENT", "correlation_id": "20be00d6-635e-42da-8915-34f0f759f243", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798241404249550}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:04.24955+00	\N	0	\N
65b94881-1184-4817-8918-397aa034f80b	11	PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	ea88601e-0883-4de6-8171-b421a88079f9	ledgerline.payments	1b3b1d93-cc82-47de-9369-278389efdd78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "65b94881-1184-4817-8918-397aa034f80b", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404249550, "recorded_at": 1798241404329487, "aggregate_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "aggregate_type": "PAYMENT", "correlation_id": "20be00d6-635e-42da-8915-34f0f759f243", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZING", "attempt_id": {"string": "cd59f89e-8730-4c64-a1a4-ff6d8048410f"}, "payment_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798241404249550}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.24955+00	\N	0	\N
139ddb1d-d0db-41e8-a038-2a649867d80a	12	PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	b48f371e-224a-4bac-85b7-34896c4ad428	ledgerline.payments	1b3b1d93-cc82-47de-9369-278389efdd78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CALLBACK_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "139ddb1d-d0db-41e8-a038-2a649867d80a", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404419615, "recorded_at": 1798241404455193, "aggregate_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "aggregate_type": "PAYMENT", "correlation_id": "cb64dfe8-275d-4ff7-9cfe-7a7a6fa2d378", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "AUTHORIZED", "attempt_id": {"string": "cd59f89e-8730-4c64-a1a4-ff6d8048410f"}, "payment_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798241404249550}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.419615+00	\N	0	\N
ec892761-3b1a-4668-85da-d52f1d415201	13	PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	4	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	93bdbee7-23e6-4b3a-a9cd-6037c10324f4	ledgerline.payments	1b3b1d93-cc82-47de-9369-278389efdd78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ec892761-3b1a-4668-85da-d52f1d415201", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404474548, "recorded_at": 1798241404495918, "aggregate_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "aggregate_type": "PAYMENT", "correlation_id": "20be00d6-635e-42da-8915-34f0f759f243", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CAPTURING", "attempt_id": {"string": "c0f4aa5e-6d61-4095-b4ea-0e8714e52300"}, "payment_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798241404249550}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.474548+00	\N	0	\N
b267f2e3-1005-41f8-b730-9ee18866acbf	14	LEDGER_TRANSACTION	af4e1d2d-3089-4ce3-91d0-2368f183f916	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	af4e1d2d-3089-4ce3-91d0-2368f183f916	ledgerline.ledger.transactions	af4e1d2d-3089-4ce3-91d0-2368f183f916	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "36bb27ae-75d8-4577-951f-8222a1ba929b", "direction": "DEBIT", "account_id": "78e7cff0-dd21-453e-b0d6-0f8e0ba57160", "amount_minor": 10000, "account_version": 1}, {"currency": "USD", "entry_id": "4edc01ee-02c2-4416-a34f-8f229c55a88f", "direction": "CREDIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 9680, "account_version": 1}, {"currency": "USD", "entry_id": "8bb81efe-2611-4b72-bb82-9e79fc71f772", "direction": "CREDIT", "account_id": "0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c", "amount_minor": 320, "account_version": 1}], "envelope": {"event_id": "b267f2e3-1005-41f8-b730-9ee18866acbf", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241404530556, "recorded_at": 1798241404551487, "aggregate_id": "af4e1d2d-3089-4ce3-91d0-2368f183f916", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "20be00d6-635e-42da-8915-34f0f759f243", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 11, "description": {"string": "Capture of payment 1b3b1d93-cc82-47de-9369-278389efdd78"}, "effective_at": 1798241404530556, "transaction_id": "af4e1d2d-3089-4ce3-91d0-2368f183f916", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:04.51421+00	\N	0	\N
8726c846-b14b-4076-bb71-ff1c095bdd79	15	PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	7609e1bb-ea51-4b52-9a11-a03d23bd2f73	ledgerline.payments	1b3b1d93-cc82-47de-9369-278389efdd78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "8726c846-b14b-4076-bb71-ff1c095bdd79", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404514210, "recorded_at": 1798241404564538, "aggregate_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "aggregate_type": "PAYMENT", "correlation_id": "20be00d6-635e-42da-8915-34f0f759f243", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 320}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CAPTURED", "attempt_id": {"string": "c0f4aa5e-6d61-4095-b4ea-0e8714e52300"}, "payment_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "from_status": {"string": "CAPTURING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798241404249550}, "captured_amount_minor": {"long": 10000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.51421+00	\N	0	\N
beeec020-f86c-413f-b4b3-855eebbaf897	31	PAYMENT	7d83d7ce-93ae-4fda-997b-ca7956c3c395	4	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	d53f3244-6303-4a44-b185-7b7980924791	ledgerline.payments	7d83d7ce-93ae-4fda-997b-ca7956c3c395	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "beeec020-f86c-413f-b4b3-855eebbaf897", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405154151, "recorded_at": 1798241405165887, "aggregate_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "aggregate_type": "PAYMENT", "correlation_id": "8fcb7592-49a3-40ba-bd2e-16b37016114a", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CAPTURING", "attempt_id": {"string": "d51e5f88-b2bd-4fb3-b34c-90529268290f"}, "payment_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798241405072857}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.154151+00	\N	0	\N
1b7ddc01-6c9f-429a-a7c9-cdab4cb5806b	32	LEDGER_TRANSACTION	302e0c7d-ec99-426a-b9e9-2c76858d7253	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	302e0c7d-ec99-426a-b9e9-2c76858d7253	ledgerline.ledger.transactions	302e0c7d-ec99-426a-b9e9-2c76858d7253	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "d5196e9d-47a3-42bf-b6e1-058da23949f0", "direction": "DEBIT", "account_id": "78e7cff0-dd21-453e-b0d6-0f8e0ba57160", "amount_minor": 3500, "account_version": 5}, {"currency": "USD", "entry_id": "a73b122a-df53-407f-9ac6-bbfc3e299f60", "direction": "CREDIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 3368, "account_version": 5}, {"currency": "USD", "entry_id": "9106818e-eadd-46fc-a007-32e6e4da244c", "direction": "CREDIT", "account_id": "0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c", "amount_minor": 132, "account_version": 3}], "envelope": {"event_id": "1b7ddc01-6c9f-429a-a7c9-cdab4cb5806b", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241405182048, "recorded_at": 1798241405194496, "aggregate_id": "302e0c7d-ec99-426a-b9e9-2c76858d7253", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "8fcb7592-49a3-40ba-bd2e-16b37016114a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 15, "description": {"string": "Capture of payment 7d83d7ce-93ae-4fda-997b-ca7956c3c395"}, "effective_at": 1798241405182048, "transaction_id": "302e0c7d-ec99-426a-b9e9-2c76858d7253", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:05.174637+00	\N	0	\N
8316f33e-786b-4563-9c94-9a908b87e26c	33	PAYMENT	7d83d7ce-93ae-4fda-997b-ca7956c3c395	5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	acac3814-e9a1-4df3-a51c-aebcbc2f0eee	ledgerline.payments	7d83d7ce-93ae-4fda-997b-ca7956c3c395	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "8316f33e-786b-4563-9c94-9a908b87e26c", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405174637, "recorded_at": 1798241405202832, "aggregate_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "aggregate_type": "PAYMENT", "correlation_id": "8fcb7592-49a3-40ba-bd2e-16b37016114a", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 132}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CAPTURED", "attempt_id": {"string": "d51e5f88-b2bd-4fb3-b34c-90529268290f"}, "payment_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "from_status": {"string": "CAPTURING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798241405072857}, "captured_amount_minor": {"long": 3500}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.174637+00	\N	0	\N
0d62859c-eb7e-4c3b-99b3-fc2f8e1a971c	45	PAYMENT	9945000a-90c7-4b8c-912c-57b093de17e8	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	792944d4-1441-4e3d-9df2-1cd60c5bc054	ledgerline.payments	9945000a-90c7-4b8c-912c-57b093de17e8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "0d62859c-eb7e-4c3b-99b3-fc2f8e1a971c", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405525202, "recorded_at": 1798241405534345, "aggregate_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "aggregate_type": "PAYMENT", "correlation_id": "83f7036e-43e7-427e-84f6-7701166a8ed2", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798241405525202}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.525202+00	\N	0	\N
11dc37ea-ad4e-4a9a-ae05-9bb9c5ad6d9a	16	PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	6	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	6c4f91e2-1c18-429f-837c-2b5f9612c18a	ledgerline.payments	1b3b1d93-cc82-47de-9369-278389efdd78	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 3000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "11dc37ea-ad4e-4a9a-ae05-9bb9c5ad6d9a", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "RefundStatusChanged", "occurred_at": 1798241404685517, "recorded_at": 1798241404712894, "aggregate_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "aggregate_type": "PAYMENT", "correlation_id": "be2605e9-1e81-44f0-868a-0ea62f54f369", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 320}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "refund_id": "18717ea0-165c-4ded-b806-3a7fb0336c7c", "attempt_id": {"string": "0d4379ee-85fd-4c29-8314-8850ce8bd1ab"}, "payment_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 3000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798241404694712}, "external_reference": null, "payment_created_at": {"long": 1798241404249550}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.685517+00	\N	0	\N
c3fc3afa-df5f-4bfe-a4bf-5784d489aab7	17	LEDGER_TRANSACTION	65ddc9c0-4b18-4070-91ac-72e93df31445	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	65ddc9c0-4b18-4070-91ac-72e93df31445	ledgerline.ledger.transactions	65ddc9c0-4b18-4070-91ac-72e93df31445	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "d8b8fe05-eba5-4f59-9f96-a1acb20be02e", "direction": "DEBIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 3000, "account_version": 2}, {"currency": "USD", "entry_id": "e3201297-3b2e-4d4b-a700-111422edcf83", "direction": "CREDIT", "account_id": "78e7cff0-dd21-453e-b0d6-0f8e0ba57160", "amount_minor": 3000, "account_version": 2}], "envelope": {"event_id": "c3fc3afa-df5f-4bfe-a4bf-5784d489aab7", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241404749675, "recorded_at": 1798241404764537, "aggregate_id": "65ddc9c0-4b18-4070-91ac-72e93df31445", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "be2605e9-1e81-44f0-868a-0ea62f54f369", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 12, "description": {"string": "Refund 18717ea0-165c-4ded-b806-3a7fb0336c7c of payment 1b3b1d93-cc82-47de-9369-278389efdd78"}, "effective_at": 1798241404749675, "transaction_id": "65ddc9c0-4b18-4070-91ac-72e93df31445", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:04.734802+00	\N	0	\N
56eaf995-5e9d-44bc-975e-24f4e1ef42e5	18	PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	9ac36f7e-a953-4125-8b63-01af93ec8d34	ledgerline.payments	1b3b1d93-cc82-47de-9369-278389efdd78	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 3000}, "currency": "USD", "envelope": {"event_id": "56eaf995-5e9d-44bc-975e-24f4e1ef42e5", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "RefundStatusChanged", "occurred_at": 1798241404734802, "recorded_at": 1798241404779348, "aggregate_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "aggregate_type": "PAYMENT", "correlation_id": "be2605e9-1e81-44f0-868a-0ea62f54f369", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 320}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "refund_id": "18717ea0-165c-4ded-b806-3a7fb0336c7c", "attempt_id": {"string": "0d4379ee-85fd-4c29-8314-8850ce8bd1ab"}, "payment_id": "1b3b1d93-cc82-47de-9369-278389efdd78", "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 3000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798241404694712}, "external_reference": null, "payment_created_at": {"long": 1798241404249550}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": {"string": "65ddc9c0-4b18-4070-91ac-72e93df31445"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.734802+00	\N	0	\N
7c9aa69f-bdcc-4235-9f55-3a0e6d5415c0	19	PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	faf26109-57e3-4320-a0c1-f4f772504383	ledgerline.payments	6fac1496-9a4a-4241-9cb9-0ed99206b45e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7c9aa69f-bdcc-4235-9f55-3a0e6d5415c0", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404831441, "recorded_at": 1798241404840951, "aggregate_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "aggregate_type": "PAYMENT", "correlation_id": "8c841a9c-39bb-4c63-9e17-e410a39c5737", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241404831441}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:04.831441+00	\N	0	\N
dfc4668b-cf67-4d66-a584-f39a8fd0837f	20	PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	d8e410e8-2e12-4d6c-8e8b-b477507b57da	ledgerline.payments	6fac1496-9a4a-4241-9cb9-0ed99206b45e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "dfc4668b-cf67-4d66-a584-f39a8fd0837f", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404831441, "recorded_at": 1798241404852565, "aggregate_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "aggregate_type": "PAYMENT", "correlation_id": "8c841a9c-39bb-4c63-9e17-e410a39c5737", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZING", "attempt_id": {"string": "66b7719f-74f9-4038-85de-08abbbb20317"}, "payment_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241404831441}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.831441+00	\N	0	\N
9f397594-45c2-4ecf-b321-b1c83d64cfc4	21	PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	51e583e7-4dda-4433-8362-3c9d82243a86	ledgerline.payments	6fac1496-9a4a-4241-9cb9-0ed99206b45e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "9f397594-45c2-4ecf-b321-b1c83d64cfc4", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404863812, "recorded_at": 1798241404873763, "aggregate_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "aggregate_type": "PAYMENT", "correlation_id": "8c841a9c-39bb-4c63-9e17-e410a39c5737", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZED", "attempt_id": {"string": "66b7719f-74f9-4038-85de-08abbbb20317"}, "payment_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241404831441}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.863812+00	\N	0	\N
b69d545b-189d-459e-9706-b2bb3d757793	22	PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	4	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	eb5df8c9-1dbf-4940-8d93-c3e3ac12baf1	ledgerline.payments	6fac1496-9a4a-4241-9cb9-0ed99206b45e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b69d545b-189d-459e-9706-b2bb3d757793", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404880511, "recorded_at": 1798241404891598, "aggregate_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "aggregate_type": "PAYMENT", "correlation_id": "8c841a9c-39bb-4c63-9e17-e410a39c5737", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CAPTURING", "attempt_id": {"string": "68fc47fb-4b8f-4226-980e-cd5cb615795c"}, "payment_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241404831441}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.880511+00	\N	0	\N
ac8735bb-560e-4d16-ae19-a9a970f86eb7	23	LEDGER_TRANSACTION	36895639-7594-45d5-858b-afbb0ace3c36	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	36895639-7594-45d5-858b-afbb0ace3c36	ledgerline.ledger.transactions	36895639-7594-45d5-858b-afbb0ace3c36	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "772e7630-9c0b-4109-9c61-f92c88cb7352", "direction": "DEBIT", "account_id": "78e7cff0-dd21-453e-b0d6-0f8e0ba57160", "amount_minor": 2000, "account_version": 3}, {"currency": "USD", "entry_id": "a106a7c4-dab6-426b-9ec0-78c624e6e0ef", "direction": "CREDIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 1912, "account_version": 3}, {"currency": "USD", "entry_id": "6109862e-75b8-47af-8cee-b42b77771281", "direction": "CREDIT", "account_id": "0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c", "amount_minor": 88, "account_version": 2}], "envelope": {"event_id": "ac8735bb-560e-4d16-ae19-a9a970f86eb7", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241404908341, "recorded_at": 1798241404920243, "aggregate_id": "36895639-7594-45d5-858b-afbb0ace3c36", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "8c841a9c-39bb-4c63-9e17-e410a39c5737", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 13, "description": {"string": "Capture of payment 6fac1496-9a4a-4241-9cb9-0ed99206b45e"}, "effective_at": 1798241404908341, "transaction_id": "36895639-7594-45d5-858b-afbb0ace3c36", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:04.900705+00	\N	0	\N
d7c2addb-7808-4f0b-abc2-067502c5cab9	24	PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	3bfa6604-8d56-4726-992d-6e8aa14972f5	ledgerline.payments	6fac1496-9a4a-4241-9cb9-0ed99206b45e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d7c2addb-7808-4f0b-abc2-067502c5cab9", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241404900705, "recorded_at": 1798241404928097, "aggregate_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "aggregate_type": "PAYMENT", "correlation_id": "8c841a9c-39bb-4c63-9e17-e410a39c5737", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 88}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CAPTURED", "attempt_id": {"string": "68fc47fb-4b8f-4226-980e-cd5cb615795c"}, "payment_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "from_status": {"string": "CAPTURING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241404831441}, "captured_amount_minor": {"long": 2000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.900705+00	\N	0	\N
144b41ce-e6c6-4f55-b51d-927c79f7cc8c	25	PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	6	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	8afc8dfe-f4da-41a3-8135-cac71c1ef460	ledgerline.payments	6fac1496-9a4a-4241-9cb9-0ed99206b45e	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 2000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "144b41ce-e6c6-4f55-b51d-927c79f7cc8c", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "RefundStatusChanged", "occurred_at": 1798241404986510, "recorded_at": 1798241404997271, "aggregate_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "aggregate_type": "PAYMENT", "correlation_id": "53c96808-a9e8-4171-a443-351a0d2c980e", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 88}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "refund_id": "731c1b13-7a57-46a7-ace2-ae56593d2e07", "attempt_id": {"string": "b2280160-7720-4476-b356-8aca6a0f2483"}, "payment_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798241404989159}, "external_reference": null, "payment_created_at": {"long": 1798241404831441}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:04.98651+00	\N	0	\N
9740096d-fa85-48fc-a7b5-795b78113012	26	LEDGER_TRANSACTION	f970b9f8-b8ab-4423-90b5-2f02312d9ba9	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	f970b9f8-b8ab-4423-90b5-2f02312d9ba9	ledgerline.ledger.transactions	f970b9f8-b8ab-4423-90b5-2f02312d9ba9	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "6324e28c-5307-4659-a29f-e30b1ee09f7c", "direction": "DEBIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 2000, "account_version": 4}, {"currency": "USD", "entry_id": "10a758ef-ae7e-45bd-974e-d5ef5fcb6e51", "direction": "CREDIT", "account_id": "78e7cff0-dd21-453e-b0d6-0f8e0ba57160", "amount_minor": 2000, "account_version": 4}], "envelope": {"event_id": "9740096d-fa85-48fc-a7b5-795b78113012", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241405013982, "recorded_at": 1798241405024221, "aggregate_id": "f970b9f8-b8ab-4423-90b5-2f02312d9ba9", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "53c96808-a9e8-4171-a443-351a0d2c980e", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 14, "description": {"string": "Refund 731c1b13-7a57-46a7-ace2-ae56593d2e07 of payment 6fac1496-9a4a-4241-9cb9-0ed99206b45e"}, "effective_at": 1798241405013982, "transaction_id": "f970b9f8-b8ab-4423-90b5-2f02312d9ba9", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:05.007256+00	\N	0	\N
033fd0c4-0776-4b48-ba0a-b7c520aa48ff	27	PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	7	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	81fff3f4-a1c3-4584-bae1-db961b1af922	ledgerline.payments	6fac1496-9a4a-4241-9cb9-0ed99206b45e	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 2000}, "currency": "USD", "envelope": {"event_id": "033fd0c4-0776-4b48-ba0a-b7c520aa48ff", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "RefundStatusChanged", "occurred_at": 1798241405007256, "recorded_at": 1798241405032420, "aggregate_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "aggregate_type": "PAYMENT", "correlation_id": "53c96808-a9e8-4171-a443-351a0d2c980e", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 88}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "refund_id": "731c1b13-7a57-46a7-ace2-ae56593d2e07", "attempt_id": {"string": "b2280160-7720-4476-b356-8aca6a0f2483"}, "payment_id": "6fac1496-9a4a-4241-9cb9-0ed99206b45e", "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "refund_status": "SUCCEEDED", "payment_status": "REFUNDED", "refund_created_at": {"long": 1798241404989159}, "external_reference": null, "payment_created_at": {"long": 1798241404831441}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": {"string": "f970b9f8-b8ab-4423-90b5-2f02312d9ba9"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.007256+00	\N	0	\N
7e1b9d91-7cf2-4ad1-8d26-5d21afb10417	28	PAYMENT	7d83d7ce-93ae-4fda-997b-ca7956c3c395	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	2c84347f-133e-4df3-8f60-2154e9ec84aa	ledgerline.payments	7d83d7ce-93ae-4fda-997b-ca7956c3c395	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7e1b9d91-7cf2-4ad1-8d26-5d21afb10417", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405072857, "recorded_at": 1798241405080661, "aggregate_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "aggregate_type": "PAYMENT", "correlation_id": "1bab6704-1d9d-437f-bc8c-6899785f8a16", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798241405072857}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.072857+00	\N	0	\N
a02d6a6a-4e0f-4765-b6e1-f4cf4a322656	29	PAYMENT	7d83d7ce-93ae-4fda-997b-ca7956c3c395	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	9070c091-a38b-4c35-b84d-e678ebbecc10	ledgerline.payments	7d83d7ce-93ae-4fda-997b-ca7956c3c395	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a02d6a6a-4e0f-4765-b6e1-f4cf4a322656", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405072857, "recorded_at": 1798241405091490, "aggregate_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "aggregate_type": "PAYMENT", "correlation_id": "1bab6704-1d9d-437f-bc8c-6899785f8a16", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZING", "attempt_id": {"string": "c12a6dfa-9436-40b9-873a-cbf07400951f"}, "payment_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798241405072857}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.072857+00	\N	0	\N
265ec81e-758f-4cfa-8667-be7347db43ff	30	PAYMENT	7d83d7ce-93ae-4fda-997b-ca7956c3c395	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	373f2222-812d-48ca-ab87-5712ce2de4eb	ledgerline.payments	7d83d7ce-93ae-4fda-997b-ca7956c3c395	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "265ec81e-758f-4cfa-8667-be7347db43ff", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405100385, "recorded_at": 1798241405108556, "aggregate_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "aggregate_type": "PAYMENT", "correlation_id": "1bab6704-1d9d-437f-bc8c-6899785f8a16", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZED", "attempt_id": {"string": "c12a6dfa-9436-40b9-873a-cbf07400951f"}, "payment_id": "7d83d7ce-93ae-4fda-997b-ca7956c3c395", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798241405072857}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.100385+00	\N	0	\N
c2e51bbb-f774-470b-af52-ff3947e6d6d8	34	PAYMENT	5f46ccb2-bda8-4166-9403-1b70d04b58e9	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	e5dd5a7f-9dc6-4199-ab16-687d7781ee1d	ledgerline.payments	5f46ccb2-bda8-4166-9403-1b70d04b58e9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c2e51bbb-f774-470b-af52-ff3947e6d6d8", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405246353, "recorded_at": 1798241405253375, "aggregate_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "aggregate_type": "PAYMENT", "correlation_id": "25686d50-0d0b-4970-888f-879c3e101400", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798241405246353}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.246353+00	\N	0	\N
faf882aa-dfbe-4815-8775-14f636e26e0a	35	PAYMENT	5f46ccb2-bda8-4166-9403-1b70d04b58e9	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	94d09750-405e-48b9-be0a-d221836a5fc4	ledgerline.payments	5f46ccb2-bda8-4166-9403-1b70d04b58e9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "faf882aa-dfbe-4815-8775-14f636e26e0a", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405246353, "recorded_at": 1798241405261826, "aggregate_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "aggregate_type": "PAYMENT", "correlation_id": "25686d50-0d0b-4970-888f-879c3e101400", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZING", "attempt_id": {"string": "6e3b15fe-8b51-4964-86a3-fdaf3ff5ac72"}, "payment_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798241405246353}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.246353+00	\N	0	\N
66e4012d-694e-45d5-89c7-3888378a3c66	36	PAYMENT	5f46ccb2-bda8-4166-9403-1b70d04b58e9	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	63424b73-9a0a-498a-bbb8-ee83845da399	ledgerline.payments	5f46ccb2-bda8-4166-9403-1b70d04b58e9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "66e4012d-694e-45d5-89c7-3888378a3c66", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405270696, "recorded_at": 1798241405277938, "aggregate_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "aggregate_type": "PAYMENT", "correlation_id": "25686d50-0d0b-4970-888f-879c3e101400", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZED", "attempt_id": {"string": "6e3b15fe-8b51-4964-86a3-fdaf3ff5ac72"}, "payment_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798241405246353}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.270696+00	\N	0	\N
d5af74bf-6e07-44fc-9911-c99a041ddd86	37	PAYMENT	5f46ccb2-bda8-4166-9403-1b70d04b58e9	4	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	91721122-71f0-4472-af48-86faea22860d	ledgerline.payments	5f46ccb2-bda8-4166-9403-1b70d04b58e9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d5af74bf-6e07-44fc-9911-c99a041ddd86", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405321718, "recorded_at": 1798241405331007, "aggregate_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "aggregate_type": "PAYMENT", "correlation_id": "695df385-9f19-4acd-a308-d81ce8395981", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CANCELING", "attempt_id": {"string": "cac3105e-92e6-44a6-9b95-bd7ce2169803"}, "payment_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798241405246353}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.321718+00	\N	0	\N
7b926303-e09a-4a95-9bc9-ef7acb340e8b	38	PAYMENT	5f46ccb2-bda8-4166-9403-1b70d04b58e9	5	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	15991c52-a6c6-48fc-af83-df2b61d6a4bf	ledgerline.payments	5f46ccb2-bda8-4166-9403-1b70d04b58e9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7b926303-e09a-4a95-9bc9-ef7acb340e8b", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405340588, "recorded_at": 1798241405348344, "aggregate_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "aggregate_type": "PAYMENT", "correlation_id": "695df385-9f19-4acd-a308-d81ce8395981", "schema_version": 1, "aggregate_version": 5}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CANCELED", "attempt_id": {"string": "cac3105e-92e6-44a6-9b95-bd7ce2169803"}, "payment_id": "5f46ccb2-bda8-4166-9403-1b70d04b58e9", "from_status": {"string": "CANCELING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798241405246353}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.340588+00	\N	0	\N
503c1451-435a-408f-8f72-794467a06e23	39	PAYMENT	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	ce3af02d-75c3-4826-bee8-0eeb0b3c40dc	ledgerline.payments	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "503c1451-435a-408f-8f72-794467a06e23", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405384989, "recorded_at": 1798241405392215, "aggregate_id": "f7d3af8d-1dcf-4d3f-9792-ab004368cd10", "aggregate_type": "PAYMENT", "correlation_id": "206e0fd9-6518-4759-9e20-9353ba974bf6", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "f7d3af8d-1dcf-4d3f-9792-ab004368cd10", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798241405384989}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.384989+00	\N	0	\N
b0a6dbb9-6a1e-48a8-8c86-6480bccf6c75	40	PAYMENT	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	e8a95e49-4eb0-4d4b-a1fd-c7387a5d0af9	ledgerline.payments	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b0a6dbb9-6a1e-48a8-8c86-6480bccf6c75", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405384989, "recorded_at": 1798241405401767, "aggregate_id": "f7d3af8d-1dcf-4d3f-9792-ab004368cd10", "aggregate_type": "PAYMENT", "correlation_id": "206e0fd9-6518-4759-9e20-9353ba974bf6", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZING", "attempt_id": {"string": "7407a3ed-261f-43c7-b1ee-0528307357f2"}, "payment_id": "f7d3af8d-1dcf-4d3f-9792-ab004368cd10", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798241405384989}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.384989+00	\N	0	\N
5bf535e4-8320-43a5-8953-40eac1328df9	41	PAYMENT	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	35ab84da-4bf4-4981-8631-23f6b1343ea9	ledgerline.payments	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5bf535e4-8320-43a5-8953-40eac1328df9", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405409833, "recorded_at": 1798241405417708, "aggregate_id": "f7d3af8d-1dcf-4d3f-9792-ab004368cd10", "aggregate_type": "PAYMENT", "correlation_id": "206e0fd9-6518-4759-9e20-9353ba974bf6", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZED", "attempt_id": {"string": "7407a3ed-261f-43c7-b1ee-0528307357f2"}, "payment_id": "f7d3af8d-1dcf-4d3f-9792-ab004368cd10", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798241405384989}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.409833+00	\N	0	\N
950f9d20-fb09-41a6-a41d-649518268215	42	PAYMENT	f549dc39-c594-4f19-a073-6e6d217b2180	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	a49847fc-c21b-421e-a470-7839549c3972	ledgerline.payments	f549dc39-c594-4f19-a073-6e6d217b2180	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "950f9d20-fb09-41a6-a41d-649518268215", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405455649, "recorded_at": 1798241405463197, "aggregate_id": "f549dc39-c594-4f19-a073-6e6d217b2180", "aggregate_type": "PAYMENT", "correlation_id": "5261918b-af35-4675-883b-4e77e5803505", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "f549dc39-c594-4f19-a073-6e6d217b2180", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241405455649}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.455649+00	\N	0	\N
ebfeb36e-7e96-4d6e-8d43-094f3245fd4d	43	PAYMENT	f549dc39-c594-4f19-a073-6e6d217b2180	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	117f085a-8551-4bd9-9e8c-604f059cd8cd	ledgerline.payments	f549dc39-c594-4f19-a073-6e6d217b2180	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ebfeb36e-7e96-4d6e-8d43-094f3245fd4d", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405455649, "recorded_at": 1798241405473121, "aggregate_id": "f549dc39-c594-4f19-a073-6e6d217b2180", "aggregate_type": "PAYMENT", "correlation_id": "5261918b-af35-4675-883b-4e77e5803505", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZING", "attempt_id": {"string": "4e082fea-aa17-4d16-9d31-7f610e537e61"}, "payment_id": "f549dc39-c594-4f19-a073-6e6d217b2180", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241405455649}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.455649+00	\N	0	\N
da5ab35c-fde3-42eb-9077-5558487c4f1c	44	PAYMENT	f549dc39-c594-4f19-a073-6e6d217b2180	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	202b5b9e-8f49-4fee-bc86-51c8ceb102e0	ledgerline.payments	f549dc39-c594-4f19-a073-6e6d217b2180	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_DECLINED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "da5ab35c-fde3-42eb-9077-5558487c4f1c", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405481977, "recorded_at": 1798241405489698, "aggregate_id": "f549dc39-c594-4f19-a073-6e6d217b2180", "aggregate_type": "PAYMENT", "correlation_id": "5261918b-af35-4675-883b-4e77e5803505", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "DECLINED", "attempt_id": {"string": "4e082fea-aa17-4d16-9d31-7f610e537e61"}, "payment_id": "f549dc39-c594-4f19-a073-6e6d217b2180", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798241405455649}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 23:30:05.481977+00	\N	0	\N
4d162cfc-0517-402b-aec3-98f0f4a1cdd3	50	LEDGER_TRANSACTION	c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa	ledgerline.ledger.transactions	c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "1c43a35a-f734-4c97-a6bc-29736718a7a8", "direction": "DEBIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 1000, "account_version": 10}, {"currency": "USD", "entry_id": "4ea2cd3f-af8a-45af-9412-b867aa01b22b", "direction": "CREDIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 1000, "account_version": 15}], "envelope": {"event_id": "4d162cfc-0517-402b-aec3-98f0f4a1cdd3", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241405672164, "recorded_at": 1798241405681526, "aggregate_id": "c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "71008870-a51d-4dd6-97a5-4e36cb3afdf5", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 19, "description": {"string": "Refund b96ade08-623b-43c3-a715-86f9aadae8dd of payment 9945000a-90c7-4b8c-912c-57b093de17e8"}, "effective_at": 1798241405672164, "transaction_id": "c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:05.660795+00	\N	0	\N
c78e014b-0fd3-4c50-9f94-0a2036d739a9	51	PAYMENT	9945000a-90c7-4b8c-912c-57b093de17e8	4	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	531c6506-aaed-4a45-ac55-30b181c31632	ledgerline.payments	9945000a-90c7-4b8c-912c-57b093de17e8	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "WALLET_REFUND_SUCCEEDED", "method": "WALLET", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 1000}, "currency": "USD", "envelope": {"event_id": "c78e014b-0fd3-4c50-9f94-0a2036d739a9", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "RefundStatusChanged", "occurred_at": 1798241405660795, "recorded_at": 1798241405688963, "aggregate_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "aggregate_type": "PAYMENT", "correlation_id": "71008870-a51d-4dd6-97a5-4e36cb3afdf5", "schema_version": 1, "aggregate_version": 4}, "fee_minor": {"long": 146}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "refund_id": "b96ade08-623b-43c3-a715-86f9aadae8dd", "attempt_id": null, "payment_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 1000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798241405663038}, "external_reference": null, "payment_created_at": {"long": 1798241405525202}, "from_payment_status": "CAPTURED", "payment_amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "refund_transaction_id": {"string": "c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa"}, "processor_integration_code": null}	2026-12-25 23:30:05.660795+00	\N	0	\N
a1f418f9-3f6d-4ecc-99ea-870d4f3fc4e2	46	PAYMENT	9945000a-90c7-4b8c-912c-57b093de17e8	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	9eb6b27f-965f-494e-9b06-64a321cf0693	ledgerline.payments	9945000a-90c7-4b8c-912c-57b093de17e8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a1f418f9-3f6d-4ecc-99ea-870d4f3fc4e2", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405525202, "recorded_at": 1798241405560427, "aggregate_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "aggregate_type": "PAYMENT", "correlation_id": "83f7036e-43e7-427e-84f6-7701166a8ed2", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798241405525202}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.525202+00	\N	0	\N
32e9545f-26ad-4a1d-92e3-b6b9041c943f	47	LEDGER_TRANSACTION	67529800-69b6-4c24-b3c1-85300e53e819	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	67529800-69b6-4c24-b3c1-85300e53e819	ledgerline.ledger.transactions	67529800-69b6-4c24-b3c1-85300e53e819	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "60529cad-2536-48e8-ae1e-6f15f906921a", "direction": "DEBIT", "account_id": "e7cc3843-3b7b-4ca5-b610-5f734d2b5fac", "amount_minor": 4000, "account_version": 14}, {"currency": "USD", "entry_id": "be3d2793-62d8-42d0-a735-5ce21fa8195a", "direction": "CREDIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 4000, "account_version": 8}], "envelope": {"event_id": "32e9545f-26ad-4a1d-92e3-b6b9041c943f", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241405575157, "recorded_at": 1798241405593547, "aggregate_id": "67529800-69b6-4c24-b3c1-85300e53e819", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "83f7036e-43e7-427e-84f6-7701166a8ed2", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 17, "description": {"string": "Capture of hold 8a409db4-9cbe-45ca-8c0d-32e0439ce639"}, "effective_at": 1798241405575157, "transaction_id": "67529800-69b6-4c24-b3c1-85300e53e819", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:05.566464+00	\N	0	\N
d3eba84f-e478-4420-a402-f3f12440d599	48	LEDGER_TRANSACTION	fcc92961-2bd3-425c-ac1f-fbe45ea29537	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	fcc92961-2bd3-425c-ac1f-fbe45ea29537	ledgerline.ledger.transactions	fcc92961-2bd3-425c-ac1f-fbe45ea29537	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "7b7934d8-c372-4100-afd0-02374af16778", "direction": "DEBIT", "account_id": "97a62b5c-9ab8-403c-87e0-0341135d2e02", "amount_minor": 146, "account_version": 9}, {"currency": "USD", "entry_id": "d823d144-6d27-45c4-b713-11b02a031b32", "direction": "CREDIT", "account_id": "0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c", "amount_minor": 146, "account_version": 4}], "envelope": {"event_id": "d3eba84f-e478-4420-a402-f3f12440d599", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241405569550, "recorded_at": 1798241405612088, "aggregate_id": "fcc92961-2bd3-425c-ac1f-fbe45ea29537", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "83f7036e-43e7-427e-84f6-7701166a8ed2", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "booking_seq": 18, "description": {"string": "Fee of hold capture 8a409db4-9cbe-45ca-8c0d-32e0439ce639"}, "effective_at": 1798241405569550, "transaction_id": "fcc92961-2bd3-425c-ac1f-fbe45ea29537", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:05.566464+00	\N	0	\N
ade7b0bb-548f-4745-ad7a-47a661fddf37	49	PAYMENT	9945000a-90c7-4b8c-912c-57b093de17e8	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	e46956c0-6b74-4908-9975-3d08288f8295	ledgerline.payments	9945000a-90c7-4b8c-912c-57b093de17e8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_CAPTURED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ade7b0bb-548f-4745-ad7a-47a661fddf37", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405566464, "recorded_at": 1798241405619041, "aggregate_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "aggregate_type": "PAYMENT", "correlation_id": "83f7036e-43e7-427e-84f6-7701166a8ed2", "schema_version": 1, "aggregate_version": 3}, "fee_minor": {"long": 146}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CAPTURED", "attempt_id": null, "payment_id": "9945000a-90c7-4b8c-912c-57b093de17e8", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798241405525202}, "captured_amount_minor": {"long": 4000}, "processor_integration_code": null}	2026-12-25 23:30:05.566464+00	\N	0	\N
ead633bb-be50-4573-be92-9f5691cca019	52	PAYMENT	a4efd932-2182-4ebc-a137-4c5cc98e6254	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	3aec7530-7083-49b1-b614-cd8084799e4e	ledgerline.payments	a4efd932-2182-4ebc-a137-4c5cc98e6254	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ead633bb-be50-4573-be92-9f5691cca019", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405734497, "recorded_at": 1798241405743368, "aggregate_id": "a4efd932-2182-4ebc-a137-4c5cc98e6254", "aggregate_type": "PAYMENT", "correlation_id": "293b3d74-89cd-4428-921a-8f7affa80b6f", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "a4efd932-2182-4ebc-a137-4c5cc98e6254", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798241405734497}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.734497+00	\N	0	\N
10bb1aa6-63ff-4262-a1c0-24743ddb7ac1	53	PAYMENT	a4efd932-2182-4ebc-a137-4c5cc98e6254	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	af0c41ac-1b04-4fef-94e0-00389409b749	ledgerline.payments	a4efd932-2182-4ebc-a137-4c5cc98e6254	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "10bb1aa6-63ff-4262-a1c0-24743ddb7ac1", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405734497, "recorded_at": 1798241405775889, "aggregate_id": "a4efd932-2182-4ebc-a137-4c5cc98e6254", "aggregate_type": "PAYMENT", "correlation_id": "293b3d74-89cd-4428-921a-8f7affa80b6f", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "a4efd932-2182-4ebc-a137-4c5cc98e6254", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798241405734497}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.734497+00	\N	0	\N
66ac09a4-1077-47fc-b96e-f386daea2ee2	54	PAYMENT	3a70ced0-7f66-4092-8056-9690ddcf19e0	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	618c89cb-e362-46bb-81f2-52d8467bc3eb	ledgerline.payments	3a70ced0-7f66-4092-8056-9690ddcf19e0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "66ac09a4-1077-47fc-b96e-f386daea2ee2", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405815651, "recorded_at": 1798241405824202, "aggregate_id": "3a70ced0-7f66-4092-8056-9690ddcf19e0", "aggregate_type": "PAYMENT", "correlation_id": "85b10397-06d0-43f6-b00e-be02b5d0033a", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CREATED", "attempt_id": null, "payment_id": "3a70ced0-7f66-4092-8056-9690ddcf19e0", "from_status": null, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798241405815651}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.815651+00	\N	0	\N
ac0d034b-561e-4554-bf49-6ad9f3da963f	55	PAYMENT	3a70ced0-7f66-4092-8056-9690ddcf19e0	2	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	02e81898-ca66-4381-b0e7-f29524642d09	ledgerline.payments	3a70ced0-7f66-4092-8056-9690ddcf19e0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ac0d034b-561e-4554-bf49-6ad9f3da963f", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405815651, "recorded_at": 1798241405846101, "aggregate_id": "3a70ced0-7f66-4092-8056-9690ddcf19e0", "aggregate_type": "PAYMENT", "correlation_id": "85b10397-06d0-43f6-b00e-be02b5d0033a", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "3a70ced0-7f66-4092-8056-9690ddcf19e0", "from_status": {"string": "CREATED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798241405815651}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.815651+00	\N	0	\N
3e6f94ad-63de-48e6-8162-ea56014bb6c4	57	LEDGER_TRANSACTION	4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ledger_transactions	4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	ledgerline.ledger.transactions	4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "SETTLEMENT", "reason": null, "entries": [{"currency": "USD", "entry_id": "c3ccb43e-f42c-4acf-8fa9-45324eb82a25", "direction": "CREDIT", "account_id": "78e7cff0-dd21-453e-b0d6-0f8e0ba57160", "amount_minor": 10500, "account_version": 6}, {"currency": "USD", "entry_id": "5194ab26-8fcc-41a4-8dda-2ea055380ed6", "direction": "DEBIT", "account_id": "e05ea326-a749-4782-b0cf-da2619e6ecd3", "amount_minor": 10238, "account_version": 1}, {"currency": "USD", "entry_id": "25e1ad83-4f28-4ac6-a420-40f86b654668", "direction": "DEBIT", "account_id": "ef86b8da-92e8-4924-bd52-a8e9f409ad4b", "amount_minor": 262, "account_version": 1}], "envelope": {"event_id": "3e6f94ad-63de-48e6-8162-ea56014bb6c4", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "LedgerTransactionPosted", "occurred_at": 1798241407690947, "recorded_at": 1798241407701742, "aggregate_id": "4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "8a5b382b-90e4-4479-a8f4-94d4df0993cc", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 22, "description": {"string": "Settlement SIM-A USD 2026-12-25"}, "effective_at": 1798241407690947, "transaction_id": "4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7", "external_reference": {"string": "settlement:ca5536a8-73fa-4779-a993-43f0feb3c9af"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 23:30:07.675134+00	\N	0	\N
74dd6e97-e6ee-4932-aa15-d09548a0cbf2	58	SETTLEMENT_BATCH	ca5536a8-73fa-4779-a993-43f0feb3c9af	1	fb5fafb5-6f61-48ad-bed1-8fe029a21567	settlement_batches	ca5536a8-73fa-4779-a993-43f0feb3c9af	ledgerline.settlement	ca5536a8-73fa-4779-a993-43f0feb3c9af	SettlementBatchClosed	com.ledgerline.events.v1.SettlementBatchClosed	{"batch_id": "ca5536a8-73fa-4779-a993-43f0feb3c9af", "currency": "USD", "envelope": {"event_id": "74dd6e97-e6ee-4932-aa15-d09548a0cbf2", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "SettlementBatchClosed", "occurred_at": 1798241407690947, "recorded_at": 1798241407710064, "aggregate_id": "ca5536a8-73fa-4779-a993-43f0feb3c9af", "aggregate_type": "SETTLEMENT_BATCH", "correlation_id": "5e7ec351-28cb-4a1d-912f-35c629eb5e49", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798241407690947, "closed_by": "00000000-0000-0000-0000-000000000000", "fee_minor": 262, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "net_minor": 10238, "item_count": 5, "gross_minor": 10500, "processor_id": "2de8642f-8f44-4d7d-8de3-df63d3bbdf2f", "late_item_count": 0, "settlement_date": 20812, "integration_code": "SIM-A", "settlement_transaction_id": {"string": "4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7"}}	2026-12-25 23:30:07.675134+00	\N	0	\N
7aef2846-98e2-4dc1-8ec0-f2ec56abedfa	56	PAYMENT	3a70ced0-7f66-4092-8056-9690ddcf19e0	3	fb5fafb5-6f61-48ad-bed1-8fe029a21567	payment_events	04807085-2872-465e-a46f-554bd36c7ffc	ledgerline.payments	3a70ced0-7f66-4092-8056-9690ddcf19e0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_RELEASED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7aef2846-98e2-4dc1-8ec0-f2ec56abedfa", "producer": "ledger-service", "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "event_type": "PaymentStatusChanged", "occurred_at": 1798241405881645, "recorded_at": 1798241405894874, "aggregate_id": "3a70ced0-7f66-4092-8056-9690ddcf19e0", "aggregate_type": "PAYMENT", "correlation_id": "d04feb17-1742-4cb8-bf67-d1ab1eb7a49f", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "fb5fafb5-6f61-48ad-bed1-8fe029a21567", "principal": "24a4b4fd-0f1a-464b-8e3f-2015a2262886", "to_status": "CANCELED", "attempt_id": null, "payment_id": "3a70ced0-7f66-4092-8056-9690ddcf19e0", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d38f8377-4155-4410-812d-c6df4b689384", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798241405815651}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 23:30:05.881645+00	\N	0	\N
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
cd59f89e-8730-4c64-a1a4-ff6d8048410f	1b3b1d93-cc82-47de-9369-278389efdd78	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	AUTHORIZE	SEND	pay_1b3b1d93-cc82-47de-9369-278389efdd78_authorize_1	1	10000	2026-12-25 23:30:04.321327+00	2026-12-25 23:30:04.441994+00	SUCCEEDED	\N	CALLBACK	0	2026-12-25 23:30:04.24955+00	\N
c0f4aa5e-6d61-4095-b4ea-0e8714e52300	1b3b1d93-cc82-47de-9369-278389efdd78	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	CAPTURE	SEND	pay_1b3b1d93-cc82-47de-9369-278389efdd78_capture_1	2	10000	2026-12-25 23:30:04.487968+00	2026-12-25 23:30:04.519355+00	SUCCEEDED	200	\N	4	2026-12-25 23:30:04.474548+00	\N
0d4379ee-85fd-4c29-8314-8850ce8bd1ab	1b3b1d93-cc82-47de-9369-278389efdd78	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	REFUND	SEND	pay_1b3b1d93-cc82-47de-9369-278389efdd78_refund_18717ea0-165c-4ded-b806-3a7fb0336c7c_1	3	3000	2026-12-25 23:30:04.694712+00	2026-12-25 23:30:04.742011+00	SUCCEEDED	200	\N	3	2026-12-25 23:30:04.685517+00	18717ea0-165c-4ded-b806-3a7fb0336c7c
66b7719f-74f9-4038-85de-08abbbb20317	6fac1496-9a4a-4241-9cb9-0ed99206b45e	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	AUTHORIZE	SEND	pay_6fac1496-9a4a-4241-9cb9-0ed99206b45e_authorize_1	1	2000	2026-12-25 23:30:04.84843+00	2026-12-25 23:30:04.866214+00	SUCCEEDED	200	\N	2	2026-12-25 23:30:04.831441+00	\N
68fc47fb-4b8f-4226-980e-cd5cb615795c	6fac1496-9a4a-4241-9cb9-0ed99206b45e	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	CAPTURE	SEND	pay_6fac1496-9a4a-4241-9cb9-0ed99206b45e_capture_1	2	2000	2026-12-25 23:30:04.887136+00	2026-12-25 23:30:04.903504+00	SUCCEEDED	200	\N	2	2026-12-25 23:30:04.880511+00	\N
b2280160-7720-4476-b356-8aca6a0f2483	6fac1496-9a4a-4241-9cb9-0ed99206b45e	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	REFUND	SEND	pay_6fac1496-9a4a-4241-9cb9-0ed99206b45e_refund_731c1b13-7a57-46a7-ace2-ae56593d2e07_1	3	2000	2026-12-25 23:30:04.989159+00	2026-12-25 23:30:05.01078+00	SUCCEEDED	200	\N	2	2026-12-25 23:30:04.98651+00	731c1b13-7a57-46a7-ace2-ae56593d2e07
c12a6dfa-9436-40b9-873a-cbf07400951f	7d83d7ce-93ae-4fda-997b-ca7956c3c395	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	AUTHORIZE	SEND	pay_7d83d7ce-93ae-4fda-997b-ca7956c3c395_authorize_1	1	5000	2026-12-25 23:30:05.087652+00	2026-12-25 23:30:05.102689+00	SUCCEEDED	200	\N	2	2026-12-25 23:30:05.072857+00	\N
d51e5f88-b2bd-4fb3-b34c-90529268290f	7d83d7ce-93ae-4fda-997b-ca7956c3c395	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	CAPTURE	SEND	pay_7d83d7ce-93ae-4fda-997b-ca7956c3c395_capture_1	2	3500	2026-12-25 23:30:05.162132+00	2026-12-25 23:30:05.177285+00	SUCCEEDED	200	\N	2	2026-12-25 23:30:05.154151+00	\N
6e3b15fe-8b51-4964-86a3-fdaf3ff5ac72	5f46ccb2-bda8-4166-9403-1b70d04b58e9	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	AUTHORIZE	SEND	pay_5f46ccb2-bda8-4166-9403-1b70d04b58e9_authorize_1	1	1500	2026-12-25 23:30:05.259169+00	2026-12-25 23:30:05.272465+00	SUCCEEDED	200	\N	2	2026-12-25 23:30:05.246353+00	\N
cac3105e-92e6-44a6-9b95-bd7ce2169803	5f46ccb2-bda8-4166-9403-1b70d04b58e9	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	CANCEL	SEND	pay_5f46ccb2-bda8-4166-9403-1b70d04b58e9_cancel_1	2	\N	2026-12-25 23:30:05.327866+00	2026-12-25 23:30:05.342967+00	SUCCEEDED	200	\N	1	2026-12-25 23:30:05.321718+00	\N
7407a3ed-261f-43c7-b1ee-0528307357f2	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	AUTHORIZE	SEND	pay_f7d3af8d-1dcf-4d3f-9792-ab004368cd10_authorize_1	1	6000	2026-12-25 23:30:05.398559+00	2026-12-25 23:30:05.411918+00	SUCCEEDED	200	\N	1	2026-12-25 23:30:05.384989+00	\N
4e082fea-aa17-4d16-9d31-7f610e537e61	f549dc39-c594-4f19-a073-6e6d217b2180	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	AUTHORIZE	SEND	pay_f549dc39-c594-4f19-a073-6e6d217b2180_authorize_1	1	2000	2026-12-25 23:30:05.46995+00	2026-12-25 23:30:05.483897+00	DECLINED	200	\N	2	2026-12-25 23:30:05.455649+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
a701def2-f990-4a9b-a0b8-7fa5018cf7b7	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.24955+00
ea88601e-0883-4de6-8171-b421a88079f9	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	cd59f89e-8730-4c64-a1a4-ff6d8048410f	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.24955+00
b48f371e-224a-4bac-85b7-34896c4ad428	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	cd59f89e-8730-4c64-a1a4-ff6d8048410f	00000000-0000-0000-0000-000000000000	2026-12-25 23:30:04.419615+00
93bdbee7-23e6-4b3a-a9cd-6037c10324f4	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	c0f4aa5e-6d61-4095-b4ea-0e8714e52300	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.474548+00
7609e1bb-ea51-4b52-9a11-a03d23bd2f73	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	c0f4aa5e-6d61-4095-b4ea-0e8714e52300	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.51421+00
6c4f91e2-1c18-429f-837c-2b5f9612c18a	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	6	CAPTURED	CAPTURED	REFUND_SENT	0d4379ee-85fd-4c29-8314-8850ce8bd1ab	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.685517+00
9ac36f7e-a953-4125-8b63-01af93ec8d34	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	0d4379ee-85fd-4c29-8314-8850ce8bd1ab	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.734802+00
faf26109-57e3-4320-a0c1-f4f772504383	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.831441+00
d8e410e8-2e12-4d6c-8e8b-b477507b57da	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	66b7719f-74f9-4038-85de-08abbbb20317	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.831441+00
51e583e7-4dda-4433-8362-3c9d82243a86	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	66b7719f-74f9-4038-85de-08abbbb20317	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.863812+00
eb5df8c9-1dbf-4940-8d93-c3e3ac12baf1	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	68fc47fb-4b8f-4226-980e-cd5cb615795c	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.880511+00
3bfa6604-8d56-4726-992d-6e8aa14972f5	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	68fc47fb-4b8f-4226-980e-cd5cb615795c	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.900705+00
8afc8dfe-f4da-41a3-8135-cac71c1ef460	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	6	CAPTURED	CAPTURED	REFUND_SENT	b2280160-7720-4476-b356-8aca6a0f2483	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.98651+00
81fff3f4-a1c3-4584-bae1-db961b1af922	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	b2280160-7720-4476-b356-8aca6a0f2483	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.007256+00
2c84347f-133e-4df3-8f60-2154e9ec84aa	7d83d7ce-93ae-4fda-997b-ca7956c3c395	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.072857+00
9070c091-a38b-4c35-b84d-e678ebbecc10	7d83d7ce-93ae-4fda-997b-ca7956c3c395	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	c12a6dfa-9436-40b9-873a-cbf07400951f	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.072857+00
373f2222-812d-48ca-ab87-5712ce2de4eb	7d83d7ce-93ae-4fda-997b-ca7956c3c395	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	c12a6dfa-9436-40b9-873a-cbf07400951f	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.100385+00
d53f3244-6303-4a44-b185-7b7980924791	7d83d7ce-93ae-4fda-997b-ca7956c3c395	fb5fafb5-6f61-48ad-bed1-8fe029a21567	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	d51e5f88-b2bd-4fb3-b34c-90529268290f	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.154151+00
acac3814-e9a1-4df3-a51c-aebcbc2f0eee	7d83d7ce-93ae-4fda-997b-ca7956c3c395	fb5fafb5-6f61-48ad-bed1-8fe029a21567	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	d51e5f88-b2bd-4fb3-b34c-90529268290f	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.174637+00
e5dd5a7f-9dc6-4199-ab16-687d7781ee1d	5f46ccb2-bda8-4166-9403-1b70d04b58e9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.246353+00
94d09750-405e-48b9-be0a-d221836a5fc4	5f46ccb2-bda8-4166-9403-1b70d04b58e9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	6e3b15fe-8b51-4964-86a3-fdaf3ff5ac72	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.246353+00
63424b73-9a0a-498a-bbb8-ee83845da399	5f46ccb2-bda8-4166-9403-1b70d04b58e9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	6e3b15fe-8b51-4964-86a3-fdaf3ff5ac72	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.270696+00
91721122-71f0-4472-af48-86faea22860d	5f46ccb2-bda8-4166-9403-1b70d04b58e9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	4	AUTHORIZED	CANCELING	CANCEL_SENT	cac3105e-92e6-44a6-9b95-bd7ce2169803	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.321718+00
15991c52-a6c6-48fc-af83-df2b61d6a4bf	5f46ccb2-bda8-4166-9403-1b70d04b58e9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	cac3105e-92e6-44a6-9b95-bd7ce2169803	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.340588+00
ce3af02d-75c3-4826-bee8-0eeb0b3c40dc	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.384989+00
e8a95e49-4eb0-4d4b-a1fd-c7387a5d0af9	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	7407a3ed-261f-43c7-b1ee-0528307357f2	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.384989+00
35ab84da-4bf4-4981-8631-23f6b1343ea9	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	7407a3ed-261f-43c7-b1ee-0528307357f2	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.409833+00
a49847fc-c21b-421e-a470-7839549c3972	f549dc39-c594-4f19-a073-6e6d217b2180	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.455649+00
117f085a-8551-4bd9-9e8c-604f059cd8cd	f549dc39-c594-4f19-a073-6e6d217b2180	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	4e082fea-aa17-4d16-9d31-7f610e537e61	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.455649+00
202b5b9e-8f49-4fee-bc86-51c8ceb102e0	f549dc39-c594-4f19-a073-6e6d217b2180	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	4e082fea-aa17-4d16-9d31-7f610e537e61	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.481977+00
792944d4-1441-4e3d-9df2-1cd60c5bc054	9945000a-90c7-4b8c-912c-57b093de17e8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.525202+00
9eb6b27f-965f-494e-9b06-64a321cf0693	9945000a-90c7-4b8c-912c-57b093de17e8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.525202+00
e46956c0-6b74-4908-9975-3d08288f8295	9945000a-90c7-4b8c-912c-57b093de17e8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.566464+00
531c6506-aaed-4a45-ac55-30b181c31632	9945000a-90c7-4b8c-912c-57b093de17e8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.660795+00
3aec7530-7083-49b1-b614-cd8084799e4e	a4efd932-2182-4ebc-a137-4c5cc98e6254	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.734497+00
af0c41ac-1b04-4fef-94e0-00389409b749	a4efd932-2182-4ebc-a137-4c5cc98e6254	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.734497+00
618c89cb-e362-46bb-81f2-52d8467bc3eb	3a70ced0-7f66-4092-8056-9690ddcf19e0	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1	\N	CREATED	CREATED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.815651+00
02e81898-ca66-4381-b0e7-f29524642d09	3a70ced0-7f66-4092-8056-9690ddcf19e0	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.815651+00
04807085-2872-465e-a46f-554bd36c7ffc	3a70ced0-7f66-4092-8056-9690ddcf19e0	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.881645+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
24a4b4fd-0f1a-464b-8e3f-2015a2262886	4dff8970-5925-499a-91c1-abbd9a94bb7c	CREATE_PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	\\x9fb1399fe3ed6a5c70908ddd8a58b6f9977c371a38da0a3bd06d0e90e0aaf650	2026-12-25 23:30:04.24955+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	f84f39d2-4f96-4fd8-9816-5711c93d028e	REFUND_PAYMENT	1b3b1d93-cc82-47de-9369-278389efdd78	\\x73352620666f162584df76294b63ff9df6f6ecba9a399bdf0bc001caedc249f9	2026-12-25 23:30:04.685517+00	18717ea0-165c-4ded-b806-3a7fb0336c7c
24a4b4fd-0f1a-464b-8e3f-2015a2262886	d186f0d8-c8e6-47d9-83f1-79287bce1026	CREATE_PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	\\x866215fa276d494f374ae87523531c96880c6d04ff77dd522d1a254e40f15015	2026-12-25 23:30:04.831441+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	24e01747-e378-4f75-aea2-13f03add2f44	REFUND_PAYMENT	6fac1496-9a4a-4241-9cb9-0ed99206b45e	\\xf3892383240a9fcdd8fe0d5ab2ea87fa90cf43bac5645a59c9805f60fc26e0d1	2026-12-25 23:30:04.98651+00	731c1b13-7a57-46a7-ace2-ae56593d2e07
24a4b4fd-0f1a-464b-8e3f-2015a2262886	eb7aec7c-1a1e-4cda-8fd2-0680ce94e797	CREATE_PAYMENT	7d83d7ce-93ae-4fda-997b-ca7956c3c395	\\x616c45badc32df16920cf5272d6b6711030f8664b52be87e3c95bc09e33b7fe3	2026-12-25 23:30:05.072857+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	efe38be4-0a70-4fa8-a82f-31b2c0ed7196	CAPTURE_PAYMENT	7d83d7ce-93ae-4fda-997b-ca7956c3c395	\\x9877d511e3b4c89ec4c685f6b29606c00ef05bffd7f4fe4e7fdb8e213d350f4c	2026-12-25 23:30:05.154151+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	aceeaab6-fa2d-406e-a332-ee2726eae6ea	CREATE_PAYMENT	5f46ccb2-bda8-4166-9403-1b70d04b58e9	\\xabe5326124080420110f59ad903d69e21ed4ea1eea1755280f30c5bc8ff91d4e	2026-12-25 23:30:05.246353+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	62620267-910b-42e2-a3cb-e24102c1c9b7	CANCEL_PAYMENT	5f46ccb2-bda8-4166-9403-1b70d04b58e9	\\x039656c375238328d044a28260b574a733feeb4fc7dd4d4ff172a6932d019d89	2026-12-25 23:30:05.321718+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	49dbfa61-3222-49a9-ab51-d21252ed92d6	CREATE_PAYMENT	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	\\xa1d8f8b18ad017a48e98ba078445a6ab9e20bf1ffc31c822113cc158010735e4	2026-12-25 23:30:05.384989+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	aba55811-8922-4989-9d33-f958c033e254	CREATE_PAYMENT	f549dc39-c594-4f19-a073-6e6d217b2180	\\x37542eb59094249e61b6e19a6bf8dce1fbf7b1915f2f97eb997b27b7feab266d	2026-12-25 23:30:05.455649+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	15c03939-b2f1-496a-9f33-397a5d998eba	CREATE_PAYMENT	9945000a-90c7-4b8c-912c-57b093de17e8	\\xde0b8f226aefef6ddffc2b548e780cf2e814379ef666b1703304d4ede2aeac15	2026-12-25 23:30:05.525202+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	498ade72-c89a-48ec-8914-9676342ff8bb	REFUND_PAYMENT	9945000a-90c7-4b8c-912c-57b093de17e8	\\x0928185afb695738ac05a54d786825fbb1ca8f26bc257929f90305d113b3c179	2026-12-25 23:30:05.660795+00	b96ade08-623b-43c3-a715-86f9aadae8dd
24a4b4fd-0f1a-464b-8e3f-2015a2262886	95fbafcc-99fb-4f12-875a-2e29d3c4de35	CREATE_PAYMENT	a4efd932-2182-4ebc-a137-4c5cc98e6254	\\x58e5b97853f1623c225d821dbe5a227e7f3b9a9aae211a837e24121c79648adb	2026-12-25 23:30:05.734497+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	b5a86c8d-6216-4c43-99b6-75044d3dad62	CREATE_PAYMENT	3a70ced0-7f66-4092-8056-9690ddcf19e0	\\x12f2e51ec2fbe8a18f5e6ece5a912c967e31b45d37481b6f89709a69c4b3420b	2026-12-25 23:30:05.815651+00	\N
24a4b4fd-0f1a-464b-8e3f-2015a2262886	ac49264e-a775-402f-95f9-6897aea6dc4c	CANCEL_PAYMENT	3a70ced0-7f66-4092-8056-9690ddcf19e0	\\x2f0996816c3484f88c25099b519b84cb3637ddf31863c47ab713750f75506afe	2026-12-25 23:30:05.881645+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	af4e1d2d-3089-4ce3-91d0-2368f183f916	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.24955+00	2026-12-25 23:30:04.734802+00	5	\N	2027-01-01 23:30:04.321327+00
6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	36895639-7594-45d5-858b-afbb0ace3c36	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.831441+00	2026-12-25 23:30:05.007256+00	5	\N	2027-01-01 23:30:04.84843+00
7d83d7ce-93ae-4fda-997b-ca7956c3c395	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	302e0c7d-ec99-426a-b9e9-2c76858d7253	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.072857+00	2026-12-25 23:30:05.174637+00	4	\N	2027-01-01 23:30:05.087652+00
5f46ccb2-bda8-4166-9403-1b70d04b58e9	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.246353+00	2026-12-25 23:30:05.340588+00	4	\N	2027-01-01 23:30:05.259169+00
f7d3af8d-1dcf-4d3f-9792-ab004368cd10	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.384989+00	2026-12-25 23:30:05.409833+00	2	\N	2027-01-01 23:30:05.398559+00
f549dc39-c594-4f19-a073-6e6d217b2180	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.455649+00	2026-12-25 23:30:05.481977+00	2	\N	\N
9945000a-90c7-4b8c-912c-57b093de17e8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	WALLET	4000	USD	AUTOMATIC	\N	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	8a409db4-9cbe-45ca-8c0d-32e0439ce639	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	\N	fcc92961-2bd3-425c-ac1f-fbe45ea29537	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.525202+00	2026-12-25 23:30:05.660795+00	3	\N	2027-01-01 23:30:05.537421+00
a4efd932-2182-4ebc-a137-4c5cc98e6254	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	WALLET	800	USD	MANUAL	\N	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	b79a7615-54a5-4a92-b68b-b04766b8786f	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.734497+00	2026-12-25 23:30:05.734497+00	1	\N	2027-01-01 23:30:05.746526+00
3a70ced0-7f66-4092-8056-9690ddcf19e0	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	WALLET	600	USD	MANUAL	\N	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	178ad1c7-fd35-4726-a434-0cfa2e75c0c8	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.815651+00	2026-12-25 23:30:05.881645+00	2	\N	2027-01-01 23:30:05.826837+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
18717ea0-165c-4ded-b806-3a7fb0336c7c	1b3b1d93-cc82-47de-9369-278389efdd78	fb5fafb5-6f61-48ad-bed1-8fe029a21567	3000	customer request	SUCCEEDED	65ddc9c0-4b18-4070-91ac-72e93df31445	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.694712+00	2026-12-25 23:30:04.767736+00	2026-12-25 23:30:04.734802+00
731c1b13-7a57-46a7-ace2-ae56593d2e07	6fac1496-9a4a-4241-9cb9-0ed99206b45e	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2000	customer request	SUCCEEDED	f970b9f8-b8ab-4423-90b5-2f02312d9ba9	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:04.989159+00	2026-12-25 23:30:05.026483+00	2026-12-25 23:30:05.007256+00
b96ade08-623b-43c3-a715-86f9aadae8dd	9945000a-90c7-4b8c-912c-57b093de17e8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	1000	customer request	SUCCEEDED	c22ade1a-c4a1-4da2-9fda-54a6cf74b0fa	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:05.663038+00	2026-12-25 23:30:05.683619+00	2026-12-25 23:30:05.660795+00
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
e949f0cb-0bee-4491-8cab-c3a6b658522a	0f73c37a-14e7-4fe7-a047-bf2f3aff7b9c	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	232333ea-eebf-4169-8f32-f8989d2a8ba6	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	36054563-0908-4195-9959-d69742fd6997	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	62c38d4a-6622-4842-8911-99471fb52a65	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	9106e147-d056-4d62-b8f5-f816bfbe638f	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	97a62b5c-9ab8-403c-87e0-0341135d2e02	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	aa097607-906f-43fc-bb4a-6699ccb3ac1f	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	c1224ef7-cd54-4077-a87e-2c237733a601	USD	2500	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	e05ea326-a749-4782-b0cf-da2619e6ecd3	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	e7cc3843-3b7b-4ca5-b610-5f734d2b5fac	USD	0	2500
e949f0cb-0bee-4491-8cab-c3a6b658522a	ef2dd44d-e266-48da-9173-b0f85c91b776	USD	0	0
e949f0cb-0bee-4491-8cab-c3a6b658522a	ef86b8da-92e8-4924-bd52-a8e9f409ad4b	USD	0	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note, integration_id) FROM stdin;
b12640b7-f6a6-4b59-af66-b047e20fa730	SIM-A	evt_e42a729d4cae4807aeede2df183a2b46	2026-12-25 23:30:04.419615+00	t	{"eventId":"evt_e42a729d4cae4807aeede2df183a2b46","operation":"AUTHORIZE","idempotencyKey":"pay_1b3b1d93-cc82-47de-9369-278389efdd78_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-25T23:30:04.390020900Z"}	APPLIED	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	1b3b1d93-cc82-47de-9369-278389efdd78	cd59f89e-8730-4c64-a1a4-ff6d8048410f	1	\N	2026-12-25 23:30:04.419615+00	applied as the outcome of AUTHORIZE	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
2207999d-9a5d-4a00-865d-d8873e54173c	SIM-A	evt_7cdb9210a23d424e8fa52516b01b7e65	2026-12-25 23:30:04.521429+00	t	{"eventId":"evt_7cdb9210a23d424e8fa52516b01b7e65","operation":"CAPTURE","idempotencyKey":"pay_1b3b1d93-cc82-47de-9369-278389efdd78_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-25T23:30:04.509670700Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	1b3b1d93-cc82-47de-9369-278389efdd78	c0f4aa5e-6d61-4095-b4ea-0e8714e52300	1	\N	2026-12-25 23:30:04.521429+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
ee73585d-52e6-4d03-89b6-0e85b358530d	SIM-A	evt_a31d4ac56b894593b4df3255f6db9940	2026-12-25 23:30:04.738175+00	t	{"eventId":"evt_a31d4ac56b894593b4df3255f6db9940","operation":"REFUND","idempotencyKey":"pay_1b3b1d93-cc82-47de-9369-278389efdd78_refund_18717ea0-165c-4ded-b806-3a7fb0336c7c_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-25T23:30:04.730277800Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	1b3b1d93-cc82-47de-9369-278389efdd78	0d4379ee-85fd-4c29-8314-8850ce8bd1ab	1	\N	2026-12-25 23:30:04.738175+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
06af75db-fe47-484f-9a01-59f8c4bd11c6	SIM-A	evt_e88562420ad640c08b2d142f71aa6693	2026-12-25 23:30:04.866124+00	t	{"eventId":"evt_e88562420ad640c08b2d142f71aa6693","operation":"AUTHORIZE","idempotencyKey":"pay_6fac1496-9a4a-4241-9cb9-0ed99206b45e_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T23:30:04.859991800Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	6fac1496-9a4a-4241-9cb9-0ed99206b45e	66b7719f-74f9-4038-85de-08abbbb20317	1	\N	2026-12-25 23:30:04.866124+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
50a3c936-dce9-4ac8-b51f-30554c7309c1	SIM-A	evt_90cc7f81f371470c8652f78e784f1a78	2026-12-25 23:30:04.903119+00	t	{"eventId":"evt_90cc7f81f371470c8652f78e784f1a78","operation":"CAPTURE","idempotencyKey":"pay_6fac1496-9a4a-4241-9cb9-0ed99206b45e_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T23:30:04.897546600Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	6fac1496-9a4a-4241-9cb9-0ed99206b45e	68fc47fb-4b8f-4226-980e-cd5cb615795c	1	\N	2026-12-25 23:30:04.903119+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
9f1ff205-3b85-426e-86b2-7b394160cec5	SIM-A	evt_3dd9dc0743914fdfa2114a2dc81d4aba	2026-12-25 23:30:05.009579+00	t	{"eventId":"evt_3dd9dc0743914fdfa2114a2dc81d4aba","operation":"REFUND","idempotencyKey":"pay_6fac1496-9a4a-4241-9cb9-0ed99206b45e_refund_731c1b13-7a57-46a7-ace2-ae56593d2e07_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T23:30:05.004189200Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	6fac1496-9a4a-4241-9cb9-0ed99206b45e	b2280160-7720-4476-b356-8aca6a0f2483	1	\N	2026-12-25 23:30:05.009579+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
a454a4cc-f174-464b-ab55-6dfaedc40e82	SIM-A	evt_aa806820c7c64ee1932db32ff2925a76	2026-12-25 23:30:05.103059+00	t	{"eventId":"evt_aa806820c7c64ee1932db32ff2925a76","operation":"AUTHORIZE","idempotencyKey":"pay_7d83d7ce-93ae-4fda-997b-ca7956c3c395_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-25T23:30:05.097302600Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	7d83d7ce-93ae-4fda-997b-ca7956c3c395	c12a6dfa-9436-40b9-873a-cbf07400951f	1	\N	2026-12-25 23:30:05.103059+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
22a0b87a-7624-48cc-83ba-89dbcdbe737b	SIM-A	evt_5e032a7128f9461d9bd70fada171358f	2026-12-25 23:30:05.178159+00	t	{"eventId":"evt_5e032a7128f9461d9bd70fada171358f","operation":"CAPTURE","idempotencyKey":"pay_7d83d7ce-93ae-4fda-997b-ca7956c3c395_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-25T23:30:05.171786Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	7d83d7ce-93ae-4fda-997b-ca7956c3c395	d51e5f88-b2bd-4fb3-b34c-90529268290f	1	\N	2026-12-25 23:30:05.178159+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
c16c5504-d6cf-497c-816a-228a707326bb	SIM-A	evt_6d9d831c38f647b28b267cf1051f73ed	2026-12-25 23:30:05.272528+00	t	{"eventId":"evt_6d9d831c38f647b28b267cf1051f73ed","operation":"AUTHORIZE","idempotencyKey":"pay_5f46ccb2-bda8-4166-9403-1b70d04b58e9_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-25T23:30:05.267716700Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	5f46ccb2-bda8-4166-9403-1b70d04b58e9	6e3b15fe-8b51-4964-86a3-fdaf3ff5ac72	1	\N	2026-12-25 23:30:05.272528+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
674b3dd8-60bd-47a4-9234-afdd09d9b67b	SIM-A	evt_61aa0603f30646d8b56b1c8b7ea1eb5d	2026-12-25 23:30:05.342908+00	t	{"eventId":"evt_61aa0603f30646d8b56b1c8b7ea1eb5d","operation":"CANCEL","idempotencyKey":"pay_5f46ccb2-bda8-4166-9403-1b70d04b58e9_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-25T23:30:05.337584400Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	5f46ccb2-bda8-4166-9403-1b70d04b58e9	cac3105e-92e6-44a6-9b95-bd7ce2169803	1	\N	2026-12-25 23:30:05.342908+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
225d0785-592f-4904-bc77-f99f4b8a5048	SIM-A	evt_804fa6d62d43485dab68ddba0e784cc1	2026-12-25 23:30:05.412774+00	t	{"eventId":"evt_804fa6d62d43485dab68ddba0e784cc1","operation":"AUTHORIZE","idempotencyKey":"pay_f7d3af8d-1dcf-4d3f-9792-ab004368cd10_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-25T23:30:05.407129900Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	f7d3af8d-1dcf-4d3f-9792-ab004368cd10	7407a3ed-261f-43c7-b1ee-0528307357f2	1	\N	2026-12-25 23:30:05.412774+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
c0b387ef-2623-4adf-b2bf-537813ee81ab	SIM-A	evt_efc647f9de5e4296908b808a219eef6f	2026-12-25 23:30:05.484528+00	t	{"eventId":"evt_efc647f9de5e4296908b808a219eef6f","operation":"AUTHORIZE","idempotencyKey":"pay_f549dc39-c594-4f19-a073-6e6d217b2180_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-25T23:30:05.478930Z"}	NO_OP	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	f549dc39-c594-4f19-a073-6e6d217b2180	4e082fea-aa17-4d16-9d31-7f610e537e61	1	\N	2026-12-25 23:30:05.484528+00	agrees with the recorded outcome	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
\.


--
-- Data for Name: processor_fee_schedules; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_fee_schedules (integration_id, currency, fee_bps, fee_fixed_minor, refund_fee_policy, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
6e74b2fa-6d1e-4394-8ba5-143ff14e4f17	USD	150	10	NONE	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.514967+00	2026-12-25 23:30:07.514967+00
\.


--
-- Data for Name: processor_integrations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at) FROM stdin;
6e74b2fa-6d1e-4394-8ba5-143ff14e4f17	SIM-A	http://localhost:63783	SIM-A	t	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:03.114255+00
60432063-abd2-4699-8f78-207fe3219721	SIM-B	http://localhost:63785	SIM-B	t	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:03.17801+00
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at, integration_id) FROM stdin;
2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	fb5fafb5-6f61-48ad-bed1-8fe029a21567	SIM-A	USD	78e7cff0-dd21-453e-b0d6-0f8e0ba57160	0	t	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:03.148726+00	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17
9e60f0dc-80b7-417d-a109-c34c1ca969bc	fb5fafb5-6f61-48ad-bed1-8fe029a21567	SIM-B	USD	aa097607-906f-43fc-bb4a-6699ccb3ac1f	1	t	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:03.195736+00	60432063-abd2-4699-8f78-207fe3219721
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
merchant-activity	1	\N	2026-12-25 23:29:56.463397+00
\.


--
-- Data for Name: schema_info; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.schema_info (id, baseline_version, created_at) FROM stdin;
1	1	2026-12-25 23:29:55.469718+00
\.


--
-- Data for Name: settlement_batches; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_batches (id, integration_id, ledger_id, processor_id, currency, settlement_date, status, gross_minor, fee_minor, net_minor, item_count, settlement_transaction_id, closed_by_api_key_id, created_at, closed_at) FROM stdin;
ca5536a8-73fa-4779-a993-43f0feb3c9af	6e74b2fa-6d1e-4394-8ba5-143ff14e4f17	fb5fafb5-6f61-48ad-bed1-8fe029a21567	2de8642f-8f44-4d7d-8de3-df63d3bbdf2f	USD	2026-12-25	CLOSED	10500	262	10238	5	4ea6bee3-3c9b-49cd-9606-95ee7fa28ff7	00000000-0000-0000-0000-000000000000	2026-12-25 23:30:07.605756+00	2026-12-25 23:30:07.690947+00
\.


--
-- Data for Name: settlement_items; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_items (id, batch_id, payment_id, refund_id, source_transaction_id, kind, gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, late, created_at) FROM stdin;
ab251e08-041f-46e8-9c50-06c3c90085b0	ca5536a8-73fa-4779-a993-43f0feb3c9af	1b3b1d93-cc82-47de-9369-278389efdd78	\N	af4e1d2d-3089-4ce3-91d0-2368f183f916	CAPTURE	10000	160	9840	2026-12-25 23:30:04.530556+00	f	2026-12-25 23:30:07.605756+00
214e2c38-e68d-4994-acbb-fffa1ec39264	ca5536a8-73fa-4779-a993-43f0feb3c9af	\N	18717ea0-165c-4ded-b806-3a7fb0336c7c	65ddc9c0-4b18-4070-91ac-72e93df31445	REFUND	-3000	0	-3000	2026-12-25 23:30:04.749675+00	f	2026-12-25 23:30:07.605756+00
db5c92c0-ef82-46f9-b370-3d119d98f31b	ca5536a8-73fa-4779-a993-43f0feb3c9af	6fac1496-9a4a-4241-9cb9-0ed99206b45e	\N	36895639-7594-45d5-858b-afbb0ace3c36	CAPTURE	2000	40	1960	2026-12-25 23:30:04.908341+00	f	2026-12-25 23:30:07.605756+00
84a24781-f2ae-422c-9bf7-cc8aadabdc32	ca5536a8-73fa-4779-a993-43f0feb3c9af	\N	731c1b13-7a57-46a7-ace2-ae56593d2e07	f970b9f8-b8ab-4423-90b5-2f02312d9ba9	REFUND	-2000	0	-2000	2026-12-25 23:30:05.013982+00	f	2026-12-25 23:30:07.605756+00
76e471fe-fe36-4514-8ad4-c2b7719ed5d5	ca5536a8-73fa-4779-a993-43f0feb3c9af	7d83d7ce-93ae-4fda-997b-ca7956c3c395	\N	302e0c7d-ec99-426a-b9e9-2c76858d7253	CAPTURE	3500	62	3438	2026-12-25 23:30:05.182048+00	f	2026-12-25 23:30:07.605756+00
\.


--
-- Data for Name: settlement_terms; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_terms (integration_id, currency, calendar_code, cutoff_local_time, settlement_lag_business_days, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
6e74b2fa-6d1e-4394-8ba5-143ff14e4f17	USD	FIX-UTC	23:59:00	0	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.495046+00	2026-12-25 23:30:07.495046+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
3194b80b-8d8c-42e5-8cfa-b4d76ecba94f	fb5fafb5-6f61-48ad-bed1-8fe029a21567	ON_DEMAND	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.751186+00	2026-12-25 23:30:07.83454+00	PASSED	repeatable read, read only	22	50	15	0	[]	[]
\.


--
-- Data for Name: webhook_deliveries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_deliveries (id, endpoint_id, event_id, event_type, payload, status, attempt_count, cycle_attempts, redeliveries, next_attempt_at, lease_id, lease_until, last_http_status, last_error_class, created_at, completed_at, max_attempts) FROM stdin;
5f9bac6f-d99a-41a7-b483-4456f6a682e3	6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed	7a8fc6f5-3e4c-499e-976c-048b7cdc3df7	webhook.ping	{"id":"7a8fc6f5-3e4c-499e-976c-048b7cdc3df7","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-25T23:30:07.083283Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed","merchant_id":"d38f8377-4155-4410-812d-c6df4b689384"}}}	SUCCEEDED	1	1	0	\N	\N	\N	200	\N	2026-12-25 23:30:07.082658+00	2026-12-25 23:30:07.162458+00	9
4c70eaea-f732-49dc-b699-85c3f3624c6b	0abe3c07-48f5-424d-8c3d-bb1d78819928	658bba37-6abf-492e-bb77-1835ac63b301	webhook.ping	{"id":"658bba37-6abf-492e-bb77-1835ac63b301","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-25T23:30:07.097115Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"0abe3c07-48f5-424d-8c3d-bb1d78819928","merchant_id":"d38f8377-4155-4410-812d-c6df4b689384"}}}	PENDING	1	1	0	2026-12-25 23:31:00.098459+00	\N	\N	500	\N	2026-12-25 23:30:07.097038+00	\N	9
\.


--
-- Data for Name: webhook_delivery_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id, signed_with, started_at, finished_at, http_status, latency_ms, error_class, response_excerpt) FROM stdin;
fcc484d0-1046-45bf-b112-b78925b6ea83	5f9bac6f-d99a-41a7-b483-4456f6a682e3	1	daaf44bd-574b-42b0-be85-0f199926a4b6	{c34bf383-7088-452e-b5c6-2dae0f676bcb,d8103126-f583-4fd8-b15d-c530b1291013}	2026-12-25 23:30:07.10289+00	2026-12-25 23:30:07.162458+00	200	38	\N	{"received":true,"status":200}
d4f33362-147b-4ac8-9983-77f5b9a23aad	4c70eaea-f732-49dc-b699-85c3f3624c6b	1	77fb8ddd-74d6-4be3-97c5-8f1175fa804c	{e58ac4ad-8330-4b53-80c1-f8239824b99a}	2026-12-25 23:30:07.10289+00	2026-12-25 23:30:07.162459+00	500	38	\N	{"received":true,"status":500}
\.


--
-- Data for Name: webhook_endpoints; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_endpoints (id, ledger_id, merchant_id, url, enabled_events, status, disabled_reason, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	http://127.0.0.1:55143/ok	{payment.captured,refund.succeeded}	ENABLED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:06.993098+00	2026-12-25 23:30:06.993098+00
0abe3c07-48f5-424d-8c3d-bb1d78819928	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	http://127.0.0.1:55143/retry	{payment.refunded}	ENABLED	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.051762+00	2026-12-25 23:30:07.051762+00
0c3936ec-aa17-48df-97b5-a3ffb20e73a8	fb5fafb5-6f61-48ad-bed1-8fe029a21567	d38f8377-4155-4410-812d-c6df4b689384	http://127.0.0.1:55143/off	{payment.canceled}	DISABLED	MANUAL	24a4b4fd-0f1a-464b-8e3f-2015a2262886	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.069187+00	2026-12-25 23:30:07.390468+00
\.


--
-- Data for Name: webhook_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_idempotency_keys (api_key_id, idempotency_key, operation, request_fingerprint, resource_id, response_status, response_body, response_location, created_at, completed_at) FROM stdin;
24a4b4fd-0f1a-464b-8e3f-2015a2262886	d54244f3-f9a8-4091-8115-f26427d8b9ea	CREATE_ENDPOINT	\\xe39132001b0b1004307cdd249f5649fe9192ee6906f6a72201ae29ba2ad89740	6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed	201	{"endpoint":{"id":"6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed","merchantId":"d38f8377-4155-4410-812d-c6df4b689384","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","url":"http://127.0.0.1:55143/ok","enabledEvents":["payment.captured","refund.succeeded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"d8103126-f583-4fd8-b15d-c530b1291013","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T23:30:06.993098Z"}],"createdAt":"2026-12-25T23:30:06.993098Z","updatedAt":"2026-12-25T23:30:06.993098Z"},"secret":null}	/v1/webhook-endpoints/6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed	2026-12-25 23:30:06.993098+00	2026-12-25 23:30:06.993098+00
24a4b4fd-0f1a-464b-8e3f-2015a2262886	6a778af4-3487-4e13-a19d-d78828ca5242	ROTATE_SECRET	\\x40c42984438b9f1922a334372221dc90a2eac2685ce4b520dcab7e15ee3519f8	c34bf383-7088-452e-b5c6-2dae0f676bcb	201	{"endpointId":"6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed","secretId":"c34bf383-7088-452e-b5c6-2dae0f676bcb","secrets":[{"id":"c34bf383-7088-452e-b5c6-2dae0f676bcb","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T23:30:07.030330Z"},{"id":"d8103126-f583-4fd8-b15d-c530b1291013","status":"RETIRING","retiresAt":"2026-12-26T23:30:07.030330Z","createdAt":"2026-12-25T23:30:06.993098Z"}],"secret":null}	/v1/webhook-endpoints/6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed	2026-12-25 23:30:07.03033+00	2026-12-25 23:30:07.03033+00
24a4b4fd-0f1a-464b-8e3f-2015a2262886	f5eed341-5f5b-427f-a41c-f1b00e9cec1e	CREATE_ENDPOINT	\\xcb1b6a49c8fb1769f1d889919133bb9a83490cb75d259aa89efa8d35afd314e9	0abe3c07-48f5-424d-8c3d-bb1d78819928	201	{"endpoint":{"id":"0abe3c07-48f5-424d-8c3d-bb1d78819928","merchantId":"d38f8377-4155-4410-812d-c6df4b689384","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","url":"http://127.0.0.1:55143/retry","enabledEvents":["payment.refunded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"e58ac4ad-8330-4b53-80c1-f8239824b99a","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T23:30:07.051762Z"}],"createdAt":"2026-12-25T23:30:07.051762Z","updatedAt":"2026-12-25T23:30:07.051762Z"},"secret":null}	/v1/webhook-endpoints/0abe3c07-48f5-424d-8c3d-bb1d78819928	2026-12-25 23:30:07.051762+00	2026-12-25 23:30:07.051762+00
24a4b4fd-0f1a-464b-8e3f-2015a2262886	044880d9-28ef-4a80-a0b7-753b1c2545e7	CREATE_ENDPOINT	\\x90a05f49d128410cbd261fb6406fcb3c403dabd68fe3918a5c496024ebd3d747	0c3936ec-aa17-48df-97b5-a3ffb20e73a8	201	{"endpoint":{"id":"0c3936ec-aa17-48df-97b5-a3ffb20e73a8","merchantId":"d38f8377-4155-4410-812d-c6df4b689384","ledgerId":"fb5fafb5-6f61-48ad-bed1-8fe029a21567","url":"http://127.0.0.1:55143/off","enabledEvents":["payment.canceled"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"17d709b8-7ba0-4e95-bf10-0aa52197ecc2","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T23:30:07.069187Z"}],"createdAt":"2026-12-25T23:30:07.069187Z","updatedAt":"2026-12-25T23:30:07.069187Z"},"secret":null}	/v1/webhook-endpoints/0c3936ec-aa17-48df-97b5-a3ffb20e73a8	2026-12-25 23:30:07.069187+00	2026-12-25 23:30:07.069187+00
\.


--
-- Data for Name: webhook_secrets; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_secrets (id, endpoint_id, key_id, nonce, secret_ciphertext, status, retires_at, created_by_api_key_id, created_at) FROM stdin;
d8103126-f583-4fd8-b15d-c530b1291013	6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed	test	\\x9066f9adedbf395a66d1f2d0	\\x88bdd9a593b66355a766d9a249a49d944919d20454a0b00ea6210abc3641383bf4f7fea5691ae2ecafa797fb53e879e7bb8878f03240fc274b5b08b6f55c582e65	RETIRING	2026-12-26 23:30:07.03033+00	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:06.993098+00
c34bf383-7088-452e-b5c6-2dae0f676bcb	6cd4c2ec-2b9d-4d0c-ba61-2e3bf92e73ed	test	\\x228b0223c08ffa654dc336cb	\\x062a0e55c35f857e855977941d0da1a26565db82655b178f46f46b327f946223464d020e1651926e944725b44c81e8cacd0ac091b4f7e5541a5cf62dc0f63ea88d	ACTIVE	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.03033+00
e58ac4ad-8330-4b53-80c1-f8239824b99a	0abe3c07-48f5-424d-8c3d-bb1d78819928	test	\\x5665a85417ed134f17e9f602	\\xe871096e27b843296a91e4d978bfb44173b6d662af2adae8f49eac17537592a3ce05909a0a9fcbb414ad9a67ca81197654ba616eac08c20a34d2c3fec288047819	ACTIVE	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.051762+00
17d709b8-7ba0-4e95-bf10-0aa52197ecc2	0c3936ec-aa17-48df-97b5-a3ffb20e73a8	test	\\x9ed3133e41e7e1b76d46a335	\\x898049fbc72f9e1dde1d1ebe1dacda035035d9cd5559d5c022d8ed9985d4d2cee09f9e92f2a2f05e89c8ef60289ddb21e6b3fadbfd655d86407a98728dd18175b3	ACTIVE	\N	24a4b4fd-0f1a-464b-8e3f-2015a2262886	2026-12-25 23:30:07.069187+00
\.


--
-- Name: batch_job_execution_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_job_execution_seq', 1, true);


--
-- Name: batch_job_instance_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_job_instance_seq', 1, true);


--
-- Name: batch_step_execution_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_step_execution_seq', 2, true);


--
-- Name: ledger_transactions_booking_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.ledger_transactions_booking_seq_seq', 22, true);


--
-- Name: outbox_events_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.outbox_events_seq_seq', 58, true);


--
-- Name: batch_job_execution_context batch_job_execution_context_pkey; Type: CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_job_execution_context
    ADD CONSTRAINT batch_job_execution_context_pkey PRIMARY KEY (job_execution_id);


--
-- Name: batch_job_execution batch_job_execution_pkey; Type: CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_job_execution
    ADD CONSTRAINT batch_job_execution_pkey PRIMARY KEY (job_execution_id);


--
-- Name: batch_job_instance batch_job_instance_pkey; Type: CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_job_instance
    ADD CONSTRAINT batch_job_instance_pkey PRIMARY KEY (job_instance_id);


--
-- Name: batch_step_execution_context batch_step_execution_context_pkey; Type: CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_step_execution_context
    ADD CONSTRAINT batch_step_execution_context_pkey PRIMARY KEY (step_execution_id);


--
-- Name: batch_step_execution batch_step_execution_pkey; Type: CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_step_execution
    ADD CONSTRAINT batch_step_execution_pkey PRIMARY KEY (step_execution_id);


--
-- Name: batch_job_instance job_inst_un; Type: CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_job_instance
    ADD CONSTRAINT job_inst_un UNIQUE (job_name, job_key);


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
-- Name: business_calendars business_calendars_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.business_calendars
    ADD CONSTRAINT business_calendars_pkey PRIMARY KEY (code);


--
-- Name: calendar_holidays calendar_holidays_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.calendar_holidays
    ADD CONSTRAINT calendar_holidays_pkey PRIMARY KEY (calendar_code, holiday_date);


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
-- Name: merchants merchants_id_ledger_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchants
    ADD CONSTRAINT merchants_id_ledger_key UNIQUE (id, ledger_id);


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
-- Name: processor_fee_schedules processor_fee_schedules_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_fee_schedules
    ADD CONSTRAINT processor_fee_schedules_pkey PRIMARY KEY (integration_id, currency);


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
-- Name: settlement_batches settlement_batches_natural_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_natural_key UNIQUE (integration_id, ledger_id, currency, settlement_date);


--
-- Name: settlement_batches settlement_batches_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_pkey PRIMARY KEY (id);


--
-- Name: settlement_batches settlement_batches_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_transaction_key UNIQUE (settlement_transaction_id);


--
-- Name: settlement_items settlement_items_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_items
    ADD CONSTRAINT settlement_items_pkey PRIMARY KEY (id);


--
-- Name: settlement_items settlement_items_source_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_items
    ADD CONSTRAINT settlement_items_source_key UNIQUE (source_transaction_id);


--
-- Name: settlement_terms settlement_terms_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_terms
    ADD CONSTRAINT settlement_terms_pkey PRIMARY KEY (integration_id, currency);


--
-- Name: verification_runs verification_runs_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.verification_runs
    ADD CONSTRAINT verification_runs_pkey PRIMARY KEY (id);


--
-- Name: webhook_deliveries webhook_deliveries_endpoint_event_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_endpoint_event_key UNIQUE (endpoint_id, event_id);


--
-- Name: webhook_deliveries webhook_deliveries_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_pkey PRIMARY KEY (id);


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_lease_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_delivery_attempts
    ADD CONSTRAINT webhook_delivery_attempts_lease_key UNIQUE (lease_id);


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_number_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_delivery_attempts
    ADD CONSTRAINT webhook_delivery_attempts_number_key UNIQUE (delivery_id, attempt_no);


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_delivery_attempts
    ADD CONSTRAINT webhook_delivery_attempts_pkey PRIMARY KEY (id);


--
-- Name: webhook_endpoints webhook_endpoints_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_pkey PRIMARY KEY (id);


--
-- Name: webhook_idempotency_keys webhook_idempotency_keys_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_idempotency_keys
    ADD CONSTRAINT webhook_idempotency_keys_pkey PRIMARY KEY (api_key_id, idempotency_key);


--
-- Name: webhook_secrets webhook_secrets_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_secrets
    ADD CONSTRAINT webhook_secrets_pkey PRIMARY KEY (id);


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
-- Name: settlement_batches_ledger_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX settlement_batches_ledger_idx ON ledger.settlement_batches USING btree (ledger_id, settlement_date, id);


--
-- Name: settlement_items_batch_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX settlement_items_batch_idx ON ledger.settlement_items USING btree (batch_id, id);


--
-- Name: verification_runs_ledger_started_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX verification_runs_ledger_started_idx ON ledger.verification_runs USING btree (ledger_id, started_at);


--
-- Name: webhook_deliveries_due_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_deliveries_due_idx ON ledger.webhook_deliveries USING btree (next_attempt_at) WHERE (status = 'PENDING'::text);


--
-- Name: webhook_deliveries_endpoint_completed_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_deliveries_endpoint_completed_idx ON ledger.webhook_deliveries USING btree (endpoint_id, completed_at DESC) WHERE (completed_at IS NOT NULL);


--
-- Name: webhook_deliveries_endpoint_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_deliveries_endpoint_idx ON ledger.webhook_deliveries USING btree (endpoint_id, created_at DESC, id DESC);


--
-- Name: webhook_deliveries_lease_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_deliveries_lease_idx ON ledger.webhook_deliveries USING btree (lease_until) WHERE (status = 'DELIVERING'::text);


--
-- Name: webhook_deliveries_unrecorded_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_deliveries_unrecorded_idx ON ledger.webhook_deliveries USING btree (endpoint_id) WHERE ((status = 'FAILED'::text) AND (last_error_class = 'ATTEMPTS_EXHAUSTED_UNRECORDED'::text));


--
-- Name: webhook_delivery_attempts_delivery_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_delivery_attempts_delivery_idx ON ledger.webhook_delivery_attempts USING btree (delivery_id, attempt_no);


--
-- Name: webhook_endpoints_merchant_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_endpoints_merchant_idx ON ledger.webhook_endpoints USING btree (merchant_id, status);


--
-- Name: webhook_secrets_one_active; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX webhook_secrets_one_active ON ledger.webhook_secrets USING btree (endpoint_id) WHERE (status = 'ACTIVE'::text);


--
-- Name: webhook_secrets_retiring_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_secrets_retiring_idx ON ledger.webhook_secrets USING btree (retires_at) WHERE (status = 'RETIRING'::text);


--
-- Name: webhook_secrets_signing_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX webhook_secrets_signing_idx ON ledger.webhook_secrets USING btree (endpoint_id) WHERE (status = ANY (ARRAY['ACTIVE'::text, 'RETIRING'::text]));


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
-- Name: business_calendars business_calendars_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER business_calendars_guard BEFORE INSERT OR DELETE OR UPDATE ON ledger.business_calendars FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();


--
-- Name: business_calendars business_calendars_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER business_calendars_no_truncate BEFORE TRUNCATE ON ledger.business_calendars FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: calendar_holidays calendar_holidays_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER calendar_holidays_guard BEFORE DELETE OR UPDATE ON ledger.calendar_holidays FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();


--
-- Name: calendar_holidays calendar_holidays_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER calendar_holidays_no_truncate BEFORE TRUNCATE ON ledger.calendar_holidays FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: ledger_transactions ledger_transactions_settlement_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_settlement_recorded AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = 'SETTLEMENT'::text)) EXECUTE FUNCTION ledger.check_settlement_transaction_row();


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
-- Name: processor_fee_schedules processor_fee_schedules_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processor_fee_schedules_guard BEFORE DELETE OR UPDATE ON ledger.processor_fee_schedules FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();


--
-- Name: processor_fee_schedules processor_fee_schedules_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER processor_fee_schedules_no_truncate BEFORE TRUNCATE ON ledger.processor_fee_schedules FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: settlement_batches settlement_batches_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER settlement_batches_consistent AFTER UPDATE OF status ON ledger.settlement_batches DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_settlement_batch_row();


--
-- Name: settlement_batches settlement_batches_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_batches_guard BEFORE INSERT OR DELETE OR UPDATE ON ledger.settlement_batches FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_batch();


--
-- Name: settlement_batches settlement_batches_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_batches_no_truncate BEFORE TRUNCATE ON ledger.settlement_batches FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: settlement_batches settlement_batches_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER settlement_batches_outbox_complete AFTER UPDATE OF status ON ledger.settlement_batches DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.status = 'CLOSED'::text)) EXECUTE FUNCTION ledger.require_outbox_event('settlement_batches');


--
-- Name: settlement_items settlement_items_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_items_guard BEFORE INSERT OR DELETE OR UPDATE ON ledger.settlement_items FOR EACH ROW EXECUTE FUNCTION ledger.check_settlement_item();


--
-- Name: settlement_items settlement_items_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_items_no_truncate BEFORE TRUNCATE ON ledger.settlement_items FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: settlement_terms settlement_terms_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_terms_guard BEFORE DELETE OR UPDATE ON ledger.settlement_terms FOR EACH ROW EXECUTE FUNCTION ledger.guard_settlement_reference();


--
-- Name: settlement_terms settlement_terms_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_terms_no_truncate BEFORE TRUNCATE ON ledger.settlement_terms FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: webhook_deliveries webhook_deliveries_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_deliveries_guard BEFORE UPDATE ON ledger.webhook_deliveries FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_delivery();


--
-- Name: webhook_deliveries webhook_deliveries_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_deliveries_no_truncate BEFORE TRUNCATE ON ledger.webhook_deliveries FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: webhook_deliveries webhook_deliveries_retained; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_deliveries_retained BEFORE DELETE ON ledger.webhook_deliveries FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_delivery_attempts_guard BEFORE UPDATE ON ledger.webhook_delivery_attempts FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_attempt();


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_delivery_attempts_no_truncate BEFORE TRUNCATE ON ledger.webhook_delivery_attempts FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_retained; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_delivery_attempts_retained BEFORE DELETE ON ledger.webhook_delivery_attempts FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();


--
-- Name: webhook_endpoints webhook_endpoints_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_endpoints_guard BEFORE UPDATE ON ledger.webhook_endpoints FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_endpoint();


--
-- Name: webhook_endpoints webhook_endpoints_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_endpoints_no_truncate BEFORE TRUNCATE ON ledger.webhook_endpoints FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: webhook_endpoints webhook_endpoints_retained; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_endpoints_retained BEFORE DELETE ON ledger.webhook_endpoints FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();


--
-- Name: webhook_idempotency_keys webhook_idempotency_keys_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_idempotency_keys_guard BEFORE UPDATE ON ledger.webhook_idempotency_keys FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_idempotency_key();


--
-- Name: webhook_idempotency_keys webhook_idempotency_keys_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_idempotency_keys_no_truncate BEFORE TRUNCATE ON ledger.webhook_idempotency_keys FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: webhook_idempotency_keys webhook_idempotency_keys_retained; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_idempotency_keys_retained BEFORE DELETE ON ledger.webhook_idempotency_keys FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();


--
-- Name: webhook_secrets webhook_secrets_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_secrets_guard BEFORE UPDATE ON ledger.webhook_secrets FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_secret();


--
-- Name: webhook_secrets webhook_secrets_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_secrets_no_truncate BEFORE TRUNCATE ON ledger.webhook_secrets FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: webhook_secrets webhook_secrets_retained; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER webhook_secrets_retained BEFORE DELETE ON ledger.webhook_secrets FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();


--
-- Name: batch_job_execution_context job_exec_ctx_fk; Type: FK CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_job_execution_context
    ADD CONSTRAINT job_exec_ctx_fk FOREIGN KEY (job_execution_id) REFERENCES batch.batch_job_execution(job_execution_id);


--
-- Name: batch_job_execution_params job_exec_params_fk; Type: FK CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_job_execution_params
    ADD CONSTRAINT job_exec_params_fk FOREIGN KEY (job_execution_id) REFERENCES batch.batch_job_execution(job_execution_id);


--
-- Name: batch_step_execution job_exec_step_fk; Type: FK CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_step_execution
    ADD CONSTRAINT job_exec_step_fk FOREIGN KEY (job_execution_id) REFERENCES batch.batch_job_execution(job_execution_id);


--
-- Name: batch_job_execution job_inst_exec_fk; Type: FK CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_job_execution
    ADD CONSTRAINT job_inst_exec_fk FOREIGN KEY (job_instance_id) REFERENCES batch.batch_job_instance(job_instance_id);


--
-- Name: batch_step_execution_context step_exec_ctx_fk; Type: FK CONSTRAINT; Schema: batch; Owner: ledgerline_owner
--

ALTER TABLE ONLY batch.batch_step_execution_context
    ADD CONSTRAINT step_exec_ctx_fk FOREIGN KEY (step_execution_id) REFERENCES batch.batch_step_execution(step_execution_id);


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
-- Name: business_calendars business_calendars_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.business_calendars
    ADD CONSTRAINT business_calendars_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: calendar_holidays calendar_holidays_calendar_code_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.calendar_holidays
    ADD CONSTRAINT calendar_holidays_calendar_code_fkey FOREIGN KEY (calendar_code) REFERENCES ledger.business_calendars(code);


--
-- Name: calendar_holidays calendar_holidays_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.calendar_holidays
    ADD CONSTRAINT calendar_holidays_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: processor_fee_schedules processor_fee_schedules_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_fee_schedules
    ADD CONSTRAINT processor_fee_schedules_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: processor_fee_schedules processor_fee_schedules_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_fee_schedules
    ADD CONSTRAINT processor_fee_schedules_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: processor_fee_schedules processor_fee_schedules_integration_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_fee_schedules
    ADD CONSTRAINT processor_fee_schedules_integration_id_fkey FOREIGN KEY (integration_id) REFERENCES ledger.processor_integrations(id);


--
-- Name: processor_fee_schedules processor_fee_schedules_updated_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.processor_fee_schedules
    ADD CONSTRAINT processor_fee_schedules_updated_by_api_key_id_fkey FOREIGN KEY (updated_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: settlement_batches settlement_batches_closed_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_closed_by_api_key_id_fkey FOREIGN KEY (closed_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: settlement_batches settlement_batches_integration_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_integration_id_fkey FOREIGN KEY (integration_id) REFERENCES ledger.processor_integrations(id);


--
-- Name: settlement_batches settlement_batches_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: settlement_batches settlement_batches_processor_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_processor_fk FOREIGN KEY (processor_id, ledger_id, currency) REFERENCES ledger.processors(id, ledger_id, currency);


--
-- Name: settlement_batches settlement_batches_transaction_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_batches
    ADD CONSTRAINT settlement_batches_transaction_fk FOREIGN KEY (settlement_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: settlement_items settlement_items_batch_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_items
    ADD CONSTRAINT settlement_items_batch_id_fkey FOREIGN KEY (batch_id) REFERENCES ledger.settlement_batches(id);


--
-- Name: settlement_items settlement_items_payment_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_items
    ADD CONSTRAINT settlement_items_payment_id_fkey FOREIGN KEY (payment_id) REFERENCES ledger.payment_intents(id);


--
-- Name: settlement_items settlement_items_refund_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_items
    ADD CONSTRAINT settlement_items_refund_id_fkey FOREIGN KEY (refund_id) REFERENCES ledger.payment_refunds(id);


--
-- Name: settlement_items settlement_items_source_transaction_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_items
    ADD CONSTRAINT settlement_items_source_transaction_id_fkey FOREIGN KEY (source_transaction_id) REFERENCES ledger.ledger_transactions(id);


--
-- Name: settlement_terms settlement_terms_calendar_code_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_terms
    ADD CONSTRAINT settlement_terms_calendar_code_fkey FOREIGN KEY (calendar_code) REFERENCES ledger.business_calendars(code);


--
-- Name: settlement_terms settlement_terms_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_terms
    ADD CONSTRAINT settlement_terms_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: settlement_terms settlement_terms_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_terms
    ADD CONSTRAINT settlement_terms_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: settlement_terms settlement_terms_integration_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_terms
    ADD CONSTRAINT settlement_terms_integration_id_fkey FOREIGN KEY (integration_id) REFERENCES ledger.processor_integrations(id);


--
-- Name: settlement_terms settlement_terms_updated_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_terms
    ADD CONSTRAINT settlement_terms_updated_by_api_key_id_fkey FOREIGN KEY (updated_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: webhook_deliveries webhook_deliveries_endpoint_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_endpoint_id_fkey FOREIGN KEY (endpoint_id) REFERENCES ledger.webhook_endpoints(id);


--
-- Name: webhook_delivery_attempts webhook_delivery_attempts_delivery_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_delivery_attempts
    ADD CONSTRAINT webhook_delivery_attempts_delivery_id_fkey FOREIGN KEY (delivery_id) REFERENCES ledger.webhook_deliveries(id);


--
-- Name: webhook_endpoints webhook_endpoints_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: webhook_endpoints webhook_endpoints_merchant_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_merchant_fk FOREIGN KEY (merchant_id, ledger_id) REFERENCES ledger.merchants(id, ledger_id);


--
-- Name: webhook_endpoints webhook_endpoints_updated_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_endpoints
    ADD CONSTRAINT webhook_endpoints_updated_by_api_key_id_fkey FOREIGN KEY (updated_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: webhook_idempotency_keys webhook_idempotency_keys_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_idempotency_keys
    ADD CONSTRAINT webhook_idempotency_keys_api_key_id_fkey FOREIGN KEY (api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: webhook_secrets webhook_secrets_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_secrets
    ADD CONSTRAINT webhook_secrets_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: webhook_secrets webhook_secrets_endpoint_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.webhook_secrets
    ADD CONSTRAINT webhook_secrets_endpoint_id_fkey FOREIGN KEY (endpoint_id) REFERENCES ledger.webhook_endpoints(id);


--
-- Name: SCHEMA batch; Type: ACL; Schema: -; Owner: ledgerline_owner
--

GRANT USAGE ON SCHEMA batch TO ledgerline_app;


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
-- Name: FUNCTION check_settlement_batch(p_batch_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_settlement_batch(p_batch_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_settlement_batch(p_batch_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_settlement_batch_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_settlement_batch_row() FROM PUBLIC;


--
-- Name: FUNCTION check_settlement_item(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_settlement_item() FROM PUBLIC;


--
-- Name: FUNCTION check_settlement_transaction(p_transaction_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_settlement_transaction(p_transaction_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_settlement_transaction(p_transaction_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_settlement_transaction_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_settlement_transaction_row() FROM PUBLIC;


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
-- Name: FUNCTION guard_settlement_batch(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_settlement_batch() FROM PUBLIC;


--
-- Name: FUNCTION guard_settlement_reference(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_settlement_reference() FROM PUBLIC;


--
-- Name: FUNCTION guard_transaction_immutability(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_transaction_immutability() FROM PUBLIC;


--
-- Name: FUNCTION guard_webhook_attempt(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_webhook_attempt() FROM PUBLIC;


--
-- Name: FUNCTION guard_webhook_delivery(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_webhook_delivery() FROM PUBLIC;


--
-- Name: FUNCTION guard_webhook_endpoint(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_webhook_endpoint() FROM PUBLIC;


--
-- Name: FUNCTION guard_webhook_idempotency_key(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_webhook_idempotency_key() FROM PUBLIC;


--
-- Name: FUNCTION guard_webhook_secret(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_webhook_secret() FROM PUBLIC;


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
-- Name: TABLE batch_job_execution; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,UPDATE ON TABLE batch.batch_job_execution TO ledgerline_app;


--
-- Name: TABLE batch_job_execution_context; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,UPDATE ON TABLE batch.batch_job_execution_context TO ledgerline_app;


--
-- Name: TABLE batch_job_execution_params; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE batch.batch_job_execution_params TO ledgerline_app;


--
-- Name: SEQUENCE batch_job_execution_seq; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT USAGE ON SEQUENCE batch.batch_job_execution_seq TO ledgerline_app;


--
-- Name: TABLE batch_job_instance; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE batch.batch_job_instance TO ledgerline_app;


--
-- Name: SEQUENCE batch_job_instance_seq; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT USAGE ON SEQUENCE batch.batch_job_instance_seq TO ledgerline_app;


--
-- Name: TABLE batch_step_execution; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,UPDATE ON TABLE batch.batch_step_execution TO ledgerline_app;


--
-- Name: TABLE batch_step_execution_context; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,UPDATE ON TABLE batch.batch_step_execution_context TO ledgerline_app;


--
-- Name: SEQUENCE batch_step_execution_seq; Type: ACL; Schema: batch; Owner: ledgerline_owner
--

GRANT USAGE ON SEQUENCE batch.batch_step_execution_seq TO ledgerline_app;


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
-- Name: TABLE business_calendars; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.business_calendars TO ledgerline_app;


--
-- Name: TABLE calendar_holidays; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,DELETE ON TABLE ledger.calendar_holidays TO ledgerline_app;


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
-- Name: TABLE processor_fee_schedules; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.processor_fee_schedules TO ledgerline_app;


--
-- Name: COLUMN processor_fee_schedules.fee_bps; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(fee_bps) ON TABLE ledger.processor_fee_schedules TO ledgerline_app;


--
-- Name: COLUMN processor_fee_schedules.fee_fixed_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(fee_fixed_minor) ON TABLE ledger.processor_fee_schedules TO ledgerline_app;


--
-- Name: COLUMN processor_fee_schedules.refund_fee_policy; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(refund_fee_policy) ON TABLE ledger.processor_fee_schedules TO ledgerline_app;


--
-- Name: COLUMN processor_fee_schedules.updated_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_by_api_key_id) ON TABLE ledger.processor_fee_schedules TO ledgerline_app;


--
-- Name: COLUMN processor_fee_schedules.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.processor_fee_schedules TO ledgerline_app;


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
-- Name: TABLE settlement_batches; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.gross_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(gross_minor) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.fee_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(fee_minor) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.net_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(net_minor) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.item_count; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(item_count) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.settlement_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(settlement_transaction_id) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.closed_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(closed_by_api_key_id) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: COLUMN settlement_batches.closed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(closed_at) ON TABLE ledger.settlement_batches TO ledgerline_app;


--
-- Name: TABLE settlement_items; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.settlement_items TO ledgerline_app;


--
-- Name: TABLE settlement_terms; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.settlement_terms TO ledgerline_app;


--
-- Name: COLUMN settlement_terms.calendar_code; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(calendar_code) ON TABLE ledger.settlement_terms TO ledgerline_app;


--
-- Name: COLUMN settlement_terms.cutoff_local_time; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(cutoff_local_time) ON TABLE ledger.settlement_terms TO ledgerline_app;


--
-- Name: COLUMN settlement_terms.settlement_lag_business_days; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(settlement_lag_business_days) ON TABLE ledger.settlement_terms TO ledgerline_app;


--
-- Name: COLUMN settlement_terms.updated_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_by_api_key_id) ON TABLE ledger.settlement_terms TO ledgerline_app;


--
-- Name: COLUMN settlement_terms.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.settlement_terms TO ledgerline_app;


--
-- Name: TABLE verification_runs; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.verification_runs TO ledgerline_app;


--
-- Name: TABLE webhook_deliveries; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.attempt_count; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(attempt_count) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.cycle_attempts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(cycle_attempts) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.redeliveries; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(redeliveries) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.next_attempt_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(next_attempt_at) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.lease_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(lease_id) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.lease_until; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(lease_until) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.last_http_status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(last_http_status) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.last_error_class; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(last_error_class) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.completed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(completed_at) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: COLUMN webhook_deliveries.max_attempts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(max_attempts) ON TABLE ledger.webhook_deliveries TO ledgerline_app;


--
-- Name: TABLE webhook_delivery_attempts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.webhook_delivery_attempts TO ledgerline_app;


--
-- Name: COLUMN webhook_delivery_attempts.finished_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(finished_at) ON TABLE ledger.webhook_delivery_attempts TO ledgerline_app;


--
-- Name: COLUMN webhook_delivery_attempts.http_status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(http_status) ON TABLE ledger.webhook_delivery_attempts TO ledgerline_app;


--
-- Name: COLUMN webhook_delivery_attempts.latency_ms; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(latency_ms) ON TABLE ledger.webhook_delivery_attempts TO ledgerline_app;


--
-- Name: COLUMN webhook_delivery_attempts.error_class; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(error_class) ON TABLE ledger.webhook_delivery_attempts TO ledgerline_app;


--
-- Name: COLUMN webhook_delivery_attempts.response_excerpt; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(response_excerpt) ON TABLE ledger.webhook_delivery_attempts TO ledgerline_app;


--
-- Name: TABLE webhook_endpoints; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.webhook_endpoints TO ledgerline_app;


--
-- Name: COLUMN webhook_endpoints.url; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(url) ON TABLE ledger.webhook_endpoints TO ledgerline_app;


--
-- Name: COLUMN webhook_endpoints.enabled_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(enabled_events) ON TABLE ledger.webhook_endpoints TO ledgerline_app;


--
-- Name: COLUMN webhook_endpoints.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.webhook_endpoints TO ledgerline_app;


--
-- Name: COLUMN webhook_endpoints.disabled_reason; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(disabled_reason) ON TABLE ledger.webhook_endpoints TO ledgerline_app;


--
-- Name: COLUMN webhook_endpoints.updated_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_by_api_key_id) ON TABLE ledger.webhook_endpoints TO ledgerline_app;


--
-- Name: COLUMN webhook_endpoints.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.webhook_endpoints TO ledgerline_app;


--
-- Name: TABLE webhook_idempotency_keys; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.webhook_idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN webhook_idempotency_keys.resource_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resource_id) ON TABLE ledger.webhook_idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN webhook_idempotency_keys.response_status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(response_status) ON TABLE ledger.webhook_idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN webhook_idempotency_keys.response_body; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(response_body) ON TABLE ledger.webhook_idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN webhook_idempotency_keys.response_location; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(response_location) ON TABLE ledger.webhook_idempotency_keys TO ledgerline_app;


--
-- Name: COLUMN webhook_idempotency_keys.completed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(completed_at) ON TABLE ledger.webhook_idempotency_keys TO ledgerline_app;


--
-- Name: TABLE webhook_secrets; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.webhook_secrets TO ledgerline_app;


--
-- Name: COLUMN webhook_secrets.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.webhook_secrets TO ledgerline_app;


--
-- Name: COLUMN webhook_secrets.retires_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(retires_at) ON TABLE ledger.webhook_secrets TO ledgerline_app;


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

\unrestrict ERnDM2DEPSEjMscQbYuyXDSzeysywsG291aytlu3MUsXcoG5MQv83IISx1GPdfR

