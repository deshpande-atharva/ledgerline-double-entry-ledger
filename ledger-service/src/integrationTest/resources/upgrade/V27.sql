--
-- PostgreSQL database dump
--

\restrict oNjnRQropZVFG7vhgszTsY38pB3N7cWJutXLZV48KF61PgT3OI9zZt4hdw142wT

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
-- Name: add_business_days(text, date, integer); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.add_business_days(p_calendar text, p_date date, p_days integer) RETURNS date
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    d date := p_date;
    n integer := p_days;
BEGIN
    WHILE n > 0 LOOP
        d := ledger.next_business_day_on_or_after(p_calendar, d + 1);
        n := n - 1;
    END LOOP;
    RETURN d;
END;
$$;


ALTER FUNCTION ledger.add_business_days(p_calendar text, p_date date, p_days integer) OWNER TO ledgerline_owner;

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
    ELSIF txn_kind IN ('PAYOUT', 'PAYOUT_REVERSAL') THEN
        PERFORM ledger.check_payout_transaction(NEW.transaction_id);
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
-- Name: check_payout(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payout(p_payout_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    p          record;
    payable    uuid;
    transit    uuid;
    sums       record;
    txn        record;
    f          record;
    mismatches bigint;
BEGIN
    SELECT * INTO p FROM ledger.payouts WHERE id = p_payout_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;

    SELECT count(*) AS n, coalesce(sum(merchant_amount_minor), 0) AS total,
           count(*) FILTER (WHERE active) AS active_n
    INTO sums FROM ledger.payout_items WHERE payout_id = p.id;
    IF sums.n <> p.item_count OR sums.total <> p.amount_minor THEN
        RAISE EXCEPTION 'payout %: amount % over % items, but its items sum to % over %',
            p.id, p.amount_minor, p.item_count, sums.total, sums.n USING ERRCODE = 'LL152';
    END IF;
    IF (p.status IN ('CANCELED', 'RETURNED') AND sums.active_n <> 0)
       OR (p.status NOT IN ('CANCELED', 'RETURNED') AND sums.active_n <> sums.n) THEN
        RAISE EXCEPTION 'payout % is % with % of % items active', p.id, p.status, sums.active_n,
            sums.n USING ERRCODE = 'LL152';
    END IF;

    SELECT payable_account_id INTO payable FROM ledger.merchants_view WHERE merchant_id = p.merchant_id;
    SELECT account_id INTO transit FROM ledger.account_balances_view
    WHERE ledger_id = p.ledger_id AND currency = p.currency AND system_role = 'PAYOUTS_IN_TRANSIT';

    SELECT DISTINCT kind, transaction_status INTO txn FROM ledger.transaction_entries_view
    WHERE transaction_id = p.payout_transaction_id;
    IF txn.kind IS DISTINCT FROM 'PAYOUT' OR txn.transaction_status IS DISTINCT FROM 'POSTED' THEN
        RAISE EXCEPTION 'payout %: transaction % is not a POSTED PAYOUT', p.id,
            p.payout_transaction_id USING ERRCODE = 'LL152';
    END IF;
    WITH expected (account_id, currency, direction, amount_minor, entry_status) AS (
        VALUES (payable, p.currency::char(3), 'DEBIT'::text, p.amount_minor, 'POSTED'::text),
               (transit, p.currency::char(3), 'CREDIT'::text, p.amount_minor, 'POSTED'::text)),
    actual AS (
        SELECT account_id, currency, direction, amount_minor, entry_status
        FROM ledger.transaction_entries_view WHERE transaction_id = p.payout_transaction_id)
    SELECT count(*) INTO mismatches
    FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
    IF mismatches > 0 THEN
        RAISE EXCEPTION 'payout %: transaction % does not move % from the merchant payable to'
            ' payouts in transit', p.id, p.payout_transaction_id, p.amount_minor
            USING ERRCODE = 'LL152';
    END IF;

    IF p.reversal_transaction_id IS NOT NULL THEN
        SELECT DISTINCT kind, transaction_status INTO txn FROM ledger.transaction_entries_view
        WHERE transaction_id = p.reversal_transaction_id;
        IF txn.kind IS DISTINCT FROM 'PAYOUT_REVERSAL'
           OR txn.transaction_status IS DISTINCT FROM 'POSTED' THEN
            RAISE EXCEPTION 'payout %: transaction % is not a POSTED PAYOUT_REVERSAL', p.id,
                p.reversal_transaction_id USING ERRCODE = 'LL152';
        END IF;
        WITH expected AS (
            SELECT account_id, currency,
                   CASE direction WHEN 'DEBIT' THEN 'CREDIT' ELSE 'DEBIT' END AS direction,
                   amount_minor, entry_status
            FROM ledger.transaction_entries_view WHERE transaction_id = p.payout_transaction_id),
        actual AS (
            SELECT account_id, currency, direction, amount_minor, entry_status
            FROM ledger.transaction_entries_view WHERE transaction_id = p.reversal_transaction_id)
        SELECT count(*) INTO mismatches
        FROM ((SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)
              UNION ALL
              (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected)) d;
        IF mismatches > 0 THEN
            RAISE EXCEPTION 'payout %: transaction % does not mirror transaction %', p.id,
                p.reversal_transaction_id, p.payout_transaction_id USING ERRCODE = 'LL152';
        END IF;
    END IF;

    IF p.payout_file_id IS NOT NULL THEN
        SELECT ledger_id, currency, payout_date INTO f FROM ledger.payout_files
        WHERE id = p.payout_file_id;
        IF f.ledger_id <> p.ledger_id OR f.currency <> p.currency OR f.payout_date <> p.payout_date THEN
            RAISE EXCEPTION 'payout %: file % is for another ledger, currency or date', p.id,
                p.payout_file_id USING ERRCODE = 'LL152';
        END IF;
    END IF;

    IF EXISTS (
        SELECT s FROM unnest(CASE p.status
                WHEN 'CREATED' THEN ARRAY['CREATED']
                WHEN 'SUBMITTED' THEN ARRAY['CREATED', 'SUBMITTED']
                WHEN 'PAID' THEN ARRAY['CREATED', 'SUBMITTED', 'PAID']
                WHEN 'RETURNED' THEN ARRAY['CREATED', 'SUBMITTED', 'RETURNED']
                ELSE ARRAY['CREATED', 'CANCELED'] END) AS s
        WHERE NOT EXISTS (SELECT 1 FROM ledger.payout_events e
                          WHERE e.payout_id = p.id AND e.status = s)) THEN
        RAISE EXCEPTION 'payout % is % without an event for every state it reached', p.id,
            p.status USING ERRCODE = 'LL152';
    END IF;
END;
$$;


ALTER FUNCTION ledger.check_payout(p_payout_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_payout_file(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payout_file(p_file_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    f    record;
    sums record;
BEGIN
    SELECT * INTO f FROM ledger.payout_files WHERE id = p_file_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    SELECT count(*) AS n, coalesce(sum(amount_minor), 0) AS total INTO sums
    FROM ledger.payouts WHERE payout_file_id = f.id;
    IF sums.n <> f.payout_count OR sums.total <> f.total_minor THEN
        RAISE EXCEPTION 'payout file %: % payouts totalling %, but its payouts are % totalling %',
            f.id, f.payout_count, f.total_minor, sums.n, sums.total USING ERRCODE = 'LL154';
    END IF;
END;
$$;


ALTER FUNCTION ledger.check_payout_file(p_file_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_payout_file_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payout_file_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_TABLE_NAME = 'payout_files' THEN
        PERFORM ledger.check_payout_file(NEW.id);
    ELSIF NEW.payout_file_id IS NOT NULL THEN
        PERFORM ledger.check_payout_file(NEW.payout_file_id);
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payout_file_row() OWNER TO ledgerline_owner;

--
-- Name: check_payout_funded(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payout_funded() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    available bigint;
BEGIN
    SELECT b.available_minor INTO available
    FROM ledger.merchants_view m
    JOIN ledger.account_balances_view b ON b.account_id = m.payable_account_id
    WHERE m.merchant_id = NEW.merchant_id;
    IF available < 0 THEN
        RAISE EXCEPTION 'payout % would leave the payable of merchant % at %', NEW.id,
            NEW.merchant_id, available USING ERRCODE = 'LL155';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payout_funded() OWNER TO ledgerline_owner;

--
-- Name: check_payout_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payout_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_TABLE_NAME = 'payouts' THEN
        PERFORM ledger.check_payout(NEW.id);
    ELSE
        PERFORM ledger.check_payout(NEW.payout_id);
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payout_row() OWNER TO ledgerline_owner;

--
-- Name: check_payout_transaction(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payout_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    payout_id uuid;
    owners    bigint;
BEGIN
    SELECT count(*), min(id::text)::uuid INTO owners, payout_id FROM ledger.payouts
    WHERE payout_transaction_id = p_transaction_id OR reversal_transaction_id = p_transaction_id;
    IF owners <> 1 THEN
        RAISE EXCEPTION 'payout transaction % belongs to % payouts', p_transaction_id, owners
            USING ERRCODE = 'LL153';
    END IF;
    PERFORM ledger.check_payout(payout_id);
END;
$$;


ALTER FUNCTION ledger.check_payout_transaction(p_transaction_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_payout_transaction_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_payout_transaction_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    PERFORM ledger.check_payout_transaction(NEW.id);
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_payout_transaction_row() OWNER TO ledgerline_owner;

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

    IF target.status <> 'POSTED'
       OR target.kind IN ('REVERSAL', 'SETTLEMENT', 'PAYOUT', 'PAYOUT_REVERSAL')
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
-- Name: guard_merchant_payout_settings(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_merchant_payout_settings() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payout settings are retained; disable payouts instead'
            USING ERRCODE = 'LL150';
    END IF;
    IF NEW.merchant_id <> OLD.merchant_id OR NEW.ledger_id <> OLD.ledger_id
       OR NEW.currency <> OLD.currency OR NEW.created_at <> OLD.created_at
       OR NEW.created_by_api_key_id <> OLD.created_by_api_key_id THEN
        RAISE EXCEPTION 'payout settings of merchant %: identity columns are immutable',
            OLD.merchant_id USING ERRCODE = 'LL150';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_merchant_payout_settings() OWNER TO ledgerline_owner;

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
-- Name: guard_payout(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payout() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    keep text[] := ARRAY['status', 'reversal_transaction_id', 'payout_file_id', 'return_reason',
                         'outcome_by_api_key_id', 'submitted_at', 'paid_at', 'returned_at',
                         'canceled_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payouts are retained; delete of % rejected', OLD.id USING ERRCODE = 'LL150';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'CREATED' THEN
            RAISE EXCEPTION 'a payout is created CREATED' USING ERRCODE = 'LL150';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status IN ('PAID', 'RETURNED', 'CANCELED') THEN
        RAISE EXCEPTION 'payout % is % and final', OLD.id, OLD.status USING ERRCODE = 'LL150';
    END IF;
    IF (to_jsonb(NEW) - keep) IS DISTINCT FROM (to_jsonb(OLD) - keep) THEN
        RAISE EXCEPTION 'payout %: identity columns are immutable', OLD.id USING ERRCODE = 'LL150';
    END IF;
    IF NOT ((OLD.status = 'CREATED' AND NEW.status IN ('SUBMITTED', 'CANCELED'))
            OR (OLD.status = 'SUBMITTED' AND NEW.status IN ('PAID', 'RETURNED'))) THEN
        RAISE EXCEPTION 'payout %: % -> % is not a legal transition', OLD.id, OLD.status,
            NEW.status USING ERRCODE = 'LL150';
    END IF;
    IF OLD.payout_file_id IS NOT NULL AND NEW.payout_file_id IS DISTINCT FROM OLD.payout_file_id THEN
        RAISE EXCEPTION 'payout %: the payout file is fixed once submitted', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_payout() OWNER TO ledgerline_owner;

--
-- Name: guard_payout_item(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payout_item() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    p      record;
    src    record;
    cfg    record;
    zone   text;
    avail  date;
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payout items are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF (to_jsonb(NEW) - ARRAY['active', 'deactivated_at'])
               IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['active', 'deactivated_at'])
           OR NOT (OLD.active AND NOT NEW.active) THEN
            RAISE EXCEPTION 'payout item %: only deactivation is allowed', OLD.id
                USING ERRCODE = 'LL150';
        END IF;
        SELECT status INTO p FROM ledger.payouts WHERE id = OLD.payout_id;
        IF p.status NOT IN ('CANCELED', 'RETURNED') THEN
            RAISE EXCEPTION 'payout item %: its payout is %; items are released only by a cancel or return',
                OLD.id, p.status USING ERRCODE = 'LL150';
        END IF;
        RETURN NEW;
    END IF;

    SELECT id, status, ledger_id, merchant_id, currency, payout_date INTO p
    FROM ledger.payouts WHERE id = NEW.payout_id;
    IF p.status <> 'CREATED' OR NOT NEW.active THEN
        RAISE EXCEPTION 'payout item % must enter its CREATED payout active', NEW.id
            USING ERRCODE = 'LL151';
    END IF;
    SELECT * INTO src FROM ledger.merchant_payable_movements_view v
    WHERE v.transaction_id = NEW.source_transaction_id;
    IF NOT FOUND OR src.merchant_id <> p.merchant_id OR src.ledger_id <> p.ledger_id
       OR src.currency <> p.currency OR src.merchant_amount_minor <> NEW.merchant_amount_minor
       OR src.movement <> NEW.movement THEN
        RAISE EXCEPTION 'payout item %: transaction % did not move % on the payable of merchant %',
            NEW.id, NEW.source_transaction_id, NEW.merchant_amount_minor, p.merchant_id
            USING ERRCODE = 'LL151';
    END IF;
    IF src.method = 'CARD' THEN
        IF NOT EXISTS (SELECT 1 FROM ledger.settled_items_view s
                       WHERE s.source_transaction_id = NEW.source_transaction_id) THEN
            RAISE EXCEPTION 'payout item %: card transaction % is not in a closed settlement batch',
                NEW.id, NEW.source_transaction_id USING ERRCODE = 'LL151';
        END IF;
    ELSE
        SELECT calendar_code, wallet_hold_business_days INTO cfg
        FROM ledger.merchant_payout_settings WHERE merchant_id = p.merchant_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'payout item %: merchant % has no payout settings', NEW.id, p.merchant_id
                USING ERRCODE = 'LL151';
        END IF;
        SELECT time_zone INTO zone FROM ledger.business_calendars_view WHERE code = cfg.calendar_code;
        avail := ledger.add_business_days(
            cfg.calendar_code,
            ledger.next_business_day_on_or_after(
                cfg.calendar_code, (src.effective_at AT TIME ZONE zone)::date),
            cfg.wallet_hold_business_days);
        IF avail > p.payout_date THEN
            RAISE EXCEPTION 'payout item %: wallet transaction % is payable from %, after %',
                NEW.id, NEW.source_transaction_id, avail, p.payout_date USING ERRCODE = 'LL151';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_payout_item() OWNER TO ledgerline_owner;

--
-- Name: guard_payout_record(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payout_record() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    RAISE EXCEPTION '% rows are immutable; % rejected', TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'LL150';
END;
$$;


ALTER FUNCTION ledger.guard_payout_record() OWNER TO ledgerline_owner;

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
-- Name: is_business_day(text, date); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.is_business_day(p_calendar text, p_date date) RETURNS boolean
    LANGUAGE sql STABLE
    AS $$
SELECT extract(isodow FROM p_date) < 6
   AND NOT EXISTS (SELECT 1 FROM ledger.calendar_holidays_view h
                   WHERE h.calendar_code = p_calendar AND h.holiday_date = p_date)
$$;


ALTER FUNCTION ledger.is_business_day(p_calendar text, p_date date) OWNER TO ledgerline_owner;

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
-- Name: next_business_day_on_or_after(text, date); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.next_business_day_on_or_after(p_calendar text, p_date date) RETURNS date
    LANGUAGE plpgsql STABLE
    AS $$
DECLARE
    d date := p_date;
BEGIN
    FOR i IN 1..3660 LOOP
        IF ledger.is_business_day(p_calendar, d) THEN
            RETURN d;
        END IF;
        d := d + 1;
    END LOOP;
    RAISE EXCEPTION 'calendar % has no business day within ten years of %', p_calendar, p_date;
END;
$$;


ALTER FUNCTION ledger.next_business_day_on_or_after(p_calendar text, p_date date) OWNER TO ledgerline_owner;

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
    ELSIF source = 'payout_events' THEN
        aggregate := NEW.payout_id;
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
        WHEN 'payout_events' THEN EXISTS (
            SELECT 1 FROM ledger.payout_events e
            WHERE e.id = NEW.source_id AND e.payout_id = NEW.aggregate_id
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
             'payment.partially_refunded', 'refund.succeeded', 'refund.failed', 'webhook.ping',
             'payout.created', 'payout.paid', 'payout.returned', 'payout.canceled']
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
    CONSTRAINT accounts_payouts_in_transit_kind CHECK (((system_role IS DISTINCT FROM 'PAYOUTS_IN_TRANSIT'::text) OR ((type = 'LIABILITY'::text) AND (normal_balance = 'CREDIT'::text) AND (NOT allow_negative)))),
    CONSTRAINT accounts_processor_fee_expense_kind CHECK (((system_role IS DISTINCT FROM 'PROCESSOR_FEE_EXPENSE'::text) OR ((type = 'EXPENSE'::text) AND (normal_balance = 'DEBIT'::text)))),
    CONSTRAINT accounts_settlement_clearing_kind CHECK (((system_role IS DISTINCT FROM 'SETTLEMENT_CLEARING'::text) OR ((type = 'ASSET'::text) AND (normal_balance = 'DEBIT'::text) AND allow_negative))),
    CONSTRAINT accounts_system_role_valid CHECK ((system_role = ANY (ARRAY['FX_POSITION'::text, 'FEE_REVENUE'::text, 'SETTLEMENT_CLEARING'::text, 'PROCESSOR_FEE_EXPENSE'::text, 'PAYOUTS_IN_TRANSIT'::text]))),
    CONSTRAINT accounts_type_valid CHECK ((type = ANY (ARRAY['ASSET'::text, 'LIABILITY'::text, 'EQUITY'::text, 'REVENUE'::text, 'EXPENSE'::text])))
);


ALTER TABLE ledger.accounts OWNER TO ledgerline_owner;

--
-- Name: account_balances_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.account_balances_view AS
 SELECT a.id AS account_id,
    a.ledger_id,
    a.currency,
    a.type,
    a.normal_balance,
    a.allow_negative,
    a.system_role,
    b.posted_debits,
    b.posted_credits,
    b.pending_debits,
    b.pending_credits,
        CASE a.normal_balance
            WHEN 'CREDIT'::text THEN (b.posted_credits - b.posted_debits)
            ELSE (b.posted_debits - b.posted_credits)
        END AS posted_minor,
        CASE a.normal_balance
            WHEN 'CREDIT'::text THEN ((b.posted_credits - b.posted_debits) - b.pending_debits)
            ELSE ((b.posted_debits - b.posted_credits) - b.pending_credits)
        END AS available_minor
   FROM (ledger.accounts a
     JOIN ledger.account_balances b ON ((b.account_id = a.id)));


ALTER VIEW ledger.account_balances_view OWNER TO ledgerline_owner;

--
-- Name: VIEW account_balances_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.account_balances_view IS 'Published by the ledger module: each account with its materialized balance, signed by the account''s normal side.';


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
-- Name: business_calendars_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.business_calendars_view AS
 SELECT code,
    time_zone
   FROM ledger.business_calendars c;


ALTER VIEW ledger.business_calendars_view OWNER TO ledgerline_owner;

--
-- Name: VIEW business_calendars_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.business_calendars_view IS 'Published by the settlement module: business calendars and their time zones.';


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
-- Name: calendar_holidays_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.calendar_holidays_view AS
 SELECT calendar_code,
    holiday_date
   FROM ledger.calendar_holidays h;


ALTER VIEW ledger.calendar_holidays_view OWNER TO ledgerline_owner;

--
-- Name: VIEW calendar_holidays_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.calendar_holidays_view IS 'Published by the settlement module: the holidays of each business calendar.';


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
    CONSTRAINT ledger_transactions_kind_valid CHECK ((kind = ANY (ARRAY['STANDARD'::text, 'HOLD_AUTHORIZATION'::text, 'HOLD_CAPTURE'::text, 'REVERSAL'::text, 'ADJUSTMENT'::text, 'FX_CONVERSION'::text, 'PAYMENT_CAPTURE'::text, 'PAYMENT_FEE'::text, 'REFUND'::text, 'SETTLEMENT'::text, 'PAYOUT'::text, 'PAYOUT_REVERSAL'::text]))),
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
-- Name: merchant_payable_movements_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.merchant_payable_movements_view AS
 WITH sources AS (
         SELECT p.capture_transaction_id AS transaction_id,
            p.id AS payment_id,
            NULL::uuid AS refund_id,
            p.merchant_id,
            p.method,
            'CAPTURE'::text AS movement
           FROM ledger.payment_intents p
          WHERE ((p.method = 'CARD'::text) AND (p.capture_transaction_id IS NOT NULL))
        UNION ALL
         SELECT h.capture_transaction_id,
            p.id,
            NULL::uuid AS uuid,
            p.merchant_id,
            p.method,
            'CAPTURE'::text
           FROM (ledger.payment_intents p
             JOIN ledger.holds h ON ((h.id = p.hold_id)))
          WHERE ((p.method = 'WALLET'::text) AND (h.capture_transaction_id IS NOT NULL))
        UNION ALL
         SELECT p.fee_transaction_id,
            p.id,
            NULL::uuid AS uuid,
            p.merchant_id,
            p.method,
            'FEE'::text
           FROM ledger.payment_intents p
          WHERE (p.fee_transaction_id IS NOT NULL)
        UNION ALL
         SELECT r.refund_transaction_id,
            p.id,
            r.id,
            p.merchant_id,
            p.method,
            'REFUND'::text
           FROM (ledger.payment_refunds r
             JOIN ledger.payment_intents p ON ((p.id = r.payment_id)))
          WHERE (r.refund_transaction_id IS NOT NULL)
        )
 SELECT s.transaction_id,
    t.ledger_id,
    m.currency,
    s.merchant_id,
    m.payable_account_id,
    s.payment_id,
    s.refund_id,
    s.method,
    s.movement,
    t.kind,
    t.effective_at,
    sum(
        CASE e.direction
            WHEN 'CREDIT'::text THEN e.amount_minor
            ELSE (- e.amount_minor)
        END) AS merchant_amount_minor
   FROM (((sources s
     JOIN ledger.merchants m ON ((m.id = s.merchant_id)))
     JOIN ledger.ledger_transactions t ON (((t.id = s.transaction_id) AND (t.status = 'POSTED'::text))))
     JOIN ledger.entries e ON (((e.transaction_id = t.id) AND (e.account_id = m.payable_account_id) AND (e.status = 'POSTED'::text))))
  GROUP BY s.transaction_id, t.ledger_id, m.currency, s.merchant_id, m.payable_account_id, s.payment_id, s.refund_id, s.method, s.movement, t.kind, t.effective_at;


ALTER VIEW ledger.merchant_payable_movements_view OWNER TO ledgerline_owner;

--
-- Name: VIEW merchant_payable_movements_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.merchant_payable_movements_view IS 'Published by the payments module: each posted card capture, wallet capture, wallet fee and refund with the signed amount it moved on the merchant payable (credit positive).';


--
-- Name: merchant_payout_settings; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.merchant_payout_settings (
    merchant_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    currency character(3) NOT NULL,
    schedule text NOT NULL,
    weekly_day smallint,
    calendar_code text NOT NULL,
    payout_lag_business_days integer DEFAULT 0 NOT NULL,
    minimum_payout_minor bigint NOT NULL,
    destination_token text NOT NULL,
    destination_last4 text NOT NULL,
    payouts_enabled boolean NOT NULL,
    wallet_hold_business_days integer DEFAULT 2 NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    updated_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT merchant_payout_settings_hold_range CHECK (((wallet_hold_business_days >= 0) AND (wallet_hold_business_days <= 30))),
    CONSTRAINT merchant_payout_settings_lag_range CHECK (((payout_lag_business_days >= 0) AND (payout_lag_business_days <= 10))),
    CONSTRAINT merchant_payout_settings_last4_format CHECK ((destination_last4 ~ '^[0-9]{4}$'::text)),
    CONSTRAINT merchant_payout_settings_minimum_positive CHECK ((minimum_payout_minor > 0)),
    CONSTRAINT merchant_payout_settings_schedule_valid CHECK ((((schedule = 'DAILY'::text) AND (weekly_day IS NULL)) OR ((schedule = 'WEEKLY'::text) AND ((weekly_day >= 1) AND (weekly_day <= 7))))),
    CONSTRAINT merchant_payout_settings_token_format CHECK ((destination_token ~ '^dtok_[a-z0-9]{24}$'::text))
);


ALTER TABLE ledger.merchant_payout_settings OWNER TO ledgerline_owner;

--
-- Name: TABLE merchant_payout_settings; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.merchant_payout_settings IS 'Payout schedule, calendar and destination of a merchant. The destination is a synthetic token and the last four digits; bank account and routing numbers are never stored.';


--
-- Name: COLUMN merchant_payout_settings.weekly_day; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.merchant_payout_settings.weekly_day IS 'ISO day of week (1 = Monday) of a WEEKLY schedule; a holiday moves the payout to the next business day.';


--
-- Name: COLUMN merchant_payout_settings.payout_lag_business_days; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.merchant_payout_settings.payout_lag_business_days IS 'Business days from the payout date to the expected arrival at the destination.';


--
-- Name: merchants_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.merchants_view AS
 SELECT id AS merchant_id,
    ledger_id,
    code,
    name,
    currency,
    payable_account_id
   FROM ledger.merchants m;


ALTER VIEW ledger.merchants_view OWNER TO ledgerline_owner;

--
-- Name: VIEW merchants_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.merchants_view IS 'Published by the payments module: merchant identity and payable account.';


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
    CONSTRAINT outbox_events_kind CHECK (((((((((((((aggregate_type = 'LEDGER_TRANSACTION'::text) AND (source_table = 'ledger_transactions'::text) AND (topic = 'ledgerline.ledger.transactions'::text) AND (event_type = 'LedgerTransactionPosted'::text)) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'PaymentStatusChanged'::text))) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'RefundStatusChanged'::text))) OR ((aggregate_type = 'FX_CONVERSION'::text) AND (source_table = 'fx_conversions'::text) AND (topic = 'ledgerline.fx'::text) AND (event_type = 'FxConversionExecuted'::text))) OR ((aggregate_type = 'ACCOUNTING_PERIOD'::text) AND (source_table = 'accounting_periods'::text) AND (topic = 'ledgerline.periods'::text) AND (event_type = 'AccountingPeriodClosed'::text))) OR ((aggregate_type = 'SETTLEMENT_BATCH'::text) AND (source_table = 'settlement_batches'::text) AND (topic = 'ledgerline.settlement'::text) AND (event_type = 'SettlementBatchClosed'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutCreated'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutSubmitted'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutPaid'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutReturned'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutCanceled'::text)))),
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
-- Name: payout_events; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payout_events (
    id uuid NOT NULL,
    payout_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    merchant_id uuid NOT NULL,
    status text NOT NULL,
    occurred_at timestamp with time zone NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT payout_events_status_valid CHECK ((status = ANY (ARRAY['CREATED'::text, 'SUBMITTED'::text, 'PAID'::text, 'RETURNED'::text, 'CANCELED'::text])))
);


ALTER TABLE ledger.payout_events OWNER TO ledgerline_owner;

--
-- Name: TABLE payout_events; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.payout_events IS 'One row per payout state reached, each published through the outbox in the same transaction.';


--
-- Name: payout_files; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payout_files (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    currency character(3) NOT NULL,
    payout_date date NOT NULL,
    file_sequence integer NOT NULL,
    format_version text NOT NULL,
    payout_count integer NOT NULL,
    total_minor bigint NOT NULL,
    sha256 text NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT payout_files_counts_positive CHECK (((payout_count > 0) AND (total_minor > 0))),
    CONSTRAINT payout_files_format_valid CHECK ((format_version = 'LLPAYOUT-1'::text)),
    CONSTRAINT payout_files_sequence_positive CHECK ((file_sequence > 0)),
    CONSTRAINT payout_files_sha256_format CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text))
);


ALTER TABLE ledger.payout_files OWNER TO ledgerline_owner;

--
-- Name: TABLE payout_files; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.payout_files IS 'Payout instruction files. A file''s content is regenerated from its payouts byte for byte; sha256 is the digest of the whole file.';


--
-- Name: payout_items; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payout_items (
    id uuid NOT NULL,
    payout_id uuid NOT NULL,
    source_transaction_id uuid NOT NULL,
    movement text NOT NULL,
    merchant_amount_minor bigint NOT NULL,
    active boolean NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    deactivated_at timestamp with time zone,
    CONSTRAINT payout_items_amount_nonzero CHECK ((merchant_amount_minor <> 0)),
    CONSTRAINT payout_items_deactivated CHECK (((deactivated_at IS NULL) = active)),
    CONSTRAINT payout_items_movement_valid CHECK ((movement = ANY (ARRAY['CAPTURE'::text, 'FEE'::text, 'REFUND'::text])))
);


ALTER TABLE ledger.payout_items OWNER TO ledgerline_owner;

--
-- Name: payouts; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payouts (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    merchant_id uuid NOT NULL,
    currency character(3) NOT NULL,
    payout_date date NOT NULL,
    expected_arrival_date date NOT NULL,
    status text NOT NULL,
    amount_minor bigint NOT NULL,
    item_count integer NOT NULL,
    destination_token text NOT NULL,
    destination_last4 text NOT NULL,
    payout_transaction_id uuid NOT NULL,
    reversal_transaction_id uuid,
    payout_file_id uuid,
    return_reason text,
    created_by_api_key_id uuid NOT NULL,
    outcome_by_api_key_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    submitted_at timestamp with time zone,
    paid_at timestamp with time zone,
    returned_at timestamp with time zone,
    canceled_at timestamp with time zone,
    CONSTRAINT payouts_amount_positive CHECK (((amount_minor > 0) AND (item_count > 0))),
    CONSTRAINT payouts_arrival_not_before CHECK ((expected_arrival_date >= payout_date)),
    CONSTRAINT payouts_file_when_submitted CHECK (((payout_file_id IS NULL) = (status = ANY (ARRAY['CREATED'::text, 'CANCELED'::text])))),
    CONSTRAINT payouts_last4_format CHECK ((destination_last4 ~ '^[0-9]{4}$'::text)),
    CONSTRAINT payouts_return_reason_valid CHECK (((return_reason IS NULL) OR (return_reason = ANY (ARRAY['ACCOUNT_CLOSED'::text, 'INVALID_DESTINATION'::text, 'DESTINATION_FROZEN'::text, 'OTHER'::text])))),
    CONSTRAINT payouts_reversal_when_undone CHECK (((reversal_transaction_id IS NULL) = (status <> ALL (ARRAY['CANCELED'::text, 'RETURNED'::text])))),
    CONSTRAINT payouts_status_valid CHECK ((status = ANY (ARRAY['CREATED'::text, 'SUBMITTED'::text, 'PAID'::text, 'RETURNED'::text, 'CANCELED'::text]))),
    CONSTRAINT payouts_timestamps CHECK ((((submitted_at IS NULL) = (status = ANY (ARRAY['CREATED'::text, 'CANCELED'::text]))) AND ((paid_at IS NULL) = (status <> 'PAID'::text)) AND ((returned_at IS NULL) = (status <> 'RETURNED'::text)) AND ((canceled_at IS NULL) = (status <> 'CANCELED'::text)) AND ((return_reason IS NULL) = (status <> 'RETURNED'::text)) AND ((outcome_by_api_key_id IS NULL) = (status = ANY (ARRAY['CREATED'::text, 'SUBMITTED'::text]))))),
    CONSTRAINT payouts_token_format CHECK ((destination_token ~ '^dtok_[a-z0-9]{24}$'::text))
);


ALTER TABLE ledger.payouts OWNER TO ledgerline_owner;

--
-- Name: TABLE payouts; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.payouts IS 'One payout of a merchant for a payout date. CREATED posts the PAYOUT transaction; CANCELED (before submission) and RETURNED post its PAYOUT_REVERSAL and release the items; PAID posts nothing until bank reconciliation confirms the cash.';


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
-- Name: settled_items_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.settled_items_view AS
 SELECT i.source_transaction_id,
    i.batch_id,
    b.ledger_id,
    b.currency,
    b.settlement_date,
    b.closed_at
   FROM (ledger.settlement_items i
     JOIN ledger.settlement_batches b ON ((b.id = i.batch_id)))
  WHERE (b.status = 'CLOSED'::text);


ALTER VIEW ledger.settled_items_view OWNER TO ledgerline_owner;

--
-- Name: VIEW settled_items_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.settled_items_view IS 'Published by the settlement module: source transactions settled in a CLOSED batch.';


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
-- Name: transaction_entries_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.transaction_entries_view AS
 SELECT t.id AS transaction_id,
    t.ledger_id,
    t.kind,
    t.status AS transaction_status,
    t.effective_at,
    e.account_id,
    e.currency,
    e.direction,
    e.amount_minor,
    e.status AS entry_status
   FROM (ledger.ledger_transactions t
     JOIN ledger.entries e ON ((e.transaction_id = t.id)));


ALTER VIEW ledger.transaction_entries_view OWNER TO ledgerline_owner;

--
-- Name: VIEW transaction_entries_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.transaction_entries_view IS 'Published by the ledger module: every entry with its transaction''s kind and status.';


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
1	3	1	2026-12-26 13:02:12.430236	2026-12-26 13:02:12.457698	2026-12-26 13:02:12.77355	COMPLETED	COMPLETED		2026-12-26 13:02:12.780127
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
1	ledger	java.lang.String	71d6d694-7a4a-445b-8ab9-41339539613c	Y
1	principal	java.lang.String	00000000-0000-0000-0000-000000000000	N
1	integration	java.lang.String	SIM-A	Y
1	currency	java.lang.String	USD	Y
1	settlementDate	java.time.LocalDate	2026-12-28	Y
\.


--
-- Data for Name: batch_job_instance; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_instance (job_instance_id, version, job_name, job_key) FROM stdin;
1	0	settlementAssignmentJob	aa940879d037769f60825ea3399f9ee9
\.


--
-- Data for Name: batch_step_execution; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution (step_execution_id, version, step_name, job_execution_id, create_time, start_time, end_time, status, commit_count, read_count, filter_count, write_count, read_skip_count, write_skip_count, process_skip_count, rollback_count, exit_code, exit_message, last_updated) FROM stdin;
1	4	assignItemsStep	1	2026-12-26 13:02:12.477135	2026-12-26 13:02:12.485385	2026-12-26 13:02:12.595747	COMPLETED	1	5	0	5	0	0	0	0	COMPLETED		2026-12-26 13:02:12.619591
2	4	closeBatchStep	1	2026-12-26 13:02:12.645416	2026-12-26 13:02:12.652371	2026-12-26 13:02:12.754313	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 13:02:12.763218
\.


--
-- Data for Name: batch_step_execution_context; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution_context (step_execution_id, short_context, serialized_context) FROM stdin;
1	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAAEdAAcc2V0dGxlYWJsZS5sYXN0VHJhbnNhY3Rpb25JZHQAJDgwMjg5MmE3LWI2ODEtNDFjYy1hMDM4LWFmZWI4YjY2ODliOXQAGXNldHRsZWFibGUubGFzdFJlY29yZGVkQXR0ABsyMDI2LTEyLTI2VDE4OjAyOjA5LjQ5MTkxNVp0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAOm9yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLml0ZW0uQ2h1bmtPcmllbnRlZFN0ZXB4	\N
2	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGdjb20ubGVkZ2VybGluZS5zZXR0bGVtZW50LmFwcGxpY2F0aW9uLlNldHRsZW1lbnRKb2JDb25maWd1cmF0aW9uJFNldHRsZW1lbnRDbG9zZVRhc2tsZXQkJFNwcmluZ0NHTElCJCQwdAANYmF0Y2gudmVyc2lvbnQABTYuMC43dAAOYmF0Y2guc3RlcFR5cGV0ADdvcmcuc3ByaW5nZnJhbWV3b3JrLmJhdGNoLmNvcmUuc3RlcC50YXNrbGV0LlRhc2tsZXRTdGVweA==	\N
\.


--
-- Data for Name: account_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.account_balances (account_id, normal_balance, allow_negative, posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at) FROM stdin;
1ace0649-f21a-4ee2-9936-555511e88433	DEBIT	t	0	0	0	0	0	2026-12-26 18:02:06.613734+00
21fc95c3-d85c-40d6-8f7a-fe5bcb35cf6a	DEBIT	t	0	0	0	0	0	2026-12-26 18:02:07.084986+00
aa5b2823-8e76-4d85-a459-01498a703e3e	CREDIT	f	12814	25628	0	0	3	2026-12-26 18:02:13.134249+00
c8f73f24-9120-4d6e-984a-e21511920535	CREDIT	t	31774	31774	0	800	16	2026-12-26 18:02:13.134249+00
51f9b6da-c2d3-488d-9038-4e9fefa1b29b	CREDIT	t	0	10	0	0	1	2026-12-26 18:02:07.644871+00
94fd8b85-8776-4efe-9a0b-76c72e963e8a	DEBIT	t	10	0	0	0	1	2026-12-26 18:02:07.644871+00
07b568ed-56ec-480e-827a-c1e22ca770b7	CREDIT	t	0	900	0	300	6	2026-12-26 18:02:07.999133+00
33e2463e-e6cb-4f8a-aef2-dba35edce395	DEBIT	t	56500	4000	0	0	4	2026-12-26 18:02:08.092372+00
33c2e239-96a4-4024-a68d-7288716deab0	CREDIT	f	0	1084	0	0	1	2026-12-26 18:02:08.326588+00
52ea6852-6e14-4cdc-b6bd-b0f345e5276d	DEBIT	t	1084	0	0	0	1	2026-12-26 18:02:08.326588+00
62a78792-2294-4e8d-aa7f-a0e9d803239c	DEBIT	t	0	1000	0	0	1	2026-12-26 18:02:08.326588+00
f80e604b-25d1-4c64-9e30-7820fb794874	CREDIT	t	0	686	0	0	4	2026-12-26 18:02:10.007321+00
487320bb-f919-4dd2-84f8-cd170ce2de37	CREDIT	f	9900	57500	1100	0	18	2026-12-26 18:02:10.355555+00
44005a59-49ff-485d-aa11-b830fd5e4298	DEBIT	t	15500	15500	0	0	6	2026-12-26 18:02:12.672083+00
dcf9a247-8e9b-4237-afeb-e4ec6d4ae37a	DEBIT	t	10238	0	0	0	1	2026-12-26 18:02:12.672083+00
b7b7e448-aca6-4854-b0d4-720f73537627	DEBIT	t	262	0	0	0	1	2026-12-26 18:02:12.672083+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
8cd1fccf-6e06-4e22-8fd1-85847b90f084	71d6d694-7a4a-445b-8ab9-41339539613c	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-26 18:02:06.613734+00	\N	\N
8ac9a409-df66-48b2-a491-171454e69d21	71d6d694-7a4a-445b-8ab9-41339539613c	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-26 18:02:06.613734+00	\N	\N
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	71d6d694-7a4a-445b-8ab9-41339539613c	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-26 18:02:08.057841+00	2026-12-26 18:02:08.151082+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
33e2463e-e6cb-4f8a-aef2-dba35edce395	71d6d694-7a4a-445b-8ab9-41339539613c	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-26 18:02:06.613734+00	\N
1ace0649-f21a-4ee2-9936-555511e88433	71d6d694-7a4a-445b-8ab9-41339539613c	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-26 18:02:06.613734+00	\N
dcf9a247-8e9b-4237-afeb-e4ec6d4ae37a	71d6d694-7a4a-445b-8ab9-41339539613c	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-26 18:02:06.613734+00	SETTLEMENT_CLEARING
07b568ed-56ec-480e-827a-c1e22ca770b7	71d6d694-7a4a-445b-8ab9-41339539613c	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-26 18:02:06.613734+00	\N
487320bb-f919-4dd2-84f8-cd170ce2de37	71d6d694-7a4a-445b-8ab9-41339539613c	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-26 18:02:06.613734+00	\N
f80e604b-25d1-4c64-9e30-7820fb794874	71d6d694-7a4a-445b-8ab9-41339539613c	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-26 18:02:06.613734+00	FEE_REVENUE
62a78792-2294-4e8d-aa7f-a0e9d803239c	71d6d694-7a4a-445b-8ab9-41339539613c	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-26 18:02:06.613734+00	FX_POSITION
51f9b6da-c2d3-488d-9038-4e9fefa1b29b	71d6d694-7a4a-445b-8ab9-41339539613c	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-26 18:02:06.613734+00	\N
94fd8b85-8776-4efe-9a0b-76c72e963e8a	71d6d694-7a4a-445b-8ab9-41339539613c	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-26 18:02:06.613734+00	\N
b7b7e448-aca6-4854-b0d4-720f73537627	71d6d694-7a4a-445b-8ab9-41339539613c	PROCESSOR_FEE_EXPENSE	Processor fee expense	EXPENSE	DEBIT	USD	t	2026-12-26 18:02:06.613734+00	PROCESSOR_FEE_EXPENSE
aa5b2823-8e76-4d85-a459-01498a703e3e	71d6d694-7a4a-445b-8ab9-41339539613c	PAYOUTS_IN_TRANSIT	Merchant payouts in transit	LIABILITY	CREDIT	USD	f	2026-12-26 18:02:06.613734+00	PAYOUTS_IN_TRANSIT
c8f73f24-9120-4d6e-984a-e21511920535	71d6d694-7a4a-445b-8ab9-41339539613c	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-26 18:02:06.854728+00	\N
44005a59-49ff-485d-aa11-b830fd5e4298	71d6d694-7a4a-445b-8ab9-41339539613c	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-26 18:02:07.032605+00	\N
21fc95c3-d85c-40d6-8f7a-fe5bcb35cf6a	71d6d694-7a4a-445b-8ab9-41339539613c	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-26 18:02:07.084986+00	\N
33c2e239-96a4-4024-a68d-7288716deab0	71d6d694-7a4a-445b-8ab9-41339539613c	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-26 18:02:08.256091+00	\N
52ea6852-6e14-4cdc-b6bd-b0f345e5276d	71d6d694-7a4a-445b-8ab9-41339539613c	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-26 18:02:08.285767+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-26 18:01:55.261595+00	2026-12-26 18:01:55.261595+00
2fc5a1bf-b4a6-4c78-9534-0718639fca10	test-31c19069-48c3-462d-92df-6d2a99064f3e	\\x2779f32471e3bda472d19044d9c2e01920730397fb6bfd0b4ebb19e69b5d9593	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-26 18:02:06.2105+00	\N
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
FIX-UTC	UTC	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:12.174915+00
\.


--
-- Data for Name: calendar_holidays; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.calendar_holidays (calendar_code, holiday_date, name, created_by_api_key_id, created_at) FROM stdin;
FIX-UTC	2027-12-26	Fixture holiday	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:12.299223+00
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
1c677d2a-b042-495b-9154-c54af86912df	f16a17f7-07f6-45be-90e6-72f886bc0a35	71d6d694-7a4a-445b-8ab9-41339539613c	33e2463e-e6cb-4f8a-aef2-dba35edce395	USD	DEBIT	50000	POSTED	2026-12-26 18:02:07.241619+00	1	2026-12-26 18:02:07.224247+00
caf93690-455e-43fc-89f7-6631d5e877c1	f16a17f7-07f6-45be-90e6-72f886bc0a35	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	CREDIT	50000	POSTED	2026-12-26 18:02:07.241619+00	1	2026-12-26 18:02:07.224247+00
a2a5f27e-47c4-4aa2-8edd-2dff2020cd06	ec7964b8-8c09-45e8-bc4c-f35b70958e64	71d6d694-7a4a-445b-8ab9-41339539613c	33e2463e-e6cb-4f8a-aef2-dba35edce395	USD	DEBIT	4000	POSTED	2026-12-26 18:02:07.499074+00	2	2026-12-26 18:02:07.490989+00
24e68efe-577e-4adb-ac6e-ce72c44a8b50	ec7964b8-8c09-45e8-bc4c-f35b70958e64	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	CREDIT	4000	POSTED	2026-12-26 18:02:07.499074+00	2	2026-12-26 18:02:07.490989+00
141c7667-353d-484d-b846-3f2c86bb8ec0	98ff0bef-8cdf-45a7-8ff6-20ade909ce54	71d6d694-7a4a-445b-8ab9-41339539613c	33e2463e-e6cb-4f8a-aef2-dba35edce395	USD	CREDIT	4000	POSTED	2026-12-26 18:02:07.577063+00	3	2026-12-26 18:02:07.563371+00
bfbb2367-4a3a-4968-95a0-da762e21b2ce	98ff0bef-8cdf-45a7-8ff6-20ade909ce54	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	4000	POSTED	2026-12-26 18:02:07.577063+00	3	2026-12-26 18:02:07.563371+00
b0225618-1211-4967-bcc7-9a1d095a1791	e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	71d6d694-7a4a-445b-8ab9-41339539613c	94fd8b85-8776-4efe-9a0b-76c72e963e8a	USD	DEBIT	10	POSTED	2026-12-26 18:02:07.656353+00	1	2026-12-26 18:02:07.644871+00
76e67ce6-72b0-42fb-8e0e-8debd4b29864	e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	71d6d694-7a4a-445b-8ab9-41339539613c	51f9b6da-c2d3-488d-9038-4e9fefa1b29b	USD	CREDIT	10	POSTED	2026-12-26 18:02:07.656353+00	1	2026-12-26 18:02:07.644871+00
24875b50-a1db-46cd-bbd0-ed8608758d11	9900220c-9222-472d-a1b8-90c8c63ad103	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	1200	DISCARDED	2026-12-26 18:02:07.726584+00	4	2026-12-26 18:02:07.717988+00
04688515-e56a-4065-a7b6-88ffa5f66f02	9900220c-9222-472d-a1b8-90c8c63ad103	71d6d694-7a4a-445b-8ab9-41339539613c	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	CREDIT	1200	DISCARDED	2026-12-26 18:02:07.726584+00	1	2026-12-26 18:02:07.717988+00
b812f455-6471-4316-9d90-b0ca4be62e35	30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	900	POSTED	2026-12-26 18:02:07.824969+00	6	2026-12-26 18:02:07.817871+00
279ccd30-826c-4c01-a35c-14a0fff9bcdd	30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	71d6d694-7a4a-445b-8ab9-41339539613c	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	CREDIT	900	POSTED	2026-12-26 18:02:07.824969+00	3	2026-12-26 18:02:07.817871+00
acbd666b-54f7-4037-b7fd-878476cf2724	06b5fc7a-36cb-404c-95f5-b300c0b91779	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	700	DISCARDED	2026-12-26 18:02:07.916658+00	7	2026-12-26 18:02:07.909261+00
43d77e47-24a8-423f-aa34-3bb68e6d987c	06b5fc7a-36cb-404c-95f5-b300c0b91779	71d6d694-7a4a-445b-8ab9-41339539613c	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	CREDIT	700	DISCARDED	2026-12-26 18:02:07.916658+00	4	2026-12-26 18:02:07.909261+00
ddfbb5b1-4d5b-4fff-b790-a5a98529818a	824d9f46-ad90-4e4a-9b7b-0d79adffb045	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	300	PENDING	2026-12-26 18:02:08.004686+00	9	2026-12-26 18:02:07.999133+00
6de32c03-4c47-4e82-871e-8cca950b0489	824d9f46-ad90-4e4a-9b7b-0d79adffb045	71d6d694-7a4a-445b-8ab9-41339539613c	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	CREDIT	300	PENDING	2026-12-26 18:02:08.004686+00	6	2026-12-26 18:02:07.999133+00
a3167b93-48ee-4b83-a483-e2d05a5cbba8	8ce67593-6d47-41df-b552-c606588dfd97	71d6d694-7a4a-445b-8ab9-41339539613c	33e2463e-e6cb-4f8a-aef2-dba35edce395	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-26 18:02:08.092372+00
d71d1dc6-ee36-4949-890b-4affd827d707	8ce67593-6d47-41df-b552-c606588dfd97	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-26 18:02:08.092372+00
4f307965-7311-48e7-b31f-d39182c33eda	eb503020-7789-4e66-8ae9-2233dbe9d3af	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	1000	POSTED	2026-12-26 18:02:08.345619+00	11	2026-12-26 18:02:08.326588+00
20dce6fe-3bc9-43ad-a71a-922ea6ebadba	eb503020-7789-4e66-8ae9-2233dbe9d3af	71d6d694-7a4a-445b-8ab9-41339539613c	62a78792-2294-4e8d-aa7f-a0e9d803239c	USD	CREDIT	1000	POSTED	2026-12-26 18:02:08.345619+00	1	2026-12-26 18:02:08.326588+00
ccdbe81a-29d7-4859-9268-a710794bfefa	eb503020-7789-4e66-8ae9-2233dbe9d3af	71d6d694-7a4a-445b-8ab9-41339539613c	52ea6852-6e14-4cdc-b6bd-b0f345e5276d	EUR	DEBIT	1084	POSTED	2026-12-26 18:02:08.345619+00	1	2026-12-26 18:02:08.326588+00
d6353746-00c0-4f39-829d-7d8a312d22bd	eb503020-7789-4e66-8ae9-2233dbe9d3af	71d6d694-7a4a-445b-8ab9-41339539613c	33c2e239-96a4-4024-a68d-7288716deab0	EUR	CREDIT	1084	POSTED	2026-12-26 18:02:08.345619+00	1	2026-12-26 18:02:08.326588+00
ffdb2edf-b9fa-4cdb-afe9-15f34c87e2fa	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	71d6d694-7a4a-445b-8ab9-41339539613c	44005a59-49ff-485d-aa11-b830fd5e4298	USD	DEBIT	10000	POSTED	2026-12-26 18:02:08.73998+00	1	2026-12-26 18:02:08.724529+00
f93477e7-7b93-4c5e-8e76-1b05c657505c	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	9680	POSTED	2026-12-26 18:02:08.73998+00	1	2026-12-26 18:02:08.724529+00
6374955b-1dde-4b69-be19-b8bf8e2d989d	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	71d6d694-7a4a-445b-8ab9-41339539613c	f80e604b-25d1-4c64-9e30-7820fb794874	USD	CREDIT	320	POSTED	2026-12-26 18:02:08.73998+00	1	2026-12-26 18:02:08.724529+00
3f23c000-62e2-4d51-84cb-f6fee544fa66	524a76da-dfe2-4320-99ff-97dc4abe6b99	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	DEBIT	3000	POSTED	2026-12-26 18:02:08.932528+00	2	2026-12-26 18:02:08.919155+00
54adb7b5-59ec-4c2a-a4e3-6a57ea8bb11f	524a76da-dfe2-4320-99ff-97dc4abe6b99	71d6d694-7a4a-445b-8ab9-41339539613c	44005a59-49ff-485d-aa11-b830fd5e4298	USD	CREDIT	3000	POSTED	2026-12-26 18:02:08.932528+00	2	2026-12-26 18:02:08.919155+00
374dd70a-8395-4a47-a469-6d8753b55aac	b3a56c13-adc3-4530-895d-026336048f22	71d6d694-7a4a-445b-8ab9-41339539613c	44005a59-49ff-485d-aa11-b830fd5e4298	USD	DEBIT	2000	POSTED	2026-12-26 18:02:09.135978+00	3	2026-12-26 18:02:09.127284+00
d52e763d-8885-4f43-86df-bd167efed996	b3a56c13-adc3-4530-895d-026336048f22	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	1912	POSTED	2026-12-26 18:02:09.135978+00	3	2026-12-26 18:02:09.127284+00
f1d582c9-8784-4e87-b61d-b9f09f5ee9af	b3a56c13-adc3-4530-895d-026336048f22	71d6d694-7a4a-445b-8ab9-41339539613c	f80e604b-25d1-4c64-9e30-7820fb794874	USD	CREDIT	88	POSTED	2026-12-26 18:02:09.135978+00	2	2026-12-26 18:02:09.127284+00
91425ac8-5b15-4dde-99cc-f390216300c0	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	DEBIT	2000	POSTED	2026-12-26 18:02:09.268194+00	4	2026-12-26 18:02:09.259564+00
9e87f7e6-7def-4a73-95fb-9d610a839690	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	71d6d694-7a4a-445b-8ab9-41339539613c	44005a59-49ff-485d-aa11-b830fd5e4298	USD	CREDIT	2000	POSTED	2026-12-26 18:02:09.268194+00	4	2026-12-26 18:02:09.259564+00
aeb3073c-3347-4193-be11-72ecacbc4045	802892a7-b681-41cc-a038-afeb8b6689b9	71d6d694-7a4a-445b-8ab9-41339539613c	44005a59-49ff-485d-aa11-b830fd5e4298	USD	DEBIT	3500	POSTED	2026-12-26 18:02:09.491915+00	5	2026-12-26 18:02:09.481992+00
d180d983-8622-4326-accc-99cb0c682e4a	802892a7-b681-41cc-a038-afeb8b6689b9	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	3368	POSTED	2026-12-26 18:02:09.491915+00	5	2026-12-26 18:02:09.481992+00
3ffa82e1-f0d1-4e26-8df3-5d96c9c7b0fe	802892a7-b681-41cc-a038-afeb8b6689b9	71d6d694-7a4a-445b-8ab9-41339539613c	f80e604b-25d1-4c64-9e30-7820fb794874	USD	CREDIT	132	POSTED	2026-12-26 18:02:09.491915+00	3	2026-12-26 18:02:09.481992+00
f1636145-58ab-451b-a4a7-1696f6698ef2	febd06ce-de58-4517-8a33-fd50563736fb	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	4000	DISCARDED	2026-12-26 18:02:09.976574+00	12	2026-12-26 18:02:09.959533+00
bb2b463d-8cea-4e91-a22b-0a831f803991	febd06ce-de58-4517-8a33-fd50563736fb	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	4000	DISCARDED	2026-12-26 18:02:09.976574+00	6	2026-12-26 18:02:09.959533+00
b9fc6208-dfe8-477e-95f2-d3725dcdd751	58a703c0-16b6-48c8-94a4-589409da4de1	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	4000	POSTED	2026-12-26 18:02:10.017962+00	14	2026-12-26 18:02:10.007321+00
7ce1c3a6-a1e4-47e6-8ccf-9d2f88813bee	58a703c0-16b6-48c8-94a4-589409da4de1	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	4000	POSTED	2026-12-26 18:02:10.017962+00	8	2026-12-26 18:02:10.007321+00
56d2cc78-2f33-4635-b758-d22069040665	14c62353-7da5-4c76-b5cf-2c4cbea060aa	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	DEBIT	146	POSTED	2026-12-26 18:02:10.010945+00	9	2026-12-26 18:02:10.007321+00
17b5e721-f320-4593-bf00-4d2370964bcb	14c62353-7da5-4c76-b5cf-2c4cbea060aa	71d6d694-7a4a-445b-8ab9-41339539613c	f80e604b-25d1-4c64-9e30-7820fb794874	USD	CREDIT	146	POSTED	2026-12-26 18:02:10.010945+00	4	2026-12-26 18:02:10.007321+00
d78ef250-a1d8-4072-a33c-bfa9cacdd809	1ce02cef-a678-456b-8f56-2766abb4638d	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	DEBIT	1000	POSTED	2026-12-26 18:02:10.136504+00	10	2026-12-26 18:02:10.128499+00
83db324a-bc3c-4d49-8de1-65441ab1bae5	1ce02cef-a678-456b-8f56-2766abb4638d	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	CREDIT	1000	POSTED	2026-12-26 18:02:10.136504+00	15	2026-12-26 18:02:10.128499+00
795664dd-68f8-49de-8662-49fca7da5baa	275d4808-528d-4871-adb2-69422ed4b4ba	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	800	PENDING	2026-12-26 18:02:10.218771+00	16	2026-12-26 18:02:10.202296+00
d76ea49a-747b-4cd1-8768-387ebc43b822	275d4808-528d-4871-adb2-69422ed4b4ba	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	800	PENDING	2026-12-26 18:02:10.218771+00	11	2026-12-26 18:02:10.202296+00
0d0dc4d7-2724-4451-b13e-3c3021aa631b	3002861f-355d-4191-9684-a7be3e2bea7b	71d6d694-7a4a-445b-8ab9-41339539613c	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	DEBIT	600	DISCARDED	2026-12-26 18:02:10.294249+00	17	2026-12-26 18:02:10.280692+00
bf15754f-7bfc-4490-b5c5-466ede4fdec2	3002861f-355d-4191-9684-a7be3e2bea7b	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	600	DISCARDED	2026-12-26 18:02:10.294249+00	12	2026-12-26 18:02:10.280692+00
49282b9f-cee5-4270-9a23-9f6de1b76b11	81a59666-2d29-4d91-aa78-ea6105c5a04e	71d6d694-7a4a-445b-8ab9-41339539613c	44005a59-49ff-485d-aa11-b830fd5e4298	USD	CREDIT	10500	POSTED	2026-12-26 18:02:12.698396+00	6	2026-12-26 18:02:12.672083+00
8001c27c-1d87-48dd-bff0-b23fd69bc8be	81a59666-2d29-4d91-aa78-ea6105c5a04e	71d6d694-7a4a-445b-8ab9-41339539613c	dcf9a247-8e9b-4237-afeb-e4ec6d4ae37a	USD	DEBIT	10238	POSTED	2026-12-26 18:02:12.698396+00	1	2026-12-26 18:02:12.672083+00
3f84255e-da60-4d85-8613-ea78125a7385	81a59666-2d29-4d91-aa78-ea6105c5a04e	71d6d694-7a4a-445b-8ab9-41339539613c	b7b7e448-aca6-4854-b0d4-720f73537627	USD	DEBIT	262	POSTED	2026-12-26 18:02:12.698396+00	1	2026-12-26 18:02:12.672083+00
c9e5cc71-8d14-4c31-bc8f-3f7d9cb7c069	1a88ad96-7c2f-403c-9f16-e43244022eb9	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	DEBIT	12814	POSTED	2026-12-26 18:02:12.887716+00	14	2026-12-26 18:02:12.844571+00
9326810d-4840-43b9-8b8c-66739523a7a9	1a88ad96-7c2f-403c-9f16-e43244022eb9	71d6d694-7a4a-445b-8ab9-41339539613c	aa5b2823-8e76-4d85-a459-01498a703e3e	USD	CREDIT	12814	POSTED	2026-12-26 18:02:12.887716+00	1	2026-12-26 18:02:12.844571+00
3a0e5de6-c55b-4ddc-8872-2138aedafb73	f85c03e9-c032-4255-a369-4189ff951c2c	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	CREDIT	12814	POSTED	2026-12-26 18:02:13.081129+00	15	2026-12-26 18:02:13.075379+00
60900fef-cc96-4205-980e-9b36e2bbf585	f85c03e9-c032-4255-a369-4189ff951c2c	71d6d694-7a4a-445b-8ab9-41339539613c	aa5b2823-8e76-4d85-a459-01498a703e3e	USD	DEBIT	12814	POSTED	2026-12-26 18:02:13.081129+00	2	2026-12-26 18:02:13.075379+00
ced6b24e-a094-40b4-aab4-f3ba57bf908c	162ede20-6651-46d4-a3cb-235f91e5ebcf	71d6d694-7a4a-445b-8ab9-41339539613c	c8f73f24-9120-4d6e-984a-e21511920535	USD	DEBIT	12814	POSTED	2026-12-26 18:02:13.149384+00	16	2026-12-26 18:02:13.134249+00
0d375de6-49e9-4e79-8a4b-9a48b3b5f6d2	162ede20-6651-46d4-a3cb-235f91e5ebcf	71d6d694-7a4a-445b-8ab9-41339539613c	aa5b2823-8e76-4d85-a459-01498a703e3e	USD	CREDIT	12814	POSTED	2026-12-26 18:02:13.149384+00	3	2026-12-26 18:02:13.134249+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-26 13:01:54.781529	22	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-26 13:01:54.912894	21	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-26 13:01:54.997237	104	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-26 13:01:55.151812	33	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-26 13:01:55.218181	8	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-26 13:01:55.248294	34	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-26 13:01:55.310559	40	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-26 13:01:55.380318	22	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-26 13:01:55.426275	33	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-26 13:01:55.485034	97	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-26 13:01:55.608186	50	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-26 13:01:55.686932	16	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-26 13:01:55.725053	5	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-26 13:01:55.746021	42	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-26 13:01:55.810774	121	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-26 13:01:55.96058	16	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-26 13:01:55.991313	17	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-26 13:01:56.024775	58	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-26 13:01:56.109171	33	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-26 13:01:56.164012	57	t
21	21	processor integrations	SQL	V21__processor_integrations.sql	1628882992	ledgerline_owner	2026-12-26 13:01:56.250028	41	t
22	22	transactional outbox	SQL	V22__transactional_outbox.sql	1325958976	ledgerline_owner	2026-12-26 13:01:56.311313	40	t
23	23	event consumers	SQL	V23__event_consumers.sql	-848130060	ledgerline_owner	2026-12-26 13:01:56.368203	62	t
24	24	merchant webhooks	SQL	V24__merchant_webhooks.sql	-1999924359	ledgerline_owner	2026-12-26 13:01:56.448897	76	t
25	25	webhook attempt cap	SQL	V25__webhook_attempt_cap.sql	-140314948	ledgerline_owner	2026-12-26 13:01:56.635735	17	t
26	26	settlement	SQL	V26__settlement.sql	383661700	ledgerline_owner	2026-12-26 13:01:56.666964	116	t
27	27	merchant payouts	SQL	V27__merchant_payouts.sql	-293533510	ledgerline_owner	2026-12-26 13:01:56.809736	170	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
178b14b4-aeaf-497e-ad3d-1f0c058c04be	71d6d694-7a4a-445b-8ab9-41339539613c	eb503020-7789-4e66-8ae9-2233dbe9d3af	487320bb-f919-4dd2-84f8-cd170ce2de37	33c2e239-96a4-4024-a68d-7288716deab0	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:08.326588+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
61ca9d1d-be98-40dc-9db2-48c8e54e0018	71d6d694-7a4a-445b-8ab9-41339539613c	9900220c-9222-472d-a1b8-90c8c63ad103	487320bb-f919-4dd2-84f8-cd170ce2de37	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	1200	CAPTURED	900	30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	2026-12-27 18:02:07.68866+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:07.717988+00	2026-12-26 18:02:07.817871+00	\N
f165a8e4-ccc6-4bc8-946f-406b741999bf	71d6d694-7a4a-445b-8ab9-41339539613c	06b5fc7a-36cb-404c-95f5-b300c0b91779	487320bb-f919-4dd2-84f8-cd170ce2de37	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	700	RELEASED	\N	\N	2026-12-27 18:02:07.891881+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:07.909261+00	2026-12-26 18:02:07.9622+00	\N
bf2a5a87-3a8f-4d75-9dc2-6230233a5ff8	71d6d694-7a4a-445b-8ab9-41339539613c	824d9f46-ad90-4e4a-9b7b-0d79adffb045	487320bb-f919-4dd2-84f8-cd170ce2de37	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	300	AUTHORIZED	\N	\N	2026-12-27 18:02:07.984995+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	2026-12-26 18:02:07.999133+00	\N	\N
5724645b-1888-4ce0-8d50-cb244c263615	71d6d694-7a4a-445b-8ab9-41339539613c	febd06ce-de58-4517-8a33-fd50563736fb	487320bb-f919-4dd2-84f8-cd170ce2de37	c8f73f24-9120-4d6e-984a-e21511920535	USD	4000	CAPTURED	4000	58a703c0-16b6-48c8-94a4-589409da4de1	2027-01-02 18:02:09.974094+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.959533+00	2026-12-26 18:02:10.007321+00	PAYMENTS
cde10c81-c3a9-42be-8750-6453a4a60f2b	71d6d694-7a4a-445b-8ab9-41339539613c	275d4808-528d-4871-adb2-69422ed4b4ba	487320bb-f919-4dd2-84f8-cd170ce2de37	c8f73f24-9120-4d6e-984a-e21511920535	USD	800	AUTHORIZED	\N	\N	2027-01-02 18:02:10.216359+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	2026-12-26 18:02:10.202296+00	\N	PAYMENTS
a95a52f6-ca64-4207-b870-edb5617f11e6	71d6d694-7a4a-445b-8ab9-41339539613c	3002861f-355d-4191-9684-a7be3e2bea7b	487320bb-f919-4dd2-84f8-cd170ce2de37	c8f73f24-9120-4d6e-984a-e21511920535	USD	600	RELEASED	\N	\N	2027-01-02 18:02:10.29201+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.280692+00	2026-12-26 18:02:10.355555+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
2fc5a1bf-b4a6-4c78-9534-0718639fca10	7fd05b3f-7136-4906-824a-40c13ccef59a	71d6d694-7a4a-445b-8ab9-41339539613c	\\x9e5a43587cb7ef275a8a32656c379dfccd761e4a12bb64e5939bd3450b0b9016	f16a17f7-07f6-45be-90e6-72f886bc0a35	201	{"id":"f16a17f7-07f6-45be-90e6-72f886bc0a35","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-26T18:02:07.241619Z","createdAt":"2026-12-26T18:02:07.224247Z","bookingSeq":1,"createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"f16a17f7-07f6-45be-90e6-72f886bc0a35","accountId":"33e2463e-e6cb-4f8a-aef2-dba35edce395","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-26T18:02:07.241619Z"},{"transactionId":"f16a17f7-07f6-45be-90e6-72f886bc0a35","accountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-26T18:02:07.241619Z"}]}	2026-12-26 18:02:07.224247+00	2026-12-26 18:02:07.224247+00	POST_TRANSACTION	TRANSACTION	f16a17f7-07f6-45be-90e6-72f886bc0a35	/v1/transactions/f16a17f7-07f6-45be-90e6-72f886bc0a35
2fc5a1bf-b4a6-4c78-9534-0718639fca10	345d9f5e-3296-47d0-9bc8-0024b9e395d7	71d6d694-7a4a-445b-8ab9-41339539613c	\\xe1e09b857b7493e2ad2d7147a563a4c4a102add6029f9d1e11fa94582c47c6fd	ec7964b8-8c09-45e8-bc4c-f35b70958e64	201	{"id":"ec7964b8-8c09-45e8-bc4c-f35b70958e64","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-26T18:02:07.499074Z","createdAt":"2026-12-26T18:02:07.490989Z","bookingSeq":2,"createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"ec7964b8-8c09-45e8-bc4c-f35b70958e64","accountId":"33e2463e-e6cb-4f8a-aef2-dba35edce395","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-26T18:02:07.499074Z"},{"transactionId":"ec7964b8-8c09-45e8-bc4c-f35b70958e64","accountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-26T18:02:07.499074Z"}]}	2026-12-26 18:02:07.490989+00	2026-12-26 18:02:07.490989+00	POST_TRANSACTION	TRANSACTION	ec7964b8-8c09-45e8-bc4c-f35b70958e64	/v1/transactions/ec7964b8-8c09-45e8-bc4c-f35b70958e64
2fc5a1bf-b4a6-4c78-9534-0718639fca10	baa7508e-4354-4d3d-b628-96767454b98e	71d6d694-7a4a-445b-8ab9-41339539613c	\\x0f5db6c18c87dfb225f997ea8f7d19a40cba1c37ee1d1cb082e37af319448a18	98ff0bef-8cdf-45a7-8ff6-20ade909ce54	201	{"id":"98ff0bef-8cdf-45a7-8ff6-20ade909ce54","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","status":"POSTED","kind":"REVERSAL","description":"Reversal of ec7964b8-8c09-45e8-bc4c-f35b70958e64","externalReference":null,"metadata":null,"effectiveAt":"2026-12-26T18:02:07.577063Z","createdAt":"2026-12-26T18:02:07.563371Z","bookingSeq":3,"createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","reversesTransactionId":"ec7964b8-8c09-45e8-bc4c-f35b70958e64","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"98ff0bef-8cdf-45a7-8ff6-20ade909ce54","accountId":"33e2463e-e6cb-4f8a-aef2-dba35edce395","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-26T18:02:07.577063Z"},{"transactionId":"98ff0bef-8cdf-45a7-8ff6-20ade909ce54","accountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-26T18:02:07.577063Z"}]}	2026-12-26 18:02:07.563371+00	2026-12-26 18:02:07.563371+00	REVERSE_TRANSACTION	TRANSACTION	98ff0bef-8cdf-45a7-8ff6-20ade909ce54	/v1/transactions/98ff0bef-8cdf-45a7-8ff6-20ade909ce54
2fc5a1bf-b4a6-4c78-9534-0718639fca10	ff2b1a69-75ef-49f1-834c-89ca4a0eb749	71d6d694-7a4a-445b-8ab9-41339539613c	\\xfde366e7121d33109bd632e82028ab1096646d7f3ffdb25641743b90eee792d1	e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	201	{"id":"e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-26T18:02:07.656353Z","createdAt":"2026-12-26T18:02:07.644871Z","bookingSeq":4,"createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","reversesTransactionId":null,"adjustsTransactionId":"ec7964b8-8c09-45e8-bc4c-f35b70958e64","reason":"bank fee correction","entries":[{"transactionId":"e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d","accountId":"51f9b6da-c2d3-488d-9038-4e9fefa1b29b","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-26T18:02:07.656353Z"},{"transactionId":"e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d","accountId":"94fd8b85-8776-4efe-9a0b-76c72e963e8a","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-26T18:02:07.656353Z"}]}	2026-12-26 18:02:07.644871+00	2026-12-26 18:02:07.644871+00	POST_TRANSACTION	TRANSACTION	e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	/v1/transactions/e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d
2fc5a1bf-b4a6-4c78-9534-0718639fca10	a6fb0b30-00a7-4191-aca6-da41c981c741	71d6d694-7a4a-445b-8ab9-41339539613c	\\x9ec63458671443ea1c93db6de39f6c38870683a8464f7bf3a418b2d3e32c681d	9900220c-9222-472d-a1b8-90c8c63ad103	201	{"id":"61ca9d1d-be98-40dc-9db2-48c8e54e0018","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","state":"AUTHORIZED","sourceAccountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","destinationAccountId":"07b568ed-56ec-480e-827a-c1e22ca770b7","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"9900220c-9222-472d-a1b8-90c8c63ad103","captureTransactionId":null,"expiresAt":"2026-12-27T18:02:07.688660Z","createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","closedBy":null,"createdAt":"2026-12-26T18:02:07.717988Z","closedAt":null}	2026-12-26 18:02:07.717988+00	2026-12-26 18:02:07.717988+00	AUTHORIZE_HOLD	HOLD	61ca9d1d-be98-40dc-9db2-48c8e54e0018	/v1/holds/61ca9d1d-be98-40dc-9db2-48c8e54e0018
2fc5a1bf-b4a6-4c78-9534-0718639fca10	23245dea-7438-4250-bd1b-4ecb450bb609	71d6d694-7a4a-445b-8ab9-41339539613c	\\xb5d9a232dd2a4167ba64c5dcdc66f2159d448092a41dd7566b7d286c216b1ca7	30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	200	{"id":"61ca9d1d-be98-40dc-9db2-48c8e54e0018","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","state":"CAPTURED","sourceAccountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","destinationAccountId":"07b568ed-56ec-480e-827a-c1e22ca770b7","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"9900220c-9222-472d-a1b8-90c8c63ad103","captureTransactionId":"30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a","expiresAt":"2026-12-27T18:02:07.688660Z","createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","closedBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","createdAt":"2026-12-26T18:02:07.717988Z","closedAt":"2026-12-26T18:02:07.817871Z"}	2026-12-26 18:02:07.817871+00	2026-12-26 18:02:07.817871+00	CAPTURE_HOLD	HOLD	61ca9d1d-be98-40dc-9db2-48c8e54e0018	/v1/holds/61ca9d1d-be98-40dc-9db2-48c8e54e0018
2fc5a1bf-b4a6-4c78-9534-0718639fca10	6fa1f454-3544-428a-83ab-8db672e63446	71d6d694-7a4a-445b-8ab9-41339539613c	\\xc252282357cf342c1a8793723ad8bed20c61df1c4ba5284dc6e197e1550b3e1b	06b5fc7a-36cb-404c-95f5-b300c0b91779	201	{"id":"f165a8e4-ccc6-4bc8-946f-406b741999bf","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","state":"AUTHORIZED","sourceAccountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","destinationAccountId":"07b568ed-56ec-480e-827a-c1e22ca770b7","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"06b5fc7a-36cb-404c-95f5-b300c0b91779","captureTransactionId":null,"expiresAt":"2026-12-27T18:02:07.891881Z","createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","closedBy":null,"createdAt":"2026-12-26T18:02:07.909261Z","closedAt":null}	2026-12-26 18:02:07.909261+00	2026-12-26 18:02:07.909261+00	AUTHORIZE_HOLD	HOLD	f165a8e4-ccc6-4bc8-946f-406b741999bf	/v1/holds/f165a8e4-ccc6-4bc8-946f-406b741999bf
2fc5a1bf-b4a6-4c78-9534-0718639fca10	acddd8fa-e965-40f6-bc86-3a60712e3fcc	71d6d694-7a4a-445b-8ab9-41339539613c	\\x1c7631b92deec5d0030047b05c10767adf5d6144ff7ec5784637afb336e89d04	\N	200	{"id":"f165a8e4-ccc6-4bc8-946f-406b741999bf","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","state":"RELEASED","sourceAccountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","destinationAccountId":"07b568ed-56ec-480e-827a-c1e22ca770b7","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"06b5fc7a-36cb-404c-95f5-b300c0b91779","captureTransactionId":null,"expiresAt":"2026-12-27T18:02:07.891881Z","createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","closedBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","createdAt":"2026-12-26T18:02:07.909261Z","closedAt":"2026-12-26T18:02:07.962200Z"}	2026-12-26 18:02:07.9622+00	2026-12-26 18:02:07.9622+00	RELEASE_HOLD	HOLD	f165a8e4-ccc6-4bc8-946f-406b741999bf	/v1/holds/f165a8e4-ccc6-4bc8-946f-406b741999bf
2fc5a1bf-b4a6-4c78-9534-0718639fca10	f30da1b4-ca83-4186-a9af-f670255c183b	71d6d694-7a4a-445b-8ab9-41339539613c	\\x10d852247de758e410b92e1b73d0032b9bcfdf31f9e5ee6363a2ae60ede4f363	824d9f46-ad90-4e4a-9b7b-0d79adffb045	201	{"id":"bf2a5a87-3a8f-4d75-9dc2-6230233a5ff8","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","state":"AUTHORIZED","sourceAccountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","destinationAccountId":"07b568ed-56ec-480e-827a-c1e22ca770b7","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"824d9f46-ad90-4e4a-9b7b-0d79adffb045","captureTransactionId":null,"expiresAt":"2026-12-27T18:02:07.984995Z","createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","closedBy":null,"createdAt":"2026-12-26T18:02:07.999133Z","closedAt":null}	2026-12-26 18:02:07.999133+00	2026-12-26 18:02:07.999133+00	AUTHORIZE_HOLD	HOLD	bf2a5a87-3a8f-4d75-9dc2-6230233a5ff8	/v1/holds/bf2a5a87-3a8f-4d75-9dc2-6230233a5ff8
2fc5a1bf-b4a6-4c78-9534-0718639fca10	d1f87795-6034-41f7-a5dc-4fa4fc781720	71d6d694-7a4a-445b-8ab9-41339539613c	\\xf31f4b0507c9c7c339cab40276db8cbc24ba0dbd60ba58896289513e0ca0b886	8ce67593-6d47-41df-b552-c606588dfd97	201	{"id":"8ce67593-6d47-41df-b552-c606588dfd97","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-26T18:02:08.092372Z","bookingSeq":9,"createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"8ce67593-6d47-41df-b552-c606588dfd97","accountId":"33e2463e-e6cb-4f8a-aef2-dba35edce395","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"8ce67593-6d47-41df-b552-c606588dfd97","accountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-26 18:02:08.092372+00	2026-12-26 18:02:08.092372+00	POST_TRANSACTION	TRANSACTION	8ce67593-6d47-41df-b552-c606588dfd97	/v1/transactions/8ce67593-6d47-41df-b552-c606588dfd97
2fc5a1bf-b4a6-4c78-9534-0718639fca10	70b069f3-7e89-4691-aa02-063ac664e33f	71d6d694-7a4a-445b-8ab9-41339539613c	\\x247e64065d069ad413d487ae0ed5af7d9ea41b0c79b5c931b39acbf9de010fa1	eb503020-7789-4e66-8ae9-2233dbe9d3af	201	{"id":"178b14b4-aeaf-497e-ad3d-1f0c058c04be","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","transactionId":"eb503020-7789-4e66-8ae9-2233dbe9d3af","sourceAccountId":"487320bb-f919-4dd2-84f8-cd170ce2de37","targetAccountId":"33c2e239-96a4-4024-a68d-7288716deab0","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"2fc5a1bf-b4a6-4c78-9534-0718639fca10","createdAt":"2026-12-26T18:02:08.326588Z"}	2026-12-26 18:02:08.326588+00	2026-12-26 18:02:08.326588+00	CONVERT_FX	FX_CONVERSION	178b14b4-aeaf-497e-ad3d-1f0c058c04be	/v1/fx-conversions/178b14b4-aeaf-497e-ad3d-1f0c058c04be
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason) FROM stdin;
f16a17f7-07f6-45be-90e6-72f886bc0a35	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	transfer	2026-12-26 18:02:07.241619+00	2026-12-26 18:02:07.224247+00	1	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	STANDARD	\N	\N	\N
ec7964b8-8c09-45e8-bc4c-f35b70958e64	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	transfer	2026-12-26 18:02:07.499074+00	2026-12-26 18:02:07.490989+00	2	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	STANDARD	\N	\N	\N
98ff0bef-8cdf-45a7-8ff6-20ade909ce54	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Reversal of ec7964b8-8c09-45e8-bc4c-f35b70958e64	2026-12-26 18:02:07.577063+00	2026-12-26 18:02:07.563371+00	3	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	REVERSAL	ec7964b8-8c09-45e8-bc4c-f35b70958e64	\N	\N
e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	\N	2026-12-26 18:02:07.656353+00	2026-12-26 18:02:07.644871+00	4	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	ADJUSTMENT	\N	ec7964b8-8c09-45e8-bc4c-f35b70958e64	bank fee correction
9900220c-9222-472d-a1b8-90c8c63ad103	71d6d694-7a4a-445b-8ab9-41339539613c	ARCHIVED	\N	2026-12-26 18:02:07.726584+00	2026-12-26 18:02:07.717988+00	5	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Capture of hold 61ca9d1d-be98-40dc-9db2-48c8e54e0018	2026-12-26 18:02:07.824969+00	2026-12-26 18:02:07.817871+00	6	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_CAPTURE	\N	\N	\N
06b5fc7a-36cb-404c-95f5-b300c0b91779	71d6d694-7a4a-445b-8ab9-41339539613c	ARCHIVED	\N	2026-12-26 18:02:07.916658+00	2026-12-26 18:02:07.909261+00	7	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
824d9f46-ad90-4e4a-9b7b-0d79adffb045	71d6d694-7a4a-445b-8ab9-41339539613c	PENDING	\N	2026-12-26 18:02:08.004686+00	2026-12-26 18:02:07.999133+00	8	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
8ce67593-6d47-41df-b552-c606588dfd97	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-26 18:02:08.092372+00	9	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	STANDARD	\N	\N	\N
eb503020-7789-4e66-8ae9-2233dbe9d3af	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	\N	2026-12-26 18:02:08.345619+00	2026-12-26 18:02:08.326588+00	10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N
5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Capture of payment 16839288-c683-4072-87d2-1f6dbdf714b8	2026-12-26 18:02:08.73998+00	2026-12-26 18:02:08.724529+00	11	00000000-0000-0000-0000-000000000000	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
524a76da-dfe2-4320-99ff-97dc4abe6b99	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Refund 0b8db68b-75bc-4418-ba95-4948831d99cb of payment 16839288-c683-4072-87d2-1f6dbdf714b8	2026-12-26 18:02:08.932528+00	2026-12-26 18:02:08.919155+00	12	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	REFUND	\N	\N	\N
b3a56c13-adc3-4530-895d-026336048f22	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Capture of payment fbf9c201-5650-4d78-be48-3333a983bf02	2026-12-26 18:02:09.135978+00	2026-12-26 18:02:09.127284+00	13	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
05d4e2bc-29e4-4567-bb88-f78b599a7bf5	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Refund c71a154e-24bc-4a9c-8e97-db3633110c46 of payment fbf9c201-5650-4d78-be48-3333a983bf02	2026-12-26 18:02:09.268194+00	2026-12-26 18:02:09.259564+00	14	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	REFUND	\N	\N	\N
802892a7-b681-41cc-a038-afeb8b6689b9	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Capture of payment 84f08cf5-946d-44c7-94f3-88cf40dade20	2026-12-26 18:02:09.491915+00	2026-12-26 18:02:09.481992+00	15	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
febd06ce-de58-4517-8a33-fd50563736fb	71d6d694-7a4a-445b-8ab9-41339539613c	ARCHIVED	Payment 29dca33f-d018-4725-a9ed-f282c3b5a6be	2026-12-26 18:02:09.976574+00	2026-12-26 18:02:09.959533+00	16	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
58a703c0-16b6-48c8-94a4-589409da4de1	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Capture of hold 5724645b-1888-4ce0-8d50-cb244c263615	2026-12-26 18:02:10.017962+00	2026-12-26 18:02:10.007321+00	17	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_CAPTURE	\N	\N	\N
14c62353-7da5-4c76-b5cf-2c4cbea060aa	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Fee of hold capture 5724645b-1888-4ce0-8d50-cb244c263615	2026-12-26 18:02:10.010945+00	2026-12-26 18:02:10.007321+00	18	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	PAYMENT_FEE	\N	\N	\N
1ce02cef-a678-456b-8f56-2766abb4638d	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Refund de74c3b5-5c11-4d94-924f-eeb67180baf6 of payment 29dca33f-d018-4725-a9ed-f282c3b5a6be	2026-12-26 18:02:10.136504+00	2026-12-26 18:02:10.128499+00	19	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	REFUND	\N	\N	\N
275d4808-528d-4871-adb2-69422ed4b4ba	71d6d694-7a4a-445b-8ab9-41339539613c	PENDING	Payment f0ce21e8-1ec4-489f-82e0-730a3aee3877	2026-12-26 18:02:10.218771+00	2026-12-26 18:02:10.202296+00	20	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
3002861f-355d-4191-9684-a7be3e2bea7b	71d6d694-7a4a-445b-8ab9-41339539613c	ARCHIVED	Payment 8f660ecb-c468-4511-abed-a16c053107fc	2026-12-26 18:02:10.294249+00	2026-12-26 18:02:10.280692+00	21	2fc5a1bf-b4a6-4c78-9534-0718639fca10	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
81a59666-2d29-4d91-aa78-ea6105c5a04e	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Settlement SIM-A USD 2026-12-28	2026-12-26 18:02:12.698396+00	2026-12-26 18:02:12.672083+00	22	00000000-0000-0000-0000-000000000000	settlement:039ca82a-3366-42f2-9a48-9adc143b6c03	\N	SETTLEMENT	\N	\N	\N
1a88ad96-7c2f-403c-9f16-e43244022eb9	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Payout to merchant M1 for 2026-12-28	2026-12-26 18:02:12.887716+00	2026-12-26 18:02:12.844571+00	23	00000000-0000-0000-0000-000000000000	payout:7a88b6af-f623-4010-9d39-114bb170b60d	\N	PAYOUT	\N	\N	\N
f85c03e9-c032-4255-a369-4189ff951c2c	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Payout 7a88b6af-f623-4010-9d39-114bb170b60d returned	2026-12-26 18:02:13.081129+00	2026-12-26 18:02:13.075379+00	24	2fc5a1bf-b4a6-4c78-9534-0718639fca10	payout:7a88b6af-f623-4010-9d39-114bb170b60d	\N	PAYOUT_REVERSAL	\N	\N	\N
162ede20-6651-46d4-a3cb-235f91e5ebcf	71d6d694-7a4a-445b-8ab9-41339539613c	POSTED	Payout to merchant M1 for 2026-12-29	2026-12-26 18:02:13.149384+00	2026-12-26 18:02:13.134249+00	25	00000000-0000-0000-0000-000000000000	payout:01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	\N	PAYOUT	\N	\N	\N
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
71d6d694-7a4a-445b-8ab9-41339539613c	ledger-b92b5305-6866-4422-96f5-3685fcd05778	USD	2026-12-26 18:02:06.613734+00
\.


--
-- Data for Name: merchant_activity; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchant_activity (projection_version, event_id, merchant_id, ledger_id, payment_id, aggregate_version, event_type, refund_id, refund_status, from_status, status, cause, method, amount_minor, captured_amount_minor, fee_minor, refund_amount_minor, refunded_minor, currency, occurred_at, applied_at) FROM stdin;
\.


--
-- Data for Name: merchant_payout_settings; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchant_payout_settings (merchant_id, ledger_id, currency, schedule, weekly_day, calendar_code, payout_lag_business_days, minimum_payout_minor, destination_token, destination_last4, payouts_enabled, wallet_hold_business_days, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	71d6d694-7a4a-445b-8ab9-41339539613c	USD	DAILY	\N	FIX-UTC	1	100	dtok_fixturefixturefixture000	4242	t	0	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:12.828283+00	2026-12-26 18:02:12.828283+00
\.


--
-- Data for Name: merchants; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchants (id, ledger_id, code, name, currency, payable_account_id, fee_bps, fee_fixed_minor, created_by_api_key_id, created_at) FROM stdin;
d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	71d6d694-7a4a-445b-8ab9-41339539613c	M1	Merchant one	USD	c8f73f24-9120-4d6e-984a-e21511920535	290	30	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:06.854728+00
\.


--
-- Data for Name: outbox_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.outbox_events (id, seq, aggregate_type, aggregate_id, aggregate_version, ledger_id, source_table, source_id, topic, partition_key, event_type, schema_subject, payload_json, created_at, published_at, publish_attempts, last_error) FROM stdin;
b6b5dc8b-1286-4c81-b110-f733361eef87	1	LEDGER_TRANSACTION	f16a17f7-07f6-45be-90e6-72f886bc0a35	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	f16a17f7-07f6-45be-90e6-72f886bc0a35	ledgerline.ledger.transactions	f16a17f7-07f6-45be-90e6-72f886bc0a35	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "1c677d2a-b042-495b-9154-c54af86912df", "direction": "DEBIT", "account_id": "33e2463e-e6cb-4f8a-aef2-dba35edce395", "amount_minor": 50000, "account_version": 1}, {"currency": "USD", "entry_id": "caf93690-455e-43fc-89f7-6631d5e877c1", "direction": "CREDIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 50000, "account_version": 1}], "envelope": {"event_id": "b6b5dc8b-1286-4c81-b110-f733361eef87", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308127241619, "recorded_at": 1798308127388029, "aggregate_id": "f16a17f7-07f6-45be-90e6-72f886bc0a35", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "2b1f7d1e-4e40-447d-9b54-046e8b25abb8", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 1, "description": {"string": "transfer"}, "effective_at": 1798308127241619, "transaction_id": "f16a17f7-07f6-45be-90e6-72f886bc0a35", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:07.224247+00	\N	0	\N
c9dde6a8-f29b-482d-b52b-ed69039ece19	2	LEDGER_TRANSACTION	ec7964b8-8c09-45e8-bc4c-f35b70958e64	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	ec7964b8-8c09-45e8-bc4c-f35b70958e64	ledgerline.ledger.transactions	ec7964b8-8c09-45e8-bc4c-f35b70958e64	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "a2a5f27e-47c4-4aa2-8edd-2dff2020cd06", "direction": "DEBIT", "account_id": "33e2463e-e6cb-4f8a-aef2-dba35edce395", "amount_minor": 4000, "account_version": 2}, {"currency": "USD", "entry_id": "24e68efe-577e-4adb-ac6e-ce72c44a8b50", "direction": "CREDIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 4000, "account_version": 2}], "envelope": {"event_id": "c9dde6a8-f29b-482d-b52b-ed69039ece19", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308127499074, "recorded_at": 1798308127514988, "aggregate_id": "ec7964b8-8c09-45e8-bc4c-f35b70958e64", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "5871effb-9ade-4a7d-8511-a0716ff23043", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 2, "description": {"string": "transfer"}, "effective_at": 1798308127499074, "transaction_id": "ec7964b8-8c09-45e8-bc4c-f35b70958e64", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:07.490989+00	\N	0	\N
70d5e951-574c-4139-8cba-9f836803ae61	3	LEDGER_TRANSACTION	98ff0bef-8cdf-45a7-8ff6-20ade909ce54	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	98ff0bef-8cdf-45a7-8ff6-20ade909ce54	ledgerline.ledger.transactions	98ff0bef-8cdf-45a7-8ff6-20ade909ce54	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "141c7667-353d-484d-b846-3f2c86bb8ec0", "direction": "CREDIT", "account_id": "33e2463e-e6cb-4f8a-aef2-dba35edce395", "amount_minor": 4000, "account_version": 3}, {"currency": "USD", "entry_id": "bfbb2367-4a3a-4968-95a0-da762e21b2ce", "direction": "DEBIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 4000, "account_version": 3}], "envelope": {"event_id": "70d5e951-574c-4139-8cba-9f836803ae61", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308127577063, "recorded_at": 1798308127600780, "aggregate_id": "98ff0bef-8cdf-45a7-8ff6-20ade909ce54", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a1153ee3-9d55-43ec-bd83-8793c3617d3c", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 3, "description": {"string": "Reversal of ec7964b8-8c09-45e8-bc4c-f35b70958e64"}, "effective_at": 1798308127577063, "transaction_id": "98ff0bef-8cdf-45a7-8ff6-20ade909ce54", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": {"string": "ec7964b8-8c09-45e8-bc4c-f35b70958e64"}}	2026-12-26 18:02:07.563371+00	\N	0	\N
09a87fbf-9871-4e01-9750-bf86c40eaafa	4	LEDGER_TRANSACTION	e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	ledgerline.ledger.transactions	e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "bank fee correction"}, "entries": [{"currency": "USD", "entry_id": "b0225618-1211-4967-bcc7-9a1d095a1791", "direction": "DEBIT", "account_id": "94fd8b85-8776-4efe-9a0b-76c72e963e8a", "amount_minor": 10, "account_version": 1}, {"currency": "USD", "entry_id": "76e67ce6-72b0-42fb-8e0e-8debd4b29864", "direction": "CREDIT", "account_id": "51f9b6da-c2d3-488d-9038-4e9fefa1b29b", "amount_minor": 10, "account_version": 1}], "envelope": {"event_id": "09a87fbf-9871-4e01-9750-bf86c40eaafa", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308127656353, "recorded_at": 1798308127672199, "aggregate_id": "e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a76f5615-36c2-4d41-a8e1-32007dbeee27", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 4, "description": null, "effective_at": 1798308127656353, "transaction_id": "e17f8ed0-9adb-4b52-9d7f-9f2c3888db8d", "external_reference": null, "adjusts_transaction_id": {"string": "ec7964b8-8c09-45e8-bc4c-f35b70958e64"}, "reverses_transaction_id": null}	2026-12-26 18:02:07.644871+00	\N	0	\N
ca9263bc-c243-48ee-867a-f8bec4d07ef6	63	PAYOUT	7a88b6af-f623-4010-9d39-114bb170b60d	3	71d6d694-7a4a-445b-8ab9-41339539613c	payout_events	4b561a65-e93c-4dfb-b56f-69c6fe2bd5a8	ledgerline.payouts	7a88b6af-f623-4010-9d39-114bb170b60d	PayoutReturned	com.ledgerline.events.v1.PayoutReturned	{"currency": "USD", "envelope": {"event_id": "ca9263bc-c243-48ee-867a-f8bec4d07ef6", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PayoutReturned", "occurred_at": 1798308133081129, "recorded_at": 1798308133110492, "aggregate_id": "7a88b6af-f623-4010-9d39-114bb170b60d", "aggregate_type": "PAYOUT", "correlation_id": "59715bf0-4544-48d5-80a8-7cb90cc5ba06", "schema_version": 1, "aggregate_version": 3}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "payout_id": "7a88b6af-f623-4010-9d39-114bb170b60d", "item_count": 8, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "payout_date": 20815, "returned_at": 1798308133081129, "amount_minor": 12814, "return_reason": "ACCOUNT_CLOSED", "payout_file_id": "20f393d2-54ee-3c9a-839b-2119e2872c8a", "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "1a88ad96-7c2f-403c-9f16-e43244022eb9", "reversal_transaction_id": "f85c03e9-c032-4255-a369-4189ff951c2c"}	2026-12-26 18:02:13.075379+00	\N	0	\N
adfb6c7d-7f6e-4471-bed1-fd3bb2d4ef50	5	LEDGER_TRANSACTION	30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	ledgerline.ledger.transactions	30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "b812f455-6471-4316-9d90-b0ca4be62e35", "direction": "DEBIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 900, "account_version": 6}, {"currency": "USD", "entry_id": "279ccd30-826c-4c01-a35c-14a0fff9bcdd", "direction": "CREDIT", "account_id": "07b568ed-56ec-480e-827a-c1e22ca770b7", "amount_minor": 900, "account_version": 3}], "envelope": {"event_id": "adfb6c7d-7f6e-4471-bed1-fd3bb2d4ef50", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308127824969, "recorded_at": 1798308127866332, "aggregate_id": "30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "47b2ba56-235c-47af-a2e1-357157f4b516", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 6, "description": {"string": "Capture of hold 61ca9d1d-be98-40dc-9db2-48c8e54e0018"}, "effective_at": 1798308127824969, "transaction_id": "30f1abbc-6390-4c1a-9e05-4ff7c85c3b2a", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:07.817871+00	\N	0	\N
c6e5ef8d-7b6a-4a41-b64a-84f649dbb6ee	6	LEDGER_TRANSACTION	8ce67593-6d47-41df-b552-c606588dfd97	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	8ce67593-6d47-41df-b552-c606588dfd97	ledgerline.ledger.transactions	8ce67593-6d47-41df-b552-c606588dfd97	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "a3167b93-48ee-4b83-a483-e2d05a5cbba8", "direction": "DEBIT", "account_id": "33e2463e-e6cb-4f8a-aef2-dba35edce395", "amount_minor": 2500, "account_version": 4}, {"currency": "USD", "entry_id": "d71d1dc6-ee36-4949-890b-4affd827d707", "direction": "CREDIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 2500, "account_version": 10}], "envelope": {"event_id": "c6e5ef8d-7b6a-4a41-b64a-84f649dbb6ee", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1794355200000000, "recorded_at": 1798308128110476, "aggregate_id": "8ce67593-6d47-41df-b552-c606588dfd97", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "1f10d75d-63a8-435b-8a44-cf7c9fce08c0", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 9, "description": {"string": "transfer"}, "effective_at": 1794355200000000, "transaction_id": "8ce67593-6d47-41df-b552-c606588dfd97", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:08.092372+00	\N	0	\N
162d6ccf-602e-454a-b946-6c5033b2d38d	7	ACCOUNTING_PERIOD	17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	1	71d6d694-7a4a-445b-8ab9-41339539613c	accounting_periods	17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	ledgerline.periods	17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	AccountingPeriodClosed	com.ledgerline.events.v1.AccountingPeriodClosed	{"ends_at": 1796083200000000, "envelope": {"event_id": "162d6ccf-602e-454a-b946-6c5033b2d38d", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "AccountingPeriodClosed", "occurred_at": 1798308128151082, "recorded_at": 1798308128168613, "aggregate_id": "17cb03f2-3a5e-4fa0-ae61-ef01f467dee1", "aggregate_type": "ACCOUNTING_PERIOD", "correlation_id": "1c3a00ec-b24f-4008-bb07-728da2f19ea7", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798308128151082, "closed_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "period_id": "17cb03f2-3a5e-4fa0-ae61-ef01f467dee1", "starts_at": 1793491200000000, "closing_balances": [{"currency": "USD", "account_id": "07b568ed-56ec-480e-827a-c1e22ca770b7", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "1ace0649-f21a-4ee2-9936-555511e88433", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "21fc95c3-d85c-40d6-8f7a-fe5bcb35cf6a", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "33e2463e-e6cb-4f8a-aef2-dba35edce395", "posted_debits_minor": 2500, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "44005a59-49ff-485d-aa11-b830fd5e4298", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "posted_debits_minor": 0, "posted_credits_minor": 2500}, {"currency": "USD", "account_id": "51f9b6da-c2d3-488d-9038-4e9fefa1b29b", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "62a78792-2294-4e8d-aa7f-a0e9d803239c", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "94fd8b85-8776-4efe-9a0b-76c72e963e8a", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "aa5b2823-8e76-4d85-a459-01498a703e3e", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "b7b7e448-aca6-4854-b0d4-720f73537627", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "dcf9a247-8e9b-4237-afeb-e4ec6d4ae37a", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "f80e604b-25d1-4c64-9e30-7820fb794874", "posted_debits_minor": 0, "posted_credits_minor": 0}]}	2026-12-26 18:02:08.141021+00	\N	0	\N
4e5f2852-7340-4d3a-aa3f-f823e2cbf0f8	8	LEDGER_TRANSACTION	eb503020-7789-4e66-8ae9-2233dbe9d3af	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	eb503020-7789-4e66-8ae9-2233dbe9d3af	ledgerline.ledger.transactions	eb503020-7789-4e66-8ae9-2233dbe9d3af	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "FX_CONVERSION", "reason": null, "entries": [{"currency": "USD", "entry_id": "4f307965-7311-48e7-b31f-d39182c33eda", "direction": "DEBIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 1000, "account_version": 11}, {"currency": "USD", "entry_id": "20dce6fe-3bc9-43ad-a71a-922ea6ebadba", "direction": "CREDIT", "account_id": "62a78792-2294-4e8d-aa7f-a0e9d803239c", "amount_minor": 1000, "account_version": 1}, {"currency": "EUR", "entry_id": "ccdbe81a-29d7-4859-9268-a710794bfefa", "direction": "DEBIT", "account_id": "52ea6852-6e14-4cdc-b6bd-b0f345e5276d", "amount_minor": 1084, "account_version": 1}, {"currency": "EUR", "entry_id": "d6353746-00c0-4f39-829d-7d8a312d22bd", "direction": "CREDIT", "account_id": "33c2e239-96a4-4024-a68d-7288716deab0", "amount_minor": 1084, "account_version": 1}], "envelope": {"event_id": "4e5f2852-7340-4d3a-aa3f-f823e2cbf0f8", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308128345619, "recorded_at": 1798308128359206, "aggregate_id": "eb503020-7789-4e66-8ae9-2233dbe9d3af", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "480a3fe6-cf60-4f0e-80fd-91a728a7117f", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 10, "description": null, "effective_at": 1798308128345619, "transaction_id": "eb503020-7789-4e66-8ae9-2233dbe9d3af", "external_reference": {"string": "fx-upgrade"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:08.326588+00	\N	0	\N
203821f5-0299-41c8-9ba7-46b8a5fb6036	9	FX_CONVERSION	178b14b4-aeaf-497e-ad3d-1f0c058c04be	1	71d6d694-7a4a-445b-8ab9-41339539613c	fx_conversions	178b14b4-aeaf-497e-ad3d-1f0c058c04be	ledgerline.fx	178b14b4-aeaf-497e-ad3d-1f0c058c04be	FxConversionExecuted	com.ledgerline.events.v1.FxConversionExecuted	{"rate": "1.0845", "envelope": {"event_id": "203821f5-0299-41c8-9ba7-46b8a5fb6036", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "FxConversionExecuted", "occurred_at": 1798308128345619, "recorded_at": 1798308128373297, "aggregate_id": "178b14b4-aeaf-497e-ad3d-1f0c058c04be", "aggregate_type": "FX_CONVERSION", "correlation_id": "480a3fe6-cf60-4f0e-80fd-91a728a7117f", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "rate_source": "treasury-desk", "effective_at": 1798308128345619, "conversion_id": "178b14b4-aeaf-497e-ad3d-1f0c058c04be", "rounding_mode": "HALF_EVEN", "residual_minor": "0.5", "transaction_id": "eb503020-7789-4e66-8ae9-2233dbe9d3af", "quote_reference": "quote-upgrade", "source_currency": "USD", "target_currency": "EUR", "source_account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "target_account_id": "33c2e239-96a4-4024-a68d-7288716deab0", "source_amount_minor": 1000, "target_amount_minor": 1084, "unrounded_target_minor": "1084.5"}	2026-12-26 18:02:08.326588+00	\N	0	\N
c50cb462-f87c-4ce9-84d9-93162217b381	10	PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	59612e85-5229-41b7-a5e5-40fe076a6c9d	ledgerline.payments	16839288-c683-4072-87d2-1f6dbdf714b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c50cb462-f87c-4ce9-84d9-93162217b381", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308128437348, "recorded_at": 1798308128470221, "aggregate_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "aggregate_type": "PAYMENT", "correlation_id": "fb272ef9-7bf1-4cbb-92fa-6e853cb0b8e8", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798308128437348}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:08.437348+00	\N	0	\N
23f6781b-160e-4a75-92ef-12d6c27858ed	11	PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	de7063eb-ecc4-4f72-8457-06cee3b3aa91	ledgerline.payments	16839288-c683-4072-87d2-1f6dbdf714b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "23f6781b-160e-4a75-92ef-12d6c27858ed", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308128437348, "recorded_at": 1798308128537475, "aggregate_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "aggregate_type": "PAYMENT", "correlation_id": "fb272ef9-7bf1-4cbb-92fa-6e853cb0b8e8", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZING", "attempt_id": {"string": "0edf3035-7df4-42e1-8870-833954d04c9e"}, "payment_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798308128437348}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:08.437348+00	\N	0	\N
a7d40e2c-a36d-4b8c-b64f-aec325cbe0bb	12	PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	746d6d96-a9e6-4c01-a3ff-947765c046b2	ledgerline.payments	16839288-c683-4072-87d2-1f6dbdf714b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CALLBACK_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a7d40e2c-a36d-4b8c-b64f-aec325cbe0bb", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308128633692, "recorded_at": 1798308128671110, "aggregate_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "aggregate_type": "PAYMENT", "correlation_id": "e464bf99-75af-4d49-a80e-d77b4438e3a0", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "AUTHORIZED", "attempt_id": {"string": "0edf3035-7df4-42e1-8870-833954d04c9e"}, "payment_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798308128437348}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:08.633692+00	\N	0	\N
606fd6c4-9d49-4fbf-a41f-ab54cd461bf2	13	PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	4	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	9c3cb899-3f58-4338-a43f-da786a8c0949	ledgerline.payments	16839288-c683-4072-87d2-1f6dbdf714b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "606fd6c4-9d49-4fbf-a41f-ab54cd461bf2", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308128694081, "recorded_at": 1798308128708260, "aggregate_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "aggregate_type": "PAYMENT", "correlation_id": "e464bf99-75af-4d49-a80e-d77b4438e3a0", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "CAPTURING", "attempt_id": {"string": "ab472f0c-dd60-466c-82ee-9dd3cf708b39"}, "payment_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798308128437348}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:08.694081+00	\N	0	\N
a4ca4315-f164-4c09-8f58-5920993d92b9	14	LEDGER_TRANSACTION	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	ledgerline.ledger.transactions	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "ffdb2edf-b9fa-4cdb-afe9-15f34c87e2fa", "direction": "DEBIT", "account_id": "44005a59-49ff-485d-aa11-b830fd5e4298", "amount_minor": 10000, "account_version": 1}, {"currency": "USD", "entry_id": "f93477e7-7b93-4c5e-8e76-1b05c657505c", "direction": "CREDIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 9680, "account_version": 1}, {"currency": "USD", "entry_id": "6374955b-1dde-4b69-be19-b8bf8e2d989d", "direction": "CREDIT", "account_id": "f80e604b-25d1-4c64-9e30-7820fb794874", "amount_minor": 320, "account_version": 1}], "envelope": {"event_id": "a4ca4315-f164-4c09-8f58-5920993d92b9", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308128739980, "recorded_at": 1798308128756131, "aggregate_id": "5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "e464bf99-75af-4d49-a80e-d77b4438e3a0", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 11, "description": {"string": "Capture of payment 16839288-c683-4072-87d2-1f6dbdf714b8"}, "effective_at": 1798308128739980, "transaction_id": "5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:08.724529+00	\N	0	\N
f238fc54-4910-4972-85bc-31e6c4c64401	15	PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	5	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	ac873c5e-769c-4546-8b82-d3b3fdd5613f	ledgerline.payments	16839288-c683-4072-87d2-1f6dbdf714b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f238fc54-4910-4972-85bc-31e6c4c64401", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308128724529, "recorded_at": 1798308128768362, "aggregate_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "aggregate_type": "PAYMENT", "correlation_id": "e464bf99-75af-4d49-a80e-d77b4438e3a0", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 320}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "CAPTURED", "attempt_id": {"string": "ab472f0c-dd60-466c-82ee-9dd3cf708b39"}, "payment_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "from_status": {"string": "CAPTURING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798308128437348}, "captured_amount_minor": {"long": 10000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:08.724529+00	\N	0	\N
e3200b42-558c-4e3d-a271-12db2e9a1272	16	PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	6	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	580bfeee-3c3d-4957-b04f-ef0ac41b2fe3	ledgerline.payments	16839288-c683-4072-87d2-1f6dbdf714b8	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 3000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e3200b42-558c-4e3d-a271-12db2e9a1272", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "RefundStatusChanged", "occurred_at": 1798308128856165, "recorded_at": 1798308128885181, "aggregate_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "aggregate_type": "PAYMENT", "correlation_id": "2c6705d6-1d02-48bb-84e6-3e0525be1fd4", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 320}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "refund_id": "0b8db68b-75bc-4418-ba95-4948831d99cb", "attempt_id": {"string": "82c8240d-6349-423c-b943-cbb26d67ff26"}, "payment_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 3000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798308128866130}, "external_reference": null, "payment_created_at": {"long": 1798308128437348}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:08.856165+00	\N	0	\N
6452e858-7e81-4566-a25f-f7fb12c60374	17	LEDGER_TRANSACTION	524a76da-dfe2-4320-99ff-97dc4abe6b99	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	524a76da-dfe2-4320-99ff-97dc4abe6b99	ledgerline.ledger.transactions	524a76da-dfe2-4320-99ff-97dc4abe6b99	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "3f23c000-62e2-4d51-84cb-f6fee544fa66", "direction": "DEBIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 3000, "account_version": 2}, {"currency": "USD", "entry_id": "54adb7b5-59ec-4c2a-a4e3-6a57ea8bb11f", "direction": "CREDIT", "account_id": "44005a59-49ff-485d-aa11-b830fd5e4298", "amount_minor": 3000, "account_version": 2}], "envelope": {"event_id": "6452e858-7e81-4566-a25f-f7fb12c60374", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308128932528, "recorded_at": 1798308128946777, "aggregate_id": "524a76da-dfe2-4320-99ff-97dc4abe6b99", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "2c6705d6-1d02-48bb-84e6-3e0525be1fd4", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 12, "description": {"string": "Refund 0b8db68b-75bc-4418-ba95-4948831d99cb of payment 16839288-c683-4072-87d2-1f6dbdf714b8"}, "effective_at": 1798308128932528, "transaction_id": "524a76da-dfe2-4320-99ff-97dc4abe6b99", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:08.919155+00	\N	0	\N
f14d1371-fb75-4e4f-b307-1688f4a9ffce	18	PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	7	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	32d62cf0-41aa-4ea9-8068-6ba288e1df83	ledgerline.payments	16839288-c683-4072-87d2-1f6dbdf714b8	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 3000}, "currency": "USD", "envelope": {"event_id": "f14d1371-fb75-4e4f-b307-1688f4a9ffce", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "RefundStatusChanged", "occurred_at": 1798308128919155, "recorded_at": 1798308128961569, "aggregate_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "aggregate_type": "PAYMENT", "correlation_id": "2c6705d6-1d02-48bb-84e6-3e0525be1fd4", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 320}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "refund_id": "0b8db68b-75bc-4418-ba95-4948831d99cb", "attempt_id": {"string": "82c8240d-6349-423c-b943-cbb26d67ff26"}, "payment_id": "16839288-c683-4072-87d2-1f6dbdf714b8", "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 3000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798308128866130}, "external_reference": null, "payment_created_at": {"long": 1798308128437348}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": {"string": "524a76da-dfe2-4320-99ff-97dc4abe6b99"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:08.919155+00	\N	0	\N
68bba73b-5a2a-4673-87a5-832b23504859	19	PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	b14f0f5d-da8e-43cc-8ad8-2b62c32ed8f1	ledgerline.payments	fbf9c201-5650-4d78-be48-3333a983bf02	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "68bba73b-5a2a-4673-87a5-832b23504859", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129024953, "recorded_at": 1798308129038219, "aggregate_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "aggregate_type": "PAYMENT", "correlation_id": "ab2200ce-e740-4cce-b0bf-5bd4c428b5b8", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129024953}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:09.024953+00	\N	0	\N
b326f4ab-13cd-4982-bcbd-d7fd1ca3f937	20	PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	654d8a13-78ac-43c8-b7c5-1d3869e18e83	ledgerline.payments	fbf9c201-5650-4d78-be48-3333a983bf02	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b326f4ab-13cd-4982-bcbd-d7fd1ca3f937", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129024953, "recorded_at": 1798308129057453, "aggregate_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "aggregate_type": "PAYMENT", "correlation_id": "ab2200ce-e740-4cce-b0bf-5bd4c428b5b8", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZING", "attempt_id": {"string": "71d3009c-afcf-4210-83fd-0a6f9c6e4131"}, "payment_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129024953}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.024953+00	\N	0	\N
bee8857d-41bd-4e3d-a86b-ea296c33063d	21	PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	91a5a853-f3de-442a-aa1a-0bd7dcef3a2f	ledgerline.payments	fbf9c201-5650-4d78-be48-3333a983bf02	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "bee8857d-41bd-4e3d-a86b-ea296c33063d", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129071661, "recorded_at": 1798308129088512, "aggregate_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "aggregate_type": "PAYMENT", "correlation_id": "ab2200ce-e740-4cce-b0bf-5bd4c428b5b8", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZED", "attempt_id": {"string": "71d3009c-afcf-4210-83fd-0a6f9c6e4131"}, "payment_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129024953}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.071661+00	\N	0	\N
60488cc0-0b12-458e-8ec9-cc77fa2f2d44	22	PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	4	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	3469dcec-9869-47f2-875c-6ebeeda46398	ledgerline.payments	fbf9c201-5650-4d78-be48-3333a983bf02	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "60488cc0-0b12-458e-8ec9-cc77fa2f2d44", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129096787, "recorded_at": 1798308129113500, "aggregate_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "aggregate_type": "PAYMENT", "correlation_id": "ab2200ce-e740-4cce-b0bf-5bd4c428b5b8", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CAPTURING", "attempt_id": {"string": "421f60fc-a055-4a96-bef6-f53adf09e702"}, "payment_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129024953}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.096787+00	\N	0	\N
3d936f85-fead-4198-a20f-b5978884dd8a	23	LEDGER_TRANSACTION	b3a56c13-adc3-4530-895d-026336048f22	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	b3a56c13-adc3-4530-895d-026336048f22	ledgerline.ledger.transactions	b3a56c13-adc3-4530-895d-026336048f22	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "374dd70a-8395-4a47-a469-6d8753b55aac", "direction": "DEBIT", "account_id": "44005a59-49ff-485d-aa11-b830fd5e4298", "amount_minor": 2000, "account_version": 3}, {"currency": "USD", "entry_id": "d52e763d-8885-4f43-86df-bd167efed996", "direction": "CREDIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 1912, "account_version": 3}, {"currency": "USD", "entry_id": "f1d582c9-8784-4e87-b61d-b9f09f5ee9af", "direction": "CREDIT", "account_id": "f80e604b-25d1-4c64-9e30-7820fb794874", "amount_minor": 88, "account_version": 2}], "envelope": {"event_id": "3d936f85-fead-4198-a20f-b5978884dd8a", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308129135978, "recorded_at": 1798308129149551, "aggregate_id": "b3a56c13-adc3-4530-895d-026336048f22", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "ab2200ce-e740-4cce-b0bf-5bd4c428b5b8", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 13, "description": {"string": "Capture of payment fbf9c201-5650-4d78-be48-3333a983bf02"}, "effective_at": 1798308129135978, "transaction_id": "b3a56c13-adc3-4530-895d-026336048f22", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:09.127284+00	\N	0	\N
f6996a90-bd28-4195-a951-7e3a26ba626a	24	PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	5	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	de88d0ac-d944-42ef-bc0c-28cc222212c6	ledgerline.payments	fbf9c201-5650-4d78-be48-3333a983bf02	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f6996a90-bd28-4195-a951-7e3a26ba626a", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129127284, "recorded_at": 1798308129158801, "aggregate_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "aggregate_type": "PAYMENT", "correlation_id": "ab2200ce-e740-4cce-b0bf-5bd4c428b5b8", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 88}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CAPTURED", "attempt_id": {"string": "421f60fc-a055-4a96-bef6-f53adf09e702"}, "payment_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "from_status": {"string": "CAPTURING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129024953}, "captured_amount_minor": {"long": 2000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.127284+00	\N	0	\N
bb3752a2-a978-40e5-a3d3-a513de09ec44	25	PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	6	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	673bb29d-8459-4c53-b0c6-3ed4bdba254a	ledgerline.payments	fbf9c201-5650-4d78-be48-3333a983bf02	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 2000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "bb3752a2-a978-40e5-a3d3-a513de09ec44", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "RefundStatusChanged", "occurred_at": 1798308129233851, "recorded_at": 1798308129247480, "aggregate_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "aggregate_type": "PAYMENT", "correlation_id": "7b56d030-65ab-4cf9-82b1-7dcbceda426b", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 88}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "refund_id": "c71a154e-24bc-4a9c-8e97-db3633110c46", "attempt_id": {"string": "bbc26d71-cb4c-422e-bc0a-f705d4dae357"}, "payment_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798308129237737}, "external_reference": null, "payment_created_at": {"long": 1798308129024953}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.233851+00	\N	0	\N
e6a42fd2-7f90-46db-a49d-7c0d559b0ace	26	LEDGER_TRANSACTION	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	ledgerline.ledger.transactions	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "91425ac8-5b15-4dde-99cc-f390216300c0", "direction": "DEBIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 2000, "account_version": 4}, {"currency": "USD", "entry_id": "9e87f7e6-7def-4a73-95fb-9d610a839690", "direction": "CREDIT", "account_id": "44005a59-49ff-485d-aa11-b830fd5e4298", "amount_minor": 2000, "account_version": 4}], "envelope": {"event_id": "e6a42fd2-7f90-46db-a49d-7c0d559b0ace", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308129268194, "recorded_at": 1798308129281347, "aggregate_id": "05d4e2bc-29e4-4567-bb88-f78b599a7bf5", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "7b56d030-65ab-4cf9-82b1-7dcbceda426b", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 14, "description": {"string": "Refund c71a154e-24bc-4a9c-8e97-db3633110c46 of payment fbf9c201-5650-4d78-be48-3333a983bf02"}, "effective_at": 1798308129268194, "transaction_id": "05d4e2bc-29e4-4567-bb88-f78b599a7bf5", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:09.259564+00	\N	0	\N
a9d66540-9529-4cde-bc04-b9a04c19f5e4	27	PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	7	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	c0778aff-ab11-4777-9361-9cd745e698b1	ledgerline.payments	fbf9c201-5650-4d78-be48-3333a983bf02	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 2000}, "currency": "USD", "envelope": {"event_id": "a9d66540-9529-4cde-bc04-b9a04c19f5e4", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "RefundStatusChanged", "occurred_at": 1798308129259564, "recorded_at": 1798308129292288, "aggregate_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "aggregate_type": "PAYMENT", "correlation_id": "7b56d030-65ab-4cf9-82b1-7dcbceda426b", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 88}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "refund_id": "c71a154e-24bc-4a9c-8e97-db3633110c46", "attempt_id": {"string": "bbc26d71-cb4c-422e-bc0a-f705d4dae357"}, "payment_id": "fbf9c201-5650-4d78-be48-3333a983bf02", "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "refund_status": "SUCCEEDED", "payment_status": "REFUNDED", "refund_created_at": {"long": 1798308129237737}, "external_reference": null, "payment_created_at": {"long": 1798308129024953}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": {"string": "05d4e2bc-29e4-4567-bb88-f78b599a7bf5"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.259564+00	\N	0	\N
c92fa02c-1c9d-4723-b98b-68c7ed8ad63d	28	PAYMENT	84f08cf5-946d-44c7-94f3-88cf40dade20	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	f07f41f8-7a4f-4963-a796-232f16930113	ledgerline.payments	84f08cf5-946d-44c7-94f3-88cf40dade20	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c92fa02c-1c9d-4723-b98b-68c7ed8ad63d", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129339759, "recorded_at": 1798308129349776, "aggregate_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "aggregate_type": "PAYMENT", "correlation_id": "58d620a6-1e4e-4397-81cb-d5858ceccfbc", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798308129339759}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:09.339759+00	\N	0	\N
d30216a4-8459-479b-ad56-6a2992091426	29	PAYMENT	84f08cf5-946d-44c7-94f3-88cf40dade20	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	8730efcb-65d4-4128-81c8-4457b43f9532	ledgerline.payments	84f08cf5-946d-44c7-94f3-88cf40dade20	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d30216a4-8459-479b-ad56-6a2992091426", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129339759, "recorded_at": 1798308129363780, "aggregate_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "aggregate_type": "PAYMENT", "correlation_id": "58d620a6-1e4e-4397-81cb-d5858ceccfbc", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZING", "attempt_id": {"string": "dd51cd45-5c02-4df5-94e6-19d7fd613f83"}, "payment_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798308129339759}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.339759+00	\N	0	\N
98b5f0eb-fa5f-4cef-93f4-1a720a2da635	30	PAYMENT	84f08cf5-946d-44c7-94f3-88cf40dade20	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	35b89725-9b05-487b-a59e-364f3fdb2141	ledgerline.payments	84f08cf5-946d-44c7-94f3-88cf40dade20	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "98b5f0eb-fa5f-4cef-93f4-1a720a2da635", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129376345, "recorded_at": 1798308129388006, "aggregate_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "aggregate_type": "PAYMENT", "correlation_id": "58d620a6-1e4e-4397-81cb-d5858ceccfbc", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZED", "attempt_id": {"string": "dd51cd45-5c02-4df5-94e6-19d7fd613f83"}, "payment_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798308129339759}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.376345+00	\N	0	\N
fb56f5e9-7cb7-4bc0-bf29-c6deee90f478	31	PAYMENT	84f08cf5-946d-44c7-94f3-88cf40dade20	4	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	adfcd5f5-4884-4de7-bd3d-ca22e158fdc5	ledgerline.payments	84f08cf5-946d-44c7-94f3-88cf40dade20	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "fb56f5e9-7cb7-4bc0-bf29-c6deee90f478", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129449156, "recorded_at": 1798308129466704, "aggregate_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "aggregate_type": "PAYMENT", "correlation_id": "87f6338b-c0c4-4177-ab69-46fd45a02d9c", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CAPTURING", "attempt_id": {"string": "87c6bcfa-7ab1-4a13-bad4-43bfabcb4048"}, "payment_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798308129339759}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.449156+00	\N	0	\N
79a483fc-d601-4a7e-9d4b-527c50bcd4fe	32	LEDGER_TRANSACTION	802892a7-b681-41cc-a038-afeb8b6689b9	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	802892a7-b681-41cc-a038-afeb8b6689b9	ledgerline.ledger.transactions	802892a7-b681-41cc-a038-afeb8b6689b9	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "aeb3073c-3347-4193-be11-72ecacbc4045", "direction": "DEBIT", "account_id": "44005a59-49ff-485d-aa11-b830fd5e4298", "amount_minor": 3500, "account_version": 5}, {"currency": "USD", "entry_id": "d180d983-8622-4326-accc-99cb0c682e4a", "direction": "CREDIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 3368, "account_version": 5}, {"currency": "USD", "entry_id": "3ffa82e1-f0d1-4e26-8df3-5d96c9c7b0fe", "direction": "CREDIT", "account_id": "f80e604b-25d1-4c64-9e30-7820fb794874", "amount_minor": 132, "account_version": 3}], "envelope": {"event_id": "79a483fc-d601-4a7e-9d4b-527c50bcd4fe", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308129491915, "recorded_at": 1798308129509558, "aggregate_id": "802892a7-b681-41cc-a038-afeb8b6689b9", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "87f6338b-c0c4-4177-ab69-46fd45a02d9c", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 15, "description": {"string": "Capture of payment 84f08cf5-946d-44c7-94f3-88cf40dade20"}, "effective_at": 1798308129491915, "transaction_id": "802892a7-b681-41cc-a038-afeb8b6689b9", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:09.481992+00	\N	0	\N
5274efaa-24c9-4384-90bd-1f28fd288463	33	PAYMENT	84f08cf5-946d-44c7-94f3-88cf40dade20	5	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	482193fa-4204-4e1b-bbf2-6784667746f6	ledgerline.payments	84f08cf5-946d-44c7-94f3-88cf40dade20	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5274efaa-24c9-4384-90bd-1f28fd288463", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129481992, "recorded_at": 1798308129521258, "aggregate_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "aggregate_type": "PAYMENT", "correlation_id": "87f6338b-c0c4-4177-ab69-46fd45a02d9c", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 132}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CAPTURED", "attempt_id": {"string": "87c6bcfa-7ab1-4a13-bad4-43bfabcb4048"}, "payment_id": "84f08cf5-946d-44c7-94f3-88cf40dade20", "from_status": {"string": "CAPTURING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798308129339759}, "captured_amount_minor": {"long": 3500}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.481992+00	\N	0	\N
1d4fe28f-74d9-49e5-9a48-c61bd8ff274a	34	PAYMENT	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	31f0848f-ca25-45aa-bf36-4b913397f491	ledgerline.payments	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "1d4fe28f-74d9-49e5-9a48-c61bd8ff274a", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129585590, "recorded_at": 1798308129601836, "aggregate_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "aggregate_type": "PAYMENT", "correlation_id": "8bb818d9-cdcf-4f7d-a03b-d31fb54f03b6", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798308129585590}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:09.58559+00	\N	0	\N
6e065745-8af9-4437-8ced-ad99cebe6a48	35	PAYMENT	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	24cb650e-9ffe-43a0-b424-81b78de87d33	ledgerline.payments	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "6e065745-8af9-4437-8ced-ad99cebe6a48", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129585590, "recorded_at": 1798308129621742, "aggregate_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "aggregate_type": "PAYMENT", "correlation_id": "8bb818d9-cdcf-4f7d-a03b-d31fb54f03b6", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZING", "attempt_id": {"string": "4cc59667-4d33-49f3-82cd-8e484a0d3622"}, "payment_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798308129585590}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.58559+00	\N	0	\N
bc3e74b9-14ad-4f97-aa09-726953dbcab7	36	PAYMENT	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	fcbcc080-6c42-4602-ac74-ecaee15138c1	ledgerline.payments	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "bc3e74b9-14ad-4f97-aa09-726953dbcab7", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129635867, "recorded_at": 1798308129648309, "aggregate_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "aggregate_type": "PAYMENT", "correlation_id": "8bb818d9-cdcf-4f7d-a03b-d31fb54f03b6", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZED", "attempt_id": {"string": "4cc59667-4d33-49f3-82cd-8e484a0d3622"}, "payment_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798308129585590}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.635867+00	\N	0	\N
e7cc035b-e9a6-44f0-9ce4-84d92d4ba0be	45	PAYMENT	29dca33f-d018-4725-a9ed-f282c3b5a6be	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	3503c3b6-8c3e-4ade-9885-73cac8d0442c	ledgerline.payments	29dca33f-d018-4725-a9ed-f282c3b5a6be	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e7cc035b-e9a6-44f0-9ce4-84d92d4ba0be", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129959533, "recorded_at": 1798308129970398, "aggregate_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "aggregate_type": "PAYMENT", "correlation_id": "26c445c1-1ffa-471d-9d79-d67f9d710c8b", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798308129959533}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:09.959533+00	\N	0	\N
faf9f831-920f-4f93-955d-87cebc4830ed	37	PAYMENT	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	4	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	623e8fb7-02f3-4560-9582-2d8510c035f1	ledgerline.payments	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "faf9f831-920f-4f93-955d-87cebc4830ed", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129700381, "recorded_at": 1798308129711042, "aggregate_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "aggregate_type": "PAYMENT", "correlation_id": "b2bfba82-7626-4eb8-8ff4-85dd20a10ab4", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CANCELING", "attempt_id": {"string": "106d4fbd-a63a-4fd0-8d61-4f5bb4f0b60e"}, "payment_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798308129585590}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.700381+00	\N	0	\N
d07fa59c-6b0b-4678-b8e4-dfd5a93dbfbf	38	PAYMENT	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	5	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	f171003c-7573-4dcb-9a22-af907922d0f6	ledgerline.payments	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d07fa59c-6b0b-4678-b8e4-dfd5a93dbfbf", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129731142, "recorded_at": 1798308129738923, "aggregate_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "aggregate_type": "PAYMENT", "correlation_id": "b2bfba82-7626-4eb8-8ff4-85dd20a10ab4", "schema_version": 1, "aggregate_version": 5}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CANCELED", "attempt_id": {"string": "106d4fbd-a63a-4fd0-8d61-4f5bb4f0b60e"}, "payment_id": "8779f5fa-ad6e-47af-aa34-bc5a42e31c41", "from_status": {"string": "CANCELING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798308129585590}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.731142+00	\N	0	\N
e1f12ff1-9e4c-4500-ac30-928a39454893	39	PAYMENT	c632a88c-bc54-4fe0-97e3-08ff01b7b464	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	1e7769e7-7a8e-494f-a072-9217923bb4fb	ledgerline.payments	c632a88c-bc54-4fe0-97e3-08ff01b7b464	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e1f12ff1-9e4c-4500-ac30-928a39454893", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129782684, "recorded_at": 1798308129791192, "aggregate_id": "c632a88c-bc54-4fe0-97e3-08ff01b7b464", "aggregate_type": "PAYMENT", "correlation_id": "b6c240f5-1468-405b-b9b7-f6ee36b4c52c", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "c632a88c-bc54-4fe0-97e3-08ff01b7b464", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798308129782684}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:09.782684+00	\N	0	\N
05da5780-cc89-4cc8-afb7-007ad85f4f29	40	PAYMENT	c632a88c-bc54-4fe0-97e3-08ff01b7b464	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	6e8ed721-345e-46e3-b615-8c19f4b18ac5	ledgerline.payments	c632a88c-bc54-4fe0-97e3-08ff01b7b464	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "05da5780-cc89-4cc8-afb7-007ad85f4f29", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129782684, "recorded_at": 1798308129802510, "aggregate_id": "c632a88c-bc54-4fe0-97e3-08ff01b7b464", "aggregate_type": "PAYMENT", "correlation_id": "b6c240f5-1468-405b-b9b7-f6ee36b4c52c", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZING", "attempt_id": {"string": "75c623d4-a500-4269-b3ea-6d9fff16c761"}, "payment_id": "c632a88c-bc54-4fe0-97e3-08ff01b7b464", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798308129782684}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.782684+00	\N	0	\N
32449c56-8acd-49bd-aac6-d40bfb88813b	41	PAYMENT	c632a88c-bc54-4fe0-97e3-08ff01b7b464	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	960d78ba-cbd1-4262-ac01-058aac1cdaa5	ledgerline.payments	c632a88c-bc54-4fe0-97e3-08ff01b7b464	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "32449c56-8acd-49bd-aac6-d40bfb88813b", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129811986, "recorded_at": 1798308129821634, "aggregate_id": "c632a88c-bc54-4fe0-97e3-08ff01b7b464", "aggregate_type": "PAYMENT", "correlation_id": "b6c240f5-1468-405b-b9b7-f6ee36b4c52c", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZED", "attempt_id": {"string": "75c623d4-a500-4269-b3ea-6d9fff16c761"}, "payment_id": "c632a88c-bc54-4fe0-97e3-08ff01b7b464", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798308129782684}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.811986+00	\N	0	\N
b4292ec5-da92-4605-9f6c-64d75e18191d	42	PAYMENT	0d8be6bc-6172-414f-9060-edcb0686e8f5	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	b7d08497-876f-4363-a552-60e644075732	ledgerline.payments	0d8be6bc-6172-414f-9060-edcb0686e8f5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b4292ec5-da92-4605-9f6c-64d75e18191d", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129873061, "recorded_at": 1798308129881609, "aggregate_id": "0d8be6bc-6172-414f-9060-edcb0686e8f5", "aggregate_type": "PAYMENT", "correlation_id": "5617d828-f63b-40a4-ac59-93495c35c6cf", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "0d8be6bc-6172-414f-9060-edcb0686e8f5", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129873061}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:09.873061+00	\N	0	\N
1fa30b00-6a3b-4c8c-9c8f-f7f2d32df987	43	PAYMENT	0d8be6bc-6172-414f-9060-edcb0686e8f5	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	fd358b17-8953-475a-a744-f71b25695d03	ledgerline.payments	0d8be6bc-6172-414f-9060-edcb0686e8f5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "1fa30b00-6a3b-4c8c-9c8f-f7f2d32df987", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129873061, "recorded_at": 1798308129894204, "aggregate_id": "0d8be6bc-6172-414f-9060-edcb0686e8f5", "aggregate_type": "PAYMENT", "correlation_id": "5617d828-f63b-40a4-ac59-93495c35c6cf", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZING", "attempt_id": {"string": "2b903b0d-936f-4018-b502-14d47064b401"}, "payment_id": "0d8be6bc-6172-414f-9060-edcb0686e8f5", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129873061}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.873061+00	\N	0	\N
be3b4457-bcc0-4a44-b9b1-a0611a43ae73	44	PAYMENT	0d8be6bc-6172-414f-9060-edcb0686e8f5	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	1209d667-4f43-4173-81b0-95b177073cf0	ledgerline.payments	0d8be6bc-6172-414f-9060-edcb0686e8f5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_DECLINED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "be3b4457-bcc0-4a44-b9b1-a0611a43ae73", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129904241, "recorded_at": 1798308129913525, "aggregate_id": "0d8be6bc-6172-414f-9060-edcb0686e8f5", "aggregate_type": "PAYMENT", "correlation_id": "5617d828-f63b-40a4-ac59-93495c35c6cf", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "DECLINED", "attempt_id": {"string": "2b903b0d-936f-4018-b502-14d47064b401"}, "payment_id": "0d8be6bc-6172-414f-9060-edcb0686e8f5", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798308129873061}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-26 18:02:09.904241+00	\N	0	\N
e493f042-0b46-48c5-8ab6-78ef7a716d58	50	LEDGER_TRANSACTION	1ce02cef-a678-456b-8f56-2766abb4638d	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	1ce02cef-a678-456b-8f56-2766abb4638d	ledgerline.ledger.transactions	1ce02cef-a678-456b-8f56-2766abb4638d	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "d78ef250-a1d8-4072-a33c-bfa9cacdd809", "direction": "DEBIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 1000, "account_version": 10}, {"currency": "USD", "entry_id": "83db324a-bc3c-4d49-8de1-65441ab1bae5", "direction": "CREDIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 1000, "account_version": 15}], "envelope": {"event_id": "e493f042-0b46-48c5-8ab6-78ef7a716d58", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308130136504, "recorded_at": 1798308130148303, "aggregate_id": "1ce02cef-a678-456b-8f56-2766abb4638d", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "eb6ba72b-ea60-411b-9e6a-e5f3e946ed6e", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 19, "description": {"string": "Refund de74c3b5-5c11-4d94-924f-eeb67180baf6 of payment 29dca33f-d018-4725-a9ed-f282c3b5a6be"}, "effective_at": 1798308130136504, "transaction_id": "1ce02cef-a678-456b-8f56-2766abb4638d", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:10.128499+00	\N	0	\N
d8199c84-7b91-4c91-84cf-595316879b9c	51	PAYMENT	29dca33f-d018-4725-a9ed-f282c3b5a6be	4	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	021f8cdb-7ace-484c-8b4e-0627b44e1b4e	ledgerline.payments	29dca33f-d018-4725-a9ed-f282c3b5a6be	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "WALLET_REFUND_SUCCEEDED", "method": "WALLET", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 1000}, "currency": "USD", "envelope": {"event_id": "d8199c84-7b91-4c91-84cf-595316879b9c", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "RefundStatusChanged", "occurred_at": 1798308130128499, "recorded_at": 1798308130158501, "aggregate_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "aggregate_type": "PAYMENT", "correlation_id": "eb6ba72b-ea60-411b-9e6a-e5f3e946ed6e", "schema_version": 1, "aggregate_version": 4}, "fee_minor": {"long": 146}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "refund_id": "de74c3b5-5c11-4d94-924f-eeb67180baf6", "attempt_id": null, "payment_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 1000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798308130131452}, "external_reference": null, "payment_created_at": {"long": 1798308129959533}, "from_payment_status": "CAPTURED", "payment_amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "refund_transaction_id": {"string": "1ce02cef-a678-456b-8f56-2766abb4638d"}, "processor_integration_code": null}	2026-12-26 18:02:10.128499+00	\N	0	\N
c59da740-f258-45a4-9f52-b0ab2d4ad14f	46	PAYMENT	29dca33f-d018-4725-a9ed-f282c3b5a6be	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	43d8771b-1de1-4765-a021-a9ea051bbe43	ledgerline.payments	29dca33f-d018-4725-a9ed-f282c3b5a6be	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c59da740-f258-45a4-9f52-b0ab2d4ad14f", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308129959533, "recorded_at": 1798308129999777, "aggregate_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "aggregate_type": "PAYMENT", "correlation_id": "26c445c1-1ffa-471d-9d79-d67f9d710c8b", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798308129959533}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:09.959533+00	\N	0	\N
f54c6ce3-9996-4c91-b47a-08c871d1006c	47	LEDGER_TRANSACTION	58a703c0-16b6-48c8-94a4-589409da4de1	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	58a703c0-16b6-48c8-94a4-589409da4de1	ledgerline.ledger.transactions	58a703c0-16b6-48c8-94a4-589409da4de1	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "b9fc6208-dfe8-477e-95f2-d3725dcdd751", "direction": "DEBIT", "account_id": "487320bb-f919-4dd2-84f8-cd170ce2de37", "amount_minor": 4000, "account_version": 14}, {"currency": "USD", "entry_id": "7ce1c3a6-a1e4-47e6-8ccf-9d2f88813bee", "direction": "CREDIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 4000, "account_version": 8}], "envelope": {"event_id": "f54c6ce3-9996-4c91-b47a-08c871d1006c", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308130017962, "recorded_at": 1798308130039851, "aggregate_id": "58a703c0-16b6-48c8-94a4-589409da4de1", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "26c445c1-1ffa-471d-9d79-d67f9d710c8b", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 17, "description": {"string": "Capture of hold 5724645b-1888-4ce0-8d50-cb244c263615"}, "effective_at": 1798308130017962, "transaction_id": "58a703c0-16b6-48c8-94a4-589409da4de1", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:10.007321+00	\N	0	\N
11310a1e-a8d7-45d0-9f6b-14f0c168ab15	48	LEDGER_TRANSACTION	14c62353-7da5-4c76-b5cf-2c4cbea060aa	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	14c62353-7da5-4c76-b5cf-2c4cbea060aa	ledgerline.ledger.transactions	14c62353-7da5-4c76-b5cf-2c4cbea060aa	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "56d2cc78-2f33-4635-b758-d22069040665", "direction": "DEBIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 146, "account_version": 9}, {"currency": "USD", "entry_id": "17b5e721-f320-4593-bf00-4d2370964bcb", "direction": "CREDIT", "account_id": "f80e604b-25d1-4c64-9e30-7820fb794874", "amount_minor": 146, "account_version": 4}], "envelope": {"event_id": "11310a1e-a8d7-45d0-9f6b-14f0c168ab15", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308130010945, "recorded_at": 1798308130063059, "aggregate_id": "14c62353-7da5-4c76-b5cf-2c4cbea060aa", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "26c445c1-1ffa-471d-9d79-d67f9d710c8b", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 18, "description": {"string": "Fee of hold capture 5724645b-1888-4ce0-8d50-cb244c263615"}, "effective_at": 1798308130010945, "transaction_id": "14c62353-7da5-4c76-b5cf-2c4cbea060aa", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:10.007321+00	\N	0	\N
c7dc8857-063d-4755-959e-561318289582	49	PAYMENT	29dca33f-d018-4725-a9ed-f282c3b5a6be	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	a84050d6-af29-47aa-a40c-490506a89e10	ledgerline.payments	29dca33f-d018-4725-a9ed-f282c3b5a6be	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_CAPTURED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c7dc8857-063d-4755-959e-561318289582", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308130007321, "recorded_at": 1798308130070996, "aggregate_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "aggregate_type": "PAYMENT", "correlation_id": "26c445c1-1ffa-471d-9d79-d67f9d710c8b", "schema_version": 1, "aggregate_version": 3}, "fee_minor": {"long": 146}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CAPTURED", "attempt_id": null, "payment_id": "29dca33f-d018-4725-a9ed-f282c3b5a6be", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798308129959533}, "captured_amount_minor": {"long": 4000}, "processor_integration_code": null}	2026-12-26 18:02:10.007321+00	\N	0	\N
d7e02f97-beef-4205-bb80-fa3b242cf541	52	PAYMENT	f0ce21e8-1ec4-489f-82e0-730a3aee3877	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	cd81130a-13c8-4716-9171-9f8153e9cf85	ledgerline.payments	f0ce21e8-1ec4-489f-82e0-730a3aee3877	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d7e02f97-beef-4205-bb80-fa3b242cf541", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308130202296, "recorded_at": 1798308130213114, "aggregate_id": "f0ce21e8-1ec4-489f-82e0-730a3aee3877", "aggregate_type": "PAYMENT", "correlation_id": "17d9064e-29d8-4b4e-b874-9f542f3dcc2e", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "f0ce21e8-1ec4-489f-82e0-730a3aee3877", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798308130202296}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:10.202296+00	\N	0	\N
60b32d05-f5d2-4430-b28b-96c4e40089ee	53	PAYMENT	f0ce21e8-1ec4-489f-82e0-730a3aee3877	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	2ede0bca-eb98-47c8-8690-39fb28262b56	ledgerline.payments	f0ce21e8-1ec4-489f-82e0-730a3aee3877	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "60b32d05-f5d2-4430-b28b-96c4e40089ee", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308130202296, "recorded_at": 1798308130239643, "aggregate_id": "f0ce21e8-1ec4-489f-82e0-730a3aee3877", "aggregate_type": "PAYMENT", "correlation_id": "17d9064e-29d8-4b4e-b874-9f542f3dcc2e", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "f0ce21e8-1ec4-489f-82e0-730a3aee3877", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798308130202296}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:10.202296+00	\N	0	\N
319ff84b-2d68-4d1f-85cf-c94074604ef2	54	PAYMENT	8f660ecb-c468-4511-abed-a16c053107fc	1	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	741dc4ba-ce2f-4761-9b1a-c8ae0cec3fd2	ledgerline.payments	8f660ecb-c468-4511-abed-a16c053107fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "319ff84b-2d68-4d1f-85cf-c94074604ef2", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308130280692, "recorded_at": 1798308130289249, "aggregate_id": "8f660ecb-c468-4511-abed-a16c053107fc", "aggregate_type": "PAYMENT", "correlation_id": "aadc0d11-e0f5-433b-9442-5f19d9b232e5", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CREATED", "attempt_id": null, "payment_id": "8f660ecb-c468-4511-abed-a16c053107fc", "from_status": null, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798308130280692}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:10.280692+00	\N	0	\N
0d35a249-e1c8-4ce4-8753-5be60dc1cc13	55	PAYMENT	8f660ecb-c468-4511-abed-a16c053107fc	2	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	813b6d02-1a43-40fc-aed3-32c5bf830644	ledgerline.payments	8f660ecb-c468-4511-abed-a16c053107fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "0d35a249-e1c8-4ce4-8753-5be60dc1cc13", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308130280692, "recorded_at": 1798308130311375, "aggregate_id": "8f660ecb-c468-4511-abed-a16c053107fc", "aggregate_type": "PAYMENT", "correlation_id": "aadc0d11-e0f5-433b-9442-5f19d9b232e5", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "8f660ecb-c468-4511-abed-a16c053107fc", "from_status": {"string": "CREATED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798308130280692}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:10.280692+00	\N	0	\N
d28f44fa-aede-4724-b689-47b76901bd64	57	LEDGER_TRANSACTION	81a59666-2d29-4d91-aa78-ea6105c5a04e	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	81a59666-2d29-4d91-aa78-ea6105c5a04e	ledgerline.ledger.transactions	81a59666-2d29-4d91-aa78-ea6105c5a04e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "SETTLEMENT", "reason": null, "entries": [{"currency": "USD", "entry_id": "49282b9f-cee5-4270-9a23-9f6de1b76b11", "direction": "CREDIT", "account_id": "44005a59-49ff-485d-aa11-b830fd5e4298", "amount_minor": 10500, "account_version": 6}, {"currency": "USD", "entry_id": "8001c27c-1d87-48dd-bff0-b23fd69bc8be", "direction": "DEBIT", "account_id": "dcf9a247-8e9b-4237-afeb-e4ec6d4ae37a", "amount_minor": 10238, "account_version": 1}, {"currency": "USD", "entry_id": "3f84255e-da60-4d85-8613-ea78125a7385", "direction": "DEBIT", "account_id": "b7b7e448-aca6-4854-b0d4-720f73537627", "amount_minor": 262, "account_version": 1}], "envelope": {"event_id": "d28f44fa-aede-4724-b689-47b76901bd64", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308132698396, "recorded_at": 1798308132715642, "aggregate_id": "81a59666-2d29-4d91-aa78-ea6105c5a04e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "c01b3a85-23d2-41f7-9996-01a5648cdccb", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 22, "description": {"string": "Settlement SIM-A USD 2026-12-28"}, "effective_at": 1798308132698396, "transaction_id": "81a59666-2d29-4d91-aa78-ea6105c5a04e", "external_reference": {"string": "settlement:039ca82a-3366-42f2-9a48-9adc143b6c03"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:12.672083+00	\N	0	\N
6faf6b37-4b8a-4ee0-abe0-550b7d01406f	58	SETTLEMENT_BATCH	039ca82a-3366-42f2-9a48-9adc143b6c03	1	71d6d694-7a4a-445b-8ab9-41339539613c	settlement_batches	039ca82a-3366-42f2-9a48-9adc143b6c03	ledgerline.settlement	039ca82a-3366-42f2-9a48-9adc143b6c03	SettlementBatchClosed	com.ledgerline.events.v1.SettlementBatchClosed	{"batch_id": "039ca82a-3366-42f2-9a48-9adc143b6c03", "currency": "USD", "envelope": {"event_id": "6faf6b37-4b8a-4ee0-abe0-550b7d01406f", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "SettlementBatchClosed", "occurred_at": 1798308132698396, "recorded_at": 1798308132731739, "aggregate_id": "039ca82a-3366-42f2-9a48-9adc143b6c03", "aggregate_type": "SETTLEMENT_BATCH", "correlation_id": "41f74f55-7b2b-4478-a5c0-22910b05ea0a", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798308132698396, "closed_by": "00000000-0000-0000-0000-000000000000", "fee_minor": 262, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "net_minor": 10238, "item_count": 5, "gross_minor": 10500, "processor_id": "8cd26136-8838-4652-9ece-e90bcbd11988", "late_item_count": 0, "settlement_date": 20815, "integration_code": "SIM-A", "settlement_transaction_id": {"string": "81a59666-2d29-4d91-aa78-ea6105c5a04e"}}	2026-12-26 18:02:12.672083+00	\N	0	\N
1173bb4e-dfc9-4c0d-9c74-063ddc47fb39	56	PAYMENT	8f660ecb-c468-4511-abed-a16c053107fc	3	71d6d694-7a4a-445b-8ab9-41339539613c	payment_events	d40b30be-611f-412d-994e-b21959a19ab0	ledgerline.payments	8f660ecb-c468-4511-abed-a16c053107fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_RELEASED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "1173bb4e-dfc9-4c0d-9c74-063ddc47fb39", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PaymentStatusChanged", "occurred_at": 1798308130355555, "recorded_at": 1798308130371742, "aggregate_id": "8f660ecb-c468-4511-abed-a16c053107fc", "aggregate_type": "PAYMENT", "correlation_id": "3093034f-798f-413e-890a-36a2c3882b9e", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "principal": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "to_status": "CANCELED", "attempt_id": null, "payment_id": "8f660ecb-c468-4511-abed-a16c053107fc", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798308130280692}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-26 18:02:10.355555+00	\N	0	\N
e1d77896-605a-4dc2-be4d-f1128586f5cf	59	LEDGER_TRANSACTION	1a88ad96-7c2f-403c-9f16-e43244022eb9	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	1a88ad96-7c2f-403c-9f16-e43244022eb9	ledgerline.ledger.transactions	1a88ad96-7c2f-403c-9f16-e43244022eb9	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT", "reason": null, "entries": [{"currency": "USD", "entry_id": "c9e5cc71-8d14-4c31-bc8f-3f7d9cb7c069", "direction": "DEBIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 12814, "account_version": 14}, {"currency": "USD", "entry_id": "9326810d-4840-43b9-8b8c-66739523a7a9", "direction": "CREDIT", "account_id": "aa5b2823-8e76-4d85-a459-01498a703e3e", "amount_minor": 12814, "account_version": 1}], "envelope": {"event_id": "e1d77896-605a-4dc2-be4d-f1128586f5cf", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308132887716, "recorded_at": 1798308132902248, "aggregate_id": "1a88ad96-7c2f-403c-9f16-e43244022eb9", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "2cc31ecc-908a-40e9-9020-c9b29fa6e320", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 23, "description": {"string": "Payout to merchant M1 for 2026-12-28"}, "effective_at": 1798308132887716, "transaction_id": "1a88ad96-7c2f-403c-9f16-e43244022eb9", "external_reference": {"string": "payout:7a88b6af-f623-4010-9d39-114bb170b60d"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:12.844571+00	\N	0	\N
0418406f-96de-4448-83a1-7422e0eb6162	60	PAYOUT	7a88b6af-f623-4010-9d39-114bb170b60d	1	71d6d694-7a4a-445b-8ab9-41339539613c	payout_events	794f6934-6095-48bc-8769-f74cc2bda05c	ledgerline.payouts	7a88b6af-f623-4010-9d39-114bb170b60d	PayoutCreated	com.ledgerline.events.v1.PayoutCreated	{"currency": "USD", "envelope": {"event_id": "0418406f-96de-4448-83a1-7422e0eb6162", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PayoutCreated", "occurred_at": 1798308132887716, "recorded_at": 1798308132952146, "aggregate_id": "7a88b6af-f623-4010-9d39-114bb170b60d", "aggregate_type": "PAYOUT", "correlation_id": "6766531b-2fb8-4775-a8e6-2a7a08b0cf0a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "payout_id": "7a88b6af-f623-4010-9d39-114bb170b60d", "item_count": 8, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "payout_date": 20815, "amount_minor": 12814, "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "1a88ad96-7c2f-403c-9f16-e43244022eb9"}	2026-12-26 18:02:12.844571+00	\N	0	\N
1891f375-ca39-4f21-92fd-838226dbe028	61	PAYOUT	7a88b6af-f623-4010-9d39-114bb170b60d	2	71d6d694-7a4a-445b-8ab9-41339539613c	payout_events	58aea3c8-2322-4d88-81b7-d6450edd88ce	ledgerline.payouts	7a88b6af-f623-4010-9d39-114bb170b60d	PayoutSubmitted	com.ledgerline.events.v1.PayoutSubmitted	{"currency": "USD", "envelope": {"event_id": "1891f375-ca39-4f21-92fd-838226dbe028", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PayoutSubmitted", "occurred_at": 1798308132996771, "recorded_at": 1798308133011869, "aggregate_id": "7a88b6af-f623-4010-9d39-114bb170b60d", "aggregate_type": "PAYOUT", "correlation_id": "6c49be01-bf0d-4512-9de7-09791207aa34", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "payout_id": "7a88b6af-f623-4010-9d39-114bb170b60d", "item_count": 8, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "payout_date": 20815, "amount_minor": 12814, "submitted_at": 1798308132996771, "payout_file_id": "20f393d2-54ee-3c9a-839b-2119e2872c8a", "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "1a88ad96-7c2f-403c-9f16-e43244022eb9"}	2026-12-26 18:02:12.979926+00	\N	0	\N
945d33d6-ed87-4c8a-98a9-a9756a9daad9	62	LEDGER_TRANSACTION	f85c03e9-c032-4255-a369-4189ff951c2c	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	f85c03e9-c032-4255-a369-4189ff951c2c	ledgerline.ledger.transactions	f85c03e9-c032-4255-a369-4189ff951c2c	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT_REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "3a0e5de6-c55b-4ddc-8872-2138aedafb73", "direction": "CREDIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 12814, "account_version": 15}, {"currency": "USD", "entry_id": "60900fef-cc96-4205-980e-9b36e2bbf585", "direction": "DEBIT", "account_id": "aa5b2823-8e76-4d85-a459-01498a703e3e", "amount_minor": 12814, "account_version": 2}], "envelope": {"event_id": "945d33d6-ed87-4c8a-98a9-a9756a9daad9", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308133081129, "recorded_at": 1798308133095038, "aggregate_id": "f85c03e9-c032-4255-a369-4189ff951c2c", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "59715bf0-4544-48d5-80a8-7cb90cc5ba06", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "2fc5a1bf-b4a6-4c78-9534-0718639fca10", "booking_seq": 24, "description": {"string": "Payout 7a88b6af-f623-4010-9d39-114bb170b60d returned"}, "effective_at": 1798308133081129, "transaction_id": "f85c03e9-c032-4255-a369-4189ff951c2c", "external_reference": {"string": "payout:7a88b6af-f623-4010-9d39-114bb170b60d"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:13.075379+00	\N	0	\N
8a647747-0840-4f7a-a8b3-5e728b21ffcf	64	LEDGER_TRANSACTION	162ede20-6651-46d4-a3cb-235f91e5ebcf	1	71d6d694-7a4a-445b-8ab9-41339539613c	ledger_transactions	162ede20-6651-46d4-a3cb-235f91e5ebcf	ledgerline.ledger.transactions	162ede20-6651-46d4-a3cb-235f91e5ebcf	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT", "reason": null, "entries": [{"currency": "USD", "entry_id": "ced6b24e-a094-40b4-aab4-f3ba57bf908c", "direction": "DEBIT", "account_id": "c8f73f24-9120-4d6e-984a-e21511920535", "amount_minor": 12814, "account_version": 16}, {"currency": "USD", "entry_id": "0d375de6-49e9-4e79-8a4b-9a48b3b5f6d2", "direction": "CREDIT", "account_id": "aa5b2823-8e76-4d85-a459-01498a703e3e", "amount_minor": 12814, "account_version": 3}], "envelope": {"event_id": "8a647747-0840-4f7a-a8b3-5e728b21ffcf", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "LedgerTransactionPosted", "occurred_at": 1798308133149384, "recorded_at": 1798308133163790, "aggregate_id": "162ede20-6651-46d4-a3cb-235f91e5ebcf", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "3cb207c0-f78c-4bff-a8cd-4c8bad35eb8b", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 25, "description": {"string": "Payout to merchant M1 for 2026-12-29"}, "effective_at": 1798308133149384, "transaction_id": "162ede20-6651-46d4-a3cb-235f91e5ebcf", "external_reference": {"string": "payout:01ed93c1-6cfe-4db9-affd-5d9e8d4407d6"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-26 18:02:13.134249+00	\N	0	\N
27b23ee0-ba00-4147-8c2c-3ff03f6bfe9e	65	PAYOUT	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	1	71d6d694-7a4a-445b-8ab9-41339539613c	payout_events	9441ef67-14d6-496a-a902-260be6dc6277	ledgerline.payouts	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	PayoutCreated	com.ledgerline.events.v1.PayoutCreated	{"currency": "USD", "envelope": {"event_id": "27b23ee0-ba00-4147-8c2c-3ff03f6bfe9e", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PayoutCreated", "occurred_at": 1798308133149384, "recorded_at": 1798308133188015, "aggregate_id": "01ed93c1-6cfe-4db9-affd-5d9e8d4407d6", "aggregate_type": "PAYOUT", "correlation_id": "431caeba-5187-4570-833e-bf110dee3f45", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "payout_id": "01ed93c1-6cfe-4db9-affd-5d9e8d4407d6", "item_count": 8, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "payout_date": 20816, "amount_minor": 12814, "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "162ede20-6651-46d4-a3cb-235f91e5ebcf"}	2026-12-26 18:02:13.134249+00	\N	0	\N
3d9e847d-ad00-4d7a-a481-d8974f708aa0	66	PAYOUT	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	2	71d6d694-7a4a-445b-8ab9-41339539613c	payout_events	c8122ddd-a42a-43c5-b4d4-e0799b033913	ledgerline.payouts	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	PayoutSubmitted	com.ledgerline.events.v1.PayoutSubmitted	{"currency": "USD", "envelope": {"event_id": "3d9e847d-ad00-4d7a-a481-d8974f708aa0", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PayoutSubmitted", "occurred_at": 1798308133199997, "recorded_at": 1798308133206181, "aggregate_id": "01ed93c1-6cfe-4db9-affd-5d9e8d4407d6", "aggregate_type": "PAYOUT", "correlation_id": "d22bd02e-1220-4144-8060-c5ff4ff71ec1", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "payout_id": "01ed93c1-6cfe-4db9-affd-5d9e8d4407d6", "item_count": 8, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "payout_date": 20816, "amount_minor": 12814, "submitted_at": 1798308133199997, "payout_file_id": "1c566fd2-b4a9-3dff-8870-18603723af21", "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "162ede20-6651-46d4-a3cb-235f91e5ebcf"}	2026-12-26 18:02:13.196276+00	\N	0	\N
450d180a-3e55-4c8f-b1b2-b1e67d410409	67	PAYOUT	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	3	71d6d694-7a4a-445b-8ab9-41339539613c	payout_events	62711b9b-a057-404d-85f1-be27450e2484	ledgerline.payouts	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	PayoutPaid	com.ledgerline.events.v1.PayoutPaid	{"paid_at": 1798308133238387, "currency": "USD", "envelope": {"event_id": "450d180a-3e55-4c8f-b1b2-b1e67d410409", "producer": "ledger-service", "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "event_type": "PayoutPaid", "occurred_at": 1798308133238387, "recorded_at": 1798308133245710, "aggregate_id": "01ed93c1-6cfe-4db9-affd-5d9e8d4407d6", "aggregate_type": "PAYOUT", "correlation_id": "557febb7-be4a-4c21-a049-1a54d5b5d8a0", "schema_version": 1, "aggregate_version": 3}, "ledger_id": "71d6d694-7a4a-445b-8ab9-41339539613c", "payout_id": "01ed93c1-6cfe-4db9-affd-5d9e8d4407d6", "item_count": 8, "merchant_id": "d912cf2c-49ae-4ac7-a1bb-e5910b2984a3", "payout_date": 20816, "amount_minor": 12814, "payout_file_id": "1c566fd2-b4a9-3dff-8870-18603723af21", "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "162ede20-6651-46d4-a3cb-235f91e5ebcf"}	2026-12-26 18:02:13.237513+00	\N	0	\N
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
0edf3035-7df4-42e1-8870-833954d04c9e	16839288-c683-4072-87d2-1f6dbdf714b8	8cd26136-8838-4652-9ece-e90bcbd11988	AUTHORIZE	SEND	pay_16839288-c683-4072-87d2-1f6dbdf714b8_authorize_1	1	10000	2026-12-26 18:02:08.527504+00	2026-12-26 18:02:08.6549+00	SUCCEEDED	\N	CALLBACK	0	2026-12-26 18:02:08.437348+00	\N
ab472f0c-dd60-466c-82ee-9dd3cf708b39	16839288-c683-4072-87d2-1f6dbdf714b8	8cd26136-8838-4652-9ece-e90bcbd11988	CAPTURE	SEND	pay_16839288-c683-4072-87d2-1f6dbdf714b8_capture_1	2	10000	2026-12-26 18:02:08.703313+00	2026-12-26 18:02:08.7292+00	SUCCEEDED	200	\N	4	2026-12-26 18:02:08.694081+00	\N
82c8240d-6349-423c-b943-cbb26d67ff26	16839288-c683-4072-87d2-1f6dbdf714b8	8cd26136-8838-4652-9ece-e90bcbd11988	REFUND	SEND	pay_16839288-c683-4072-87d2-1f6dbdf714b8_refund_0b8db68b-75bc-4418-ba95-4948831d99cb_1	3	3000	2026-12-26 18:02:08.86613+00	2026-12-26 18:02:08.92607+00	SUCCEEDED	200	\N	7	2026-12-26 18:02:08.856165+00	0b8db68b-75bc-4418-ba95-4948831d99cb
71d3009c-afcf-4210-83fd-0a6f9c6e4131	fbf9c201-5650-4d78-be48-3333a983bf02	8cd26136-8838-4652-9ece-e90bcbd11988	AUTHORIZE	SEND	pay_fbf9c201-5650-4d78-be48-3333a983bf02_authorize_1	1	2000	2026-12-26 18:02:09.051632+00	2026-12-26 18:02:09.076338+00	SUCCEEDED	200	\N	3	2026-12-26 18:02:09.024953+00	\N
421f60fc-a055-4a96-bef6-f53adf09e702	fbf9c201-5650-4d78-be48-3333a983bf02	8cd26136-8838-4652-9ece-e90bcbd11988	CAPTURE	SEND	pay_fbf9c201-5650-4d78-be48-3333a983bf02_capture_1	2	2000	2026-12-26 18:02:09.107694+00	2026-12-26 18:02:09.130579+00	SUCCEEDED	200	\N	4	2026-12-26 18:02:09.096787+00	\N
bbc26d71-cb4c-422e-bc0a-f705d4dae357	fbf9c201-5650-4d78-be48-3333a983bf02	8cd26136-8838-4652-9ece-e90bcbd11988	REFUND	SEND	pay_fbf9c201-5650-4d78-be48-3333a983bf02_refund_c71a154e-24bc-4a9c-8e97-db3633110c46_1	3	2000	2026-12-26 18:02:09.237737+00	2026-12-26 18:02:09.264085+00	SUCCEEDED	200	\N	2	2026-12-26 18:02:09.233851+00	c71a154e-24bc-4a9c-8e97-db3633110c46
dd51cd45-5c02-4df5-94e6-19d7fd613f83	84f08cf5-946d-44c7-94f3-88cf40dade20	8cd26136-8838-4652-9ece-e90bcbd11988	AUTHORIZE	SEND	pay_84f08cf5-946d-44c7-94f3-88cf40dade20_authorize_1	1	5000	2026-12-26 18:02:09.358964+00	2026-12-26 18:02:09.379834+00	SUCCEEDED	200	\N	2	2026-12-26 18:02:09.339759+00	\N
87c6bcfa-7ab1-4a13-bad4-43bfabcb4048	84f08cf5-946d-44c7-94f3-88cf40dade20	8cd26136-8838-4652-9ece-e90bcbd11988	CAPTURE	SEND	pay_84f08cf5-946d-44c7-94f3-88cf40dade20_capture_1	2	3500	2026-12-26 18:02:09.460521+00	2026-12-26 18:02:09.485037+00	SUCCEEDED	200	\N	3	2026-12-26 18:02:09.449156+00	\N
4cc59667-4d33-49f3-82cd-8e484a0d3622	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	8cd26136-8838-4652-9ece-e90bcbd11988	AUTHORIZE	SEND	pay_8779f5fa-ad6e-47af-aa34-bc5a42e31c41_authorize_1	1	1500	2026-12-26 18:02:09.616349+00	2026-12-26 18:02:09.63914+00	SUCCEEDED	200	\N	2	2026-12-26 18:02:09.58559+00	\N
106d4fbd-a63a-4fd0-8d61-4f5bb4f0b60e	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	8cd26136-8838-4652-9ece-e90bcbd11988	CANCEL	SEND	pay_8779f5fa-ad6e-47af-aa34-bc5a42e31c41_cancel_1	2	\N	2026-12-26 18:02:09.707156+00	2026-12-26 18:02:09.73347+00	SUCCEEDED	200	\N	2	2026-12-26 18:02:09.700381+00	\N
75c623d4-a500-4269-b3ea-6d9fff16c761	c632a88c-bc54-4fe0-97e3-08ff01b7b464	8cd26136-8838-4652-9ece-e90bcbd11988	AUTHORIZE	SEND	pay_c632a88c-bc54-4fe0-97e3-08ff01b7b464_authorize_1	1	6000	2026-12-26 18:02:09.798657+00	2026-12-26 18:02:09.81457+00	SUCCEEDED	200	\N	2	2026-12-26 18:02:09.782684+00	\N
2b903b0d-936f-4018-b502-14d47064b401	0d8be6bc-6172-414f-9060-edcb0686e8f5	8cd26136-8838-4652-9ece-e90bcbd11988	AUTHORIZE	SEND	pay_0d8be6bc-6172-414f-9060-edcb0686e8f5_authorize_1	1	2000	2026-12-26 18:02:09.88965+00	2026-12-26 18:02:09.906658+00	DECLINED	200	\N	2	2026-12-26 18:02:09.873061+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
59612e85-5229-41b7-a5e5-40fe076a6c9d	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:08.437348+00
de7063eb-ecc4-4f72-8457-06cee3b3aa91	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	0edf3035-7df4-42e1-8870-833954d04c9e	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:08.437348+00
746d6d96-a9e6-4c01-a3ff-947765c046b2	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	0edf3035-7df4-42e1-8870-833954d04c9e	00000000-0000-0000-0000-000000000000	2026-12-26 18:02:08.633692+00
9c3cb899-3f58-4338-a43f-da786a8c0949	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	ab472f0c-dd60-466c-82ee-9dd3cf708b39	00000000-0000-0000-0000-000000000000	2026-12-26 18:02:08.694081+00
ac873c5e-769c-4546-8b82-d3b3fdd5613f	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	ab472f0c-dd60-466c-82ee-9dd3cf708b39	00000000-0000-0000-0000-000000000000	2026-12-26 18:02:08.724529+00
580bfeee-3c3d-4957-b04f-ef0ac41b2fe3	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	6	CAPTURED	CAPTURED	REFUND_SENT	82c8240d-6349-423c-b943-cbb26d67ff26	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:08.856165+00
32d62cf0-41aa-4ea9-8068-6ba288e1df83	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	82c8240d-6349-423c-b943-cbb26d67ff26	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:08.919155+00
b14f0f5d-da8e-43cc-8ad8-2b62c32ed8f1	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.024953+00
654d8a13-78ac-43c8-b7c5-1d3869e18e83	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	71d3009c-afcf-4210-83fd-0a6f9c6e4131	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.024953+00
91a5a853-f3de-442a-aa1a-0bd7dcef3a2f	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	71d3009c-afcf-4210-83fd-0a6f9c6e4131	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.071661+00
3469dcec-9869-47f2-875c-6ebeeda46398	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	421f60fc-a055-4a96-bef6-f53adf09e702	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.096787+00
de88d0ac-d944-42ef-bc0c-28cc222212c6	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	421f60fc-a055-4a96-bef6-f53adf09e702	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.127284+00
673bb29d-8459-4c53-b0c6-3ed4bdba254a	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	6	CAPTURED	CAPTURED	REFUND_SENT	bbc26d71-cb4c-422e-bc0a-f705d4dae357	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.233851+00
c0778aff-ab11-4777-9361-9cd745e698b1	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	bbc26d71-cb4c-422e-bc0a-f705d4dae357	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.259564+00
f07f41f8-7a4f-4963-a796-232f16930113	84f08cf5-946d-44c7-94f3-88cf40dade20	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.339759+00
8730efcb-65d4-4128-81c8-4457b43f9532	84f08cf5-946d-44c7-94f3-88cf40dade20	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	dd51cd45-5c02-4df5-94e6-19d7fd613f83	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.339759+00
35b89725-9b05-487b-a59e-364f3fdb2141	84f08cf5-946d-44c7-94f3-88cf40dade20	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	dd51cd45-5c02-4df5-94e6-19d7fd613f83	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.376345+00
adfcd5f5-4884-4de7-bd3d-ca22e158fdc5	84f08cf5-946d-44c7-94f3-88cf40dade20	71d6d694-7a4a-445b-8ab9-41339539613c	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	87c6bcfa-7ab1-4a13-bad4-43bfabcb4048	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.449156+00
482193fa-4204-4e1b-bbf2-6784667746f6	84f08cf5-946d-44c7-94f3-88cf40dade20	71d6d694-7a4a-445b-8ab9-41339539613c	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	87c6bcfa-7ab1-4a13-bad4-43bfabcb4048	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.481992+00
31f0848f-ca25-45aa-bf36-4b913397f491	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.58559+00
24cb650e-9ffe-43a0-b424-81b78de87d33	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	4cc59667-4d33-49f3-82cd-8e484a0d3622	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.58559+00
fcbcc080-6c42-4602-ac74-ecaee15138c1	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	4cc59667-4d33-49f3-82cd-8e484a0d3622	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.635867+00
623e8fb7-02f3-4560-9582-2d8510c035f1	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	71d6d694-7a4a-445b-8ab9-41339539613c	4	AUTHORIZED	CANCELING	CANCEL_SENT	106d4fbd-a63a-4fd0-8d61-4f5bb4f0b60e	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.700381+00
f171003c-7573-4dcb-9a22-af907922d0f6	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	71d6d694-7a4a-445b-8ab9-41339539613c	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	106d4fbd-a63a-4fd0-8d61-4f5bb4f0b60e	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.731142+00
1e7769e7-7a8e-494f-a072-9217923bb4fb	c632a88c-bc54-4fe0-97e3-08ff01b7b464	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.782684+00
6e8ed721-345e-46e3-b615-8c19f4b18ac5	c632a88c-bc54-4fe0-97e3-08ff01b7b464	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	75c623d4-a500-4269-b3ea-6d9fff16c761	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.782684+00
960d78ba-cbd1-4262-ac01-058aac1cdaa5	c632a88c-bc54-4fe0-97e3-08ff01b7b464	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	75c623d4-a500-4269-b3ea-6d9fff16c761	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.811986+00
b7d08497-876f-4363-a552-60e644075732	0d8be6bc-6172-414f-9060-edcb0686e8f5	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.873061+00
fd358b17-8953-475a-a744-f71b25695d03	0d8be6bc-6172-414f-9060-edcb0686e8f5	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	2b903b0d-936f-4018-b502-14d47064b401	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.873061+00
1209d667-4f43-4173-81b0-95b177073cf0	0d8be6bc-6172-414f-9060-edcb0686e8f5	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	2b903b0d-936f-4018-b502-14d47064b401	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.904241+00
3503c3b6-8c3e-4ade-9885-73cac8d0442c	29dca33f-d018-4725-a9ed-f282c3b5a6be	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.959533+00
43d8771b-1de1-4765-a021-a9ea051bbe43	29dca33f-d018-4725-a9ed-f282c3b5a6be	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.959533+00
a84050d6-af29-47aa-a40c-490506a89e10	29dca33f-d018-4725-a9ed-f282c3b5a6be	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.007321+00
021f8cdb-7ace-484c-8b4e-0627b44e1b4e	29dca33f-d018-4725-a9ed-f282c3b5a6be	71d6d694-7a4a-445b-8ab9-41339539613c	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.128499+00
cd81130a-13c8-4716-9171-9f8153e9cf85	f0ce21e8-1ec4-489f-82e0-730a3aee3877	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.202296+00
2ede0bca-eb98-47c8-8690-39fb28262b56	f0ce21e8-1ec4-489f-82e0-730a3aee3877	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.202296+00
741dc4ba-ce2f-4761-9b1a-c8ae0cec3fd2	8f660ecb-c468-4511-abed-a16c053107fc	71d6d694-7a4a-445b-8ab9-41339539613c	1	\N	CREATED	CREATED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.280692+00
813b6d02-1a43-40fc-aed3-32c5bf830644	8f660ecb-c468-4511-abed-a16c053107fc	71d6d694-7a4a-445b-8ab9-41339539613c	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.280692+00
d40b30be-611f-412d-994e-b21959a19ab0	8f660ecb-c468-4511-abed-a16c053107fc	71d6d694-7a4a-445b-8ab9-41339539613c	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.355555+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
2fc5a1bf-b4a6-4c78-9534-0718639fca10	9f29fa2a-c920-4964-a580-5f7c3439c737	CREATE_PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	\\x4e6389a8466c6ce660acbacc9a8942ddf2af5342b653176432fc6f978c30d9f9	2026-12-26 18:02:08.437348+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	6a13c44f-2cef-4c28-b537-7733175235bd	REFUND_PAYMENT	16839288-c683-4072-87d2-1f6dbdf714b8	\\xbab5b6d7697d860ee1e4bc4ba46ff513b0b6a86b8826e612f4ec49388c78936e	2026-12-26 18:02:08.856165+00	0b8db68b-75bc-4418-ba95-4948831d99cb
2fc5a1bf-b4a6-4c78-9534-0718639fca10	e500a13d-fb1f-479b-9577-44a0e768a4fa	CREATE_PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	\\x95f2068d7884fd8205a6e7c15e32246cfd1cd9ab2ffe90f134f5c2f2117338e9	2026-12-26 18:02:09.024953+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	9ca840c7-4b1b-41fb-af7b-dd31be3c9923	REFUND_PAYMENT	fbf9c201-5650-4d78-be48-3333a983bf02	\\x59f14e1e287c20dc8f23eebf32957651ac8508e552a4329ca84d1f93986ab39b	2026-12-26 18:02:09.233851+00	c71a154e-24bc-4a9c-8e97-db3633110c46
2fc5a1bf-b4a6-4c78-9534-0718639fca10	d22e9199-cde7-4de3-8122-6f0e98a79178	CREATE_PAYMENT	84f08cf5-946d-44c7-94f3-88cf40dade20	\\x61fa4b2774210946161a659d16d204e966864fd0f28b145bf706dde4b72cc4c0	2026-12-26 18:02:09.339759+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	b765cb0c-bb3a-48b3-9192-46d461448f2e	CAPTURE_PAYMENT	84f08cf5-946d-44c7-94f3-88cf40dade20	\\xd7c2289fbb0a57d8427f04dcce007e2d8b6996747b58bbcc66bc7c0ad9cb29ea	2026-12-26 18:02:09.449156+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	06065335-dcee-4976-9058-2fcd31041a9e	CREATE_PAYMENT	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	\\x7382f3f7e3b653f2bc4299490c47d2ece1e1148264329f20a8afbce41e9f1a43	2026-12-26 18:02:09.58559+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	ec01d64d-af55-46e2-a3ea-1a06e3056cb7	CANCEL_PAYMENT	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	\\x84b56549e4ec92f767324dc0dc2aadd3dd9160bf394bc03ec2c5a96174a28e87	2026-12-26 18:02:09.700381+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	861c87d5-b765-4155-bfe3-2aca65957012	CREATE_PAYMENT	c632a88c-bc54-4fe0-97e3-08ff01b7b464	\\xab07d8702e1cea7c79a88e198a3cedfe75798b62b9c41ef87bdc2841248863e9	2026-12-26 18:02:09.782684+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	2ab1bc6b-2ff1-4fc4-b381-5e0e676df242	CREATE_PAYMENT	0d8be6bc-6172-414f-9060-edcb0686e8f5	\\xf4de058d5b49d62aa6ac715101ce80818716d9e024541a5875df712ee08c53ec	2026-12-26 18:02:09.873061+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	4bdf3496-d592-4101-9a42-c07b9781c2bf	CREATE_PAYMENT	29dca33f-d018-4725-a9ed-f282c3b5a6be	\\xf5ae11f481e587d4dabe84c1430f7fce9a31991971b4c3cc6e1b3b987077d8ae	2026-12-26 18:02:09.959533+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	9412cddf-570d-4595-bdd3-7034cf27e41a	REFUND_PAYMENT	29dca33f-d018-4725-a9ed-f282c3b5a6be	\\xcf679d75d58f60a73d68b778318b59e242eca7ffdb9de47b1afdc75950998130	2026-12-26 18:02:10.128499+00	de74c3b5-5c11-4d94-924f-eeb67180baf6
2fc5a1bf-b4a6-4c78-9534-0718639fca10	f10979a8-777e-4f7b-aa84-dbb720cc7bd8	CREATE_PAYMENT	f0ce21e8-1ec4-489f-82e0-730a3aee3877	\\xdd004241df17255929ae75142a4f31b23271defc1af71adda2558b74a81c95bc	2026-12-26 18:02:10.202296+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	da45962b-4cba-4e12-b313-0089775230f4	CREATE_PAYMENT	8f660ecb-c468-4511-abed-a16c053107fc	\\xd7684ae8d52999d1a9d1823605e9c302ccddfc193b7bafb8aedce2dbe2c99ad9	2026-12-26 18:02:10.280692+00	\N
2fc5a1bf-b4a6-4c78-9534-0718639fca10	8a748d16-0c64-459f-88e0-dd1ed07a451c	CANCEL_PAYMENT	8f660ecb-c468-4511-abed-a16c053107fc	\\x29c979040a7509ea275efe51834fd7382030a7f6285d2b90dea72c8cfba082c9	2026-12-26 18:02:10.355555+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	8cd26136-8838-4652-9ece-e90bcbd11988	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	f80e604b-25d1-4c64-9e30-7820fb794874	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:08.437348+00	2026-12-26 18:02:08.919155+00	5	\N	2027-01-02 18:02:08.527504+00
fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	8cd26136-8838-4652-9ece-e90bcbd11988	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	f80e604b-25d1-4c64-9e30-7820fb794874	b3a56c13-adc3-4530-895d-026336048f22	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.024953+00	2026-12-26 18:02:09.259564+00	5	\N	2027-01-02 18:02:09.051632+00
84f08cf5-946d-44c7-94f3-88cf40dade20	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	8cd26136-8838-4652-9ece-e90bcbd11988	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	f80e604b-25d1-4c64-9e30-7820fb794874	802892a7-b681-41cc-a038-afeb8b6689b9	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.339759+00	2026-12-26 18:02:09.481992+00	4	\N	2027-01-02 18:02:09.358964+00
8779f5fa-ad6e-47af-aa34-bc5a42e31c41	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	8cd26136-8838-4652-9ece-e90bcbd11988	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.58559+00	2026-12-26 18:02:09.731142+00	4	\N	2027-01-02 18:02:09.616349+00
c632a88c-bc54-4fe0-97e3-08ff01b7b464	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	8cd26136-8838-4652-9ece-e90bcbd11988	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.782684+00	2026-12-26 18:02:09.811986+00	2	\N	2027-01-02 18:02:09.798657+00
0d8be6bc-6172-414f-9060-edcb0686e8f5	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	8cd26136-8838-4652-9ece-e90bcbd11988	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.873061+00	2026-12-26 18:02:09.904241+00	2	\N	\N
29dca33f-d018-4725-a9ed-f282c3b5a6be	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	WALLET	4000	USD	AUTOMATIC	\N	487320bb-f919-4dd2-84f8-cd170ce2de37	5724645b-1888-4ce0-8d50-cb244c263615	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	f80e604b-25d1-4c64-9e30-7820fb794874	\N	14c62353-7da5-4c76-b5cf-2c4cbea060aa	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.959533+00	2026-12-26 18:02:10.128499+00	3	\N	2027-01-02 18:02:09.974094+00
f0ce21e8-1ec4-489f-82e0-730a3aee3877	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	WALLET	800	USD	MANUAL	\N	487320bb-f919-4dd2-84f8-cd170ce2de37	cde10c81-c3a9-42be-8750-6453a4a60f2b	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.202296+00	2026-12-26 18:02:10.202296+00	1	\N	2027-01-02 18:02:10.216359+00
8f660ecb-c468-4511-abed-a16c053107fc	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	WALLET	600	USD	MANUAL	\N	487320bb-f919-4dd2-84f8-cd170ce2de37	a95a52f6-ca64-4207-b870-edb5617f11e6	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.280692+00	2026-12-26 18:02:10.355555+00	2	\N	2027-01-02 18:02:10.29201+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
0b8db68b-75bc-4418-ba95-4948831d99cb	16839288-c683-4072-87d2-1f6dbdf714b8	71d6d694-7a4a-445b-8ab9-41339539613c	3000	customer request	SUCCEEDED	524a76da-dfe2-4320-99ff-97dc4abe6b99	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:08.86613+00	2026-12-26 18:02:08.949997+00	2026-12-26 18:02:08.919155+00
c71a154e-24bc-4a9c-8e97-db3633110c46	fbf9c201-5650-4d78-be48-3333a983bf02	71d6d694-7a4a-445b-8ab9-41339539613c	2000	customer request	SUCCEEDED	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:09.237737+00	2026-12-26 18:02:09.284178+00	2026-12-26 18:02:09.259564+00
de74c3b5-5c11-4d94-924f-eeb67180baf6	29dca33f-d018-4725-a9ed-f282c3b5a6be	71d6d694-7a4a-445b-8ab9-41339539613c	1000	customer request	SUCCEEDED	1ce02cef-a678-456b-8f56-2766abb4638d	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:10.131452+00	2026-12-26 18:02:10.151171+00	2026-12-26 18:02:10.128499+00
\.


--
-- Data for Name: payout_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_events (id, payout_id, ledger_id, merchant_id, status, occurred_at, created_at) FROM stdin;
794f6934-6095-48bc-8769-f74cc2bda05c	7a88b6af-f623-4010-9d39-114bb170b60d	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CREATED	2026-12-26 18:02:12.887716+00	2026-12-26 18:02:12.844571+00
58aea3c8-2322-4d88-81b7-d6450edd88ce	7a88b6af-f623-4010-9d39-114bb170b60d	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	SUBMITTED	2026-12-26 18:02:12.996771+00	2026-12-26 18:02:12.979926+00
4b561a65-e93c-4dfb-b56f-69c6fe2bd5a8	7a88b6af-f623-4010-9d39-114bb170b60d	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	RETURNED	2026-12-26 18:02:13.081129+00	2026-12-26 18:02:13.075379+00
9441ef67-14d6-496a-a902-260be6dc6277	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	CREATED	2026-12-26 18:02:13.149384+00	2026-12-26 18:02:13.134249+00
c8122ddd-a42a-43c5-b4d4-e0799b033913	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	SUBMITTED	2026-12-26 18:02:13.199997+00	2026-12-26 18:02:13.196276+00
62711b9b-a057-404d-85f1-be27450e2484	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	PAID	2026-12-26 18:02:13.238387+00	2026-12-26 18:02:13.237513+00
\.


--
-- Data for Name: payout_files; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_files (id, ledger_id, currency, payout_date, file_sequence, format_version, payout_count, total_minor, sha256, created_by_api_key_id, created_at) FROM stdin;
20f393d2-54ee-3c9a-839b-2119e2872c8a	71d6d694-7a4a-445b-8ab9-41339539613c	USD	2026-12-28	1	LLPAYOUT-1	1	12814	7b06f2d878c35e75ef1d169118c65baef760f15543cc8c13f195aaf1e3406bd0	00000000-0000-0000-0000-000000000000	2026-12-26 18:02:12.996771+00
1c566fd2-b4a9-3dff-8870-18603723af21	71d6d694-7a4a-445b-8ab9-41339539613c	USD	2026-12-29	1	LLPAYOUT-1	1	12814	a1f9385e00d7f1ead0cb2d45edebc06129c1bd0c21827569bad0708ab746a537	00000000-0000-0000-0000-000000000000	2026-12-26 18:02:13.199997+00
\.


--
-- Data for Name: payout_items; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_items (id, payout_id, source_transaction_id, movement, merchant_amount_minor, active, created_at, deactivated_at) FROM stdin;
498beaf6-d85c-4197-ae8c-22c49acc7609	7a88b6af-f623-4010-9d39-114bb170b60d	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	CAPTURE	9680	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
ca0e5cc2-bf23-4b10-b78f-78f9993f7468	7a88b6af-f623-4010-9d39-114bb170b60d	524a76da-dfe2-4320-99ff-97dc4abe6b99	REFUND	-3000	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
2ec0a2e7-9b68-4a60-b2ae-d3ca825d857a	7a88b6af-f623-4010-9d39-114bb170b60d	b3a56c13-adc3-4530-895d-026336048f22	CAPTURE	1912	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
54ae4494-4716-4241-99b9-88d47e24f11c	7a88b6af-f623-4010-9d39-114bb170b60d	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	REFUND	-2000	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
565e93a0-36c8-491a-ab05-067e7b5b6982	7a88b6af-f623-4010-9d39-114bb170b60d	802892a7-b681-41cc-a038-afeb8b6689b9	CAPTURE	3368	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
5c1bff29-58c2-4482-91f2-c7a9ea656119	7a88b6af-f623-4010-9d39-114bb170b60d	14c62353-7da5-4c76-b5cf-2c4cbea060aa	FEE	-146	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
37605a61-2419-46f0-aeae-0cd50931f1d0	7a88b6af-f623-4010-9d39-114bb170b60d	58a703c0-16b6-48c8-94a4-589409da4de1	CAPTURE	4000	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
8b4d665b-4bc7-457e-a41b-520279157fa9	7a88b6af-f623-4010-9d39-114bb170b60d	1ce02cef-a678-456b-8f56-2766abb4638d	REFUND	-1000	f	2026-12-26 18:02:12.844571+00	2026-12-26 18:02:13.081129+00
4a4095c9-9ee8-453d-85ae-66c0935e7265	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	CAPTURE	9680	t	2026-12-26 18:02:13.134249+00	\N
28446596-7fcf-432c-aa33-59ca3a4709fd	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	524a76da-dfe2-4320-99ff-97dc4abe6b99	REFUND	-3000	t	2026-12-26 18:02:13.134249+00	\N
9fac8730-a54d-4a0a-8b89-8a1a37a85af2	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	b3a56c13-adc3-4530-895d-026336048f22	CAPTURE	1912	t	2026-12-26 18:02:13.134249+00	\N
a4fe342f-c1ea-4681-b84c-fddede6af9a3	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	REFUND	-2000	t	2026-12-26 18:02:13.134249+00	\N
3f019f07-649a-4dce-8be8-31d45b9c3cb0	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	802892a7-b681-41cc-a038-afeb8b6689b9	CAPTURE	3368	t	2026-12-26 18:02:13.134249+00	\N
0efa4473-d7d3-40e5-87d6-d7ba0bc11e5c	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	14c62353-7da5-4c76-b5cf-2c4cbea060aa	FEE	-146	t	2026-12-26 18:02:13.134249+00	\N
2f709a22-c8d9-4860-8bbe-567c5bd12d94	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	58a703c0-16b6-48c8-94a4-589409da4de1	CAPTURE	4000	t	2026-12-26 18:02:13.134249+00	\N
0d27f954-2d1c-48c8-ad97-7f2c48ffa868	01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	1ce02cef-a678-456b-8f56-2766abb4638d	REFUND	-1000	t	2026-12-26 18:02:13.134249+00	\N
\.


--
-- Data for Name: payouts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payouts (id, ledger_id, merchant_id, currency, payout_date, expected_arrival_date, status, amount_minor, item_count, destination_token, destination_last4, payout_transaction_id, reversal_transaction_id, payout_file_id, return_reason, created_by_api_key_id, outcome_by_api_key_id, created_at, submitted_at, paid_at, returned_at, canceled_at) FROM stdin;
7a88b6af-f623-4010-9d39-114bb170b60d	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	USD	2026-12-28	2026-12-29	RETURNED	12814	8	dtok_fixturefixturefixture000	4242	1a88ad96-7c2f-403c-9f16-e43244022eb9	f85c03e9-c032-4255-a369-4189ff951c2c	20f393d2-54ee-3c9a-839b-2119e2872c8a	ACCOUNT_CLOSED	00000000-0000-0000-0000-000000000000	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:12.887716+00	2026-12-26 18:02:12.996771+00	\N	2026-12-26 18:02:13.081129+00	\N
01ed93c1-6cfe-4db9-affd-5d9e8d4407d6	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	USD	2026-12-29	2026-12-30	PAID	12814	8	dtok_fixturefixturefixture000	4242	162ede20-6651-46d4-a3cb-235f91e5ebcf	\N	1c566fd2-b4a9-3dff-8870-18603723af21	\N	00000000-0000-0000-0000-000000000000	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:13.149384+00	2026-12-26 18:02:13.199997+00	2026-12-26 18:02:13.238387+00	\N	\N
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	07b568ed-56ec-480e-827a-c1e22ca770b7	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	1ace0649-f21a-4ee2-9936-555511e88433	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	21fc95c3-d85c-40d6-8f7a-fe5bcb35cf6a	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	33e2463e-e6cb-4f8a-aef2-dba35edce395	USD	2500	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	44005a59-49ff-485d-aa11-b830fd5e4298	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	487320bb-f919-4dd2-84f8-cd170ce2de37	USD	0	2500
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	51f9b6da-c2d3-488d-9038-4e9fefa1b29b	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	62a78792-2294-4e8d-aa7f-a0e9d803239c	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	94fd8b85-8776-4efe-9a0b-76c72e963e8a	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	aa5b2823-8e76-4d85-a459-01498a703e3e	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	b7b7e448-aca6-4854-b0d4-720f73537627	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	c8f73f24-9120-4d6e-984a-e21511920535	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	dcf9a247-8e9b-4237-afeb-e4ec6d4ae37a	USD	0	0
17cb03f2-3a5e-4fa0-ae61-ef01f467dee1	f80e604b-25d1-4c64-9e30-7820fb794874	USD	0	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note, integration_id) FROM stdin;
31dcd128-5085-4762-a5f9-f167a7ff2493	SIM-A	evt_a1a34bf51795444c91fd335783fdf419	2026-12-26 18:02:08.633692+00	t	{"eventId":"evt_a1a34bf51795444c91fd335783fdf419","operation":"AUTHORIZE","idempotencyKey":"pay_16839288-c683-4072-87d2-1f6dbdf714b8_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-26T18:02:08.590829800Z"}	APPLIED	8cd26136-8838-4652-9ece-e90bcbd11988	16839288-c683-4072-87d2-1f6dbdf714b8	0edf3035-7df4-42e1-8870-833954d04c9e	1	\N	2026-12-26 18:02:08.633692+00	applied as the outcome of AUTHORIZE	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
361893d5-fa82-4fbd-8de7-9f04a020c5e8	SIM-A	evt_a19fdd045f964b429ab7996ee89eb63f	2026-12-26 18:02:08.737163+00	t	{"eventId":"evt_a19fdd045f964b429ab7996ee89eb63f","operation":"CAPTURE","idempotencyKey":"pay_16839288-c683-4072-87d2-1f6dbdf714b8_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-26T18:02:08.720016Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	16839288-c683-4072-87d2-1f6dbdf714b8	ab472f0c-dd60-466c-82ee-9dd3cf708b39	1	\N	2026-12-26 18:02:08.737163+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
1f4ca26b-f7c1-4fc9-8cff-0e065d5a910e	SIM-A	evt_35640813363446d6aaa352a29ac95101	2026-12-26 18:02:08.922827+00	t	{"eventId":"evt_35640813363446d6aaa352a29ac95101","operation":"REFUND","idempotencyKey":"pay_16839288-c683-4072-87d2-1f6dbdf714b8_refund_0b8db68b-75bc-4418-ba95-4948831d99cb_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-26T18:02:08.914368800Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	16839288-c683-4072-87d2-1f6dbdf714b8	82c8240d-6349-423c-b943-cbb26d67ff26	1	\N	2026-12-26 18:02:08.922827+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
99d5e99d-0e55-4f84-9381-787c675633bc	SIM-A	evt_fb1a91ee2e1244d684f1ed10f6779c0e	2026-12-26 18:02:09.077624+00	t	{"eventId":"evt_fb1a91ee2e1244d684f1ed10f6779c0e","operation":"AUTHORIZE","idempotencyKey":"pay_fbf9c201-5650-4d78-be48-3333a983bf02_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-26T18:02:09.066727800Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	fbf9c201-5650-4d78-be48-3333a983bf02	71d3009c-afcf-4210-83fd-0a6f9c6e4131	1	\N	2026-12-26 18:02:09.077624+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
8dd3ea1c-79ff-4efb-b7ec-efc3230b7e42	SIM-A	evt_0379bd6f036c4b24b81a9043832f8165	2026-12-26 18:02:09.131404+00	t	{"eventId":"evt_0379bd6f036c4b24b81a9043832f8165","operation":"CAPTURE","idempotencyKey":"pay_fbf9c201-5650-4d78-be48-3333a983bf02_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-26T18:02:09.121559700Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	fbf9c201-5650-4d78-be48-3333a983bf02	421f60fc-a055-4a96-bef6-f53adf09e702	1	\N	2026-12-26 18:02:09.131404+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
b663f121-3a1a-4d15-85b8-3fdc550f615a	SIM-A	evt_e0be57d83b2a49f38184e5186506b03b	2026-12-26 18:02:09.263516+00	t	{"eventId":"evt_e0be57d83b2a49f38184e5186506b03b","operation":"REFUND","idempotencyKey":"pay_fbf9c201-5650-4d78-be48-3333a983bf02_refund_c71a154e-24bc-4a9c-8e97-db3633110c46_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-26T18:02:09.255804100Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	fbf9c201-5650-4d78-be48-3333a983bf02	bbc26d71-cb4c-422e-bc0a-f705d4dae357	1	\N	2026-12-26 18:02:09.263516+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
c7368548-c18e-487e-9fef-eb0b10402ce9	SIM-A	evt_18737b34e8004962912e4053d7fa39f2	2026-12-26 18:02:09.380668+00	t	{"eventId":"evt_18737b34e8004962912e4053d7fa39f2","operation":"AUTHORIZE","idempotencyKey":"pay_84f08cf5-946d-44c7-94f3-88cf40dade20_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-26T18:02:09.372225200Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	84f08cf5-946d-44c7-94f3-88cf40dade20	dd51cd45-5c02-4df5-94e6-19d7fd613f83	1	\N	2026-12-26 18:02:09.380668+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
8c1f93aa-ad52-4dd6-a70c-88160c030ff2	SIM-A	evt_52d5d7291e9e426c8a6db0eba7c9a7f8	2026-12-26 18:02:09.484825+00	t	{"eventId":"evt_52d5d7291e9e426c8a6db0eba7c9a7f8","operation":"CAPTURE","idempotencyKey":"pay_84f08cf5-946d-44c7-94f3-88cf40dade20_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-26T18:02:09.477546800Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	84f08cf5-946d-44c7-94f3-88cf40dade20	87c6bcfa-7ab1-4a13-bad4-43bfabcb4048	1	\N	2026-12-26 18:02:09.484825+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
6b481ffb-2504-4976-ade6-07ad55af71d8	SIM-A	evt_34a17b4c05ec4a9bb390b6832022e3d9	2026-12-26 18:02:09.638825+00	t	{"eventId":"evt_34a17b4c05ec4a9bb390b6832022e3d9","operation":"AUTHORIZE","idempotencyKey":"pay_8779f5fa-ad6e-47af-aa34-bc5a42e31c41_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-26T18:02:09.632395Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	4cc59667-4d33-49f3-82cd-8e484a0d3622	1	\N	2026-12-26 18:02:09.638825+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
4ce7df83-da54-48d6-8867-c4442f61f83a	SIM-A	evt_c79f923e58f646d89359013ea5a3bde2	2026-12-26 18:02:09.7324+00	t	{"eventId":"evt_c79f923e58f646d89359013ea5a3bde2","operation":"CANCEL","idempotencyKey":"pay_8779f5fa-ad6e-47af-aa34-bc5a42e31c41_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-26T18:02:09.717036700Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	8779f5fa-ad6e-47af-aa34-bc5a42e31c41	106d4fbd-a63a-4fd0-8d61-4f5bb4f0b60e	1	\N	2026-12-26 18:02:09.7324+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
3899725e-391c-45ca-8085-73d5c9621ba6	SIM-A	evt_cba489d4bc3b452f9ce408606268f5f6	2026-12-26 18:02:09.814919+00	t	{"eventId":"evt_cba489d4bc3b452f9ce408606268f5f6","operation":"AUTHORIZE","idempotencyKey":"pay_c632a88c-bc54-4fe0-97e3-08ff01b7b464_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-26T18:02:09.808316300Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	c632a88c-bc54-4fe0-97e3-08ff01b7b464	75c623d4-a500-4269-b3ea-6d9fff16c761	1	\N	2026-12-26 18:02:09.814919+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
26982815-8bd1-4331-8816-3994be4659d5	SIM-A	evt_a0ea01d4030c473095eaf114a589bb39	2026-12-26 18:02:09.907244+00	t	{"eventId":"evt_a0ea01d4030c473095eaf114a589bb39","operation":"AUTHORIZE","idempotencyKey":"pay_0d8be6bc-6172-414f-9060-edcb0686e8f5_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-26T18:02:09.900714800Z"}	NO_OP	8cd26136-8838-4652-9ece-e90bcbd11988	0d8be6bc-6172-414f-9060-edcb0686e8f5	2b903b0d-936f-4018-b502-14d47064b401	1	\N	2026-12-26 18:02:09.907244+00	agrees with the recorded outcome	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
\.


--
-- Data for Name: processor_fee_schedules; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_fee_schedules (integration_id, currency, fee_bps, fee_fixed_minor, refund_fee_policy, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7	USD	150	10	NONE	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:12.367785+00	2026-12-26 18:02:12.367785+00
\.


--
-- Data for Name: processor_integrations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at) FROM stdin;
0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7	SIM-A	http://localhost:56555	SIM-A	t	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:06.996005+00
1d900796-5a71-4612-ba21-3f63943c07e7	SIM-B	http://localhost:56557	SIM-B	t	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:07.064341+00
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at, integration_id) FROM stdin;
8cd26136-8838-4652-9ece-e90bcbd11988	71d6d694-7a4a-445b-8ab9-41339539613c	SIM-A	USD	44005a59-49ff-485d-aa11-b830fd5e4298	0	t	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:07.032605+00	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7
9df5f39d-13c3-4f69-8f4e-0c173d88eb69	71d6d694-7a4a-445b-8ab9-41339539613c	SIM-B	USD	21fc95c3-d85c-40d6-8f7a-fe5bcb35cf6a	1	t	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:07.084986+00	1d900796-5a71-4612-ba21-3f63943c07e7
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
merchant-activity	1	\N	2026-12-26 18:01:56.379225+00
\.


--
-- Data for Name: schema_info; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.schema_info (id, baseline_version, created_at) FROM stdin;
1	1	2026-12-26 18:01:54.861118+00
\.


--
-- Data for Name: settlement_batches; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_batches (id, integration_id, ledger_id, processor_id, currency, settlement_date, status, gross_minor, fee_minor, net_minor, item_count, settlement_transaction_id, closed_by_api_key_id, created_at, closed_at) FROM stdin;
039ca82a-3366-42f2-9a48-9adc143b6c03	0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7	71d6d694-7a4a-445b-8ab9-41339539613c	8cd26136-8838-4652-9ece-e90bcbd11988	USD	2026-12-28	CLOSED	10500	262	10238	5	81a59666-2d29-4d91-aa78-ea6105c5a04e	00000000-0000-0000-0000-000000000000	2026-12-26 18:02:12.539739+00	2026-12-26 18:02:12.698396+00
\.


--
-- Data for Name: settlement_items; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_items (id, batch_id, payment_id, refund_id, source_transaction_id, kind, gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, late, created_at) FROM stdin;
44eef74e-ef1b-4d2e-84dc-87bb731f6e90	039ca82a-3366-42f2-9a48-9adc143b6c03	16839288-c683-4072-87d2-1f6dbdf714b8	\N	5f6a7dd5-91e4-4bbf-b864-8715a7aa39fa	CAPTURE	10000	160	9840	2026-12-26 18:02:08.73998+00	f	2026-12-26 18:02:12.539739+00
6e2a459a-461e-45d5-97a2-bbfdc8af3d8d	039ca82a-3366-42f2-9a48-9adc143b6c03	\N	0b8db68b-75bc-4418-ba95-4948831d99cb	524a76da-dfe2-4320-99ff-97dc4abe6b99	REFUND	-3000	0	-3000	2026-12-26 18:02:08.932528+00	f	2026-12-26 18:02:12.539739+00
67d3e5a1-167a-4baa-97ff-b16b525f47c8	039ca82a-3366-42f2-9a48-9adc143b6c03	fbf9c201-5650-4d78-be48-3333a983bf02	\N	b3a56c13-adc3-4530-895d-026336048f22	CAPTURE	2000	40	1960	2026-12-26 18:02:09.135978+00	f	2026-12-26 18:02:12.539739+00
a8d179d4-5aa9-4f16-9715-f69caa6b5115	039ca82a-3366-42f2-9a48-9adc143b6c03	\N	c71a154e-24bc-4a9c-8e97-db3633110c46	05d4e2bc-29e4-4567-bb88-f78b599a7bf5	REFUND	-2000	0	-2000	2026-12-26 18:02:09.268194+00	f	2026-12-26 18:02:12.539739+00
c7b23797-3516-4756-ad69-b801da68254f	039ca82a-3366-42f2-9a48-9adc143b6c03	84f08cf5-946d-44c7-94f3-88cf40dade20	\N	802892a7-b681-41cc-a038-afeb8b6689b9	CAPTURE	3500	62	3438	2026-12-26 18:02:09.491915+00	f	2026-12-26 18:02:12.539739+00
\.


--
-- Data for Name: settlement_terms; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_terms (integration_id, currency, calendar_code, cutoff_local_time, settlement_lag_business_days, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
0cd2f69b-5f13-4749-a6bb-c0134d6b5ea7	USD	FIX-UTC	23:59:00	0	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:12.335128+00	2026-12-26 18:02:12.335128+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
f11d0c7a-3550-41f5-83d9-9a34026b6d52	71d6d694-7a4a-445b-8ab9-41339539613c	ON_DEMAND	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:13.2726+00	2026-12-26 18:02:13.417044+00	PASSED	repeatable read, read only	25	56	16	0	[]	[]
\.


--
-- Data for Name: webhook_deliveries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_deliveries (id, endpoint_id, event_id, event_type, payload, status, attempt_count, cycle_attempts, redeliveries, next_attempt_at, lease_id, lease_until, last_http_status, last_error_class, created_at, completed_at, max_attempts) FROM stdin;
e5059f24-3d8c-4fc7-a9aa-c43504a84d8a	d0b056e9-657f-46c6-8434-cc2ba209bfa2	ec6a60ad-c616-4732-a5c2-2242d312c80b	webhook.ping	{"id":"ec6a60ad-c616-4732-a5c2-2242d312c80b","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-26T18:02:11.697716Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"d0b056e9-657f-46c6-8434-cc2ba209bfa2","merchant_id":"d912cf2c-49ae-4ac7-a1bb-e5910b2984a3"}}}	SUCCEEDED	1	1	0	\N	\N	\N	200	\N	2026-12-26 18:02:11.696313+00	2026-12-26 18:02:11.868155+00	9
9c8d066d-accc-47d7-8478-2c64ec49e84a	8b68dfa9-f5e6-45d2-af48-e4adf0c6d7f9	24efa113-d3e1-45ee-8476-490236282f65	webhook.ping	{"id":"24efa113-d3e1-45ee-8476-490236282f65","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-26T18:02:11.731003Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"8b68dfa9-f5e6-45d2-af48-e4adf0c6d7f9","merchant_id":"d912cf2c-49ae-4ac7-a1bb-e5910b2984a3"}}}	PENDING	1	1	0	2026-12-26 18:03:22.56514+00	\N	\N	500	\N	2026-12-26 18:02:11.730338+00	\N	9
\.


--
-- Data for Name: webhook_delivery_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id, signed_with, started_at, finished_at, http_status, latency_ms, error_class, response_excerpt) FROM stdin;
ae6f81b6-9786-4faa-9407-bb6511ec14db	e5059f24-3d8c-4fc7-a9aa-c43504a84d8a	1	86e04d3f-0b31-4afe-bb8f-f57e6dd3684c	{ffabc6f6-ba0b-407c-9093-e25b5ae25d15,e3c06375-f5c3-43b9-981a-db8198bfee1e}	2026-12-26 18:02:11.742251+00	2026-12-26 18:02:11.868155+00	200	81	\N	{"received":true,"status":200}
945ba57c-7f76-40f3-acb8-e9cd7c2d8a2b	9c8d066d-accc-47d7-8478-2c64ec49e84a	1	f75a76f1-70ae-45b2-9605-921b5f3cb047	{2a1e2145-f561-411a-9f31-af990c6e2804}	2026-12-26 18:02:11.742251+00	2026-12-26 18:02:11.86814+00	500	81	\N	{"received":true,"status":500}
\.


--
-- Data for Name: webhook_endpoints; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_endpoints (id, ledger_id, merchant_id, url, enabled_events, status, disabled_reason, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
d0b056e9-657f-46c6-8434-cc2ba209bfa2	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	http://127.0.0.1:56730/ok	{payment.captured,refund.succeeded}	ENABLED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:11.521075+00	2026-12-26 18:02:11.521075+00
8b68dfa9-f5e6-45d2-af48-e4adf0c6d7f9	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	http://127.0.0.1:56730/retry	{payment.refunded}	ENABLED	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:11.623951+00	2026-12-26 18:02:11.623951+00
2a658426-6ac1-4782-841b-5cc58461217e	71d6d694-7a4a-445b-8ab9-41339539613c	d912cf2c-49ae-4ac7-a1bb-e5910b2984a3	http://127.0.0.1:56730/off	{payment.canceled}	DISABLED	MANUAL	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:11.666932+00	2026-12-26 18:02:12.133343+00
\.


--
-- Data for Name: webhook_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_idempotency_keys (api_key_id, idempotency_key, operation, request_fingerprint, resource_id, response_status, response_body, response_location, created_at, completed_at) FROM stdin;
2fc5a1bf-b4a6-4c78-9534-0718639fca10	7fef22f6-3d81-4ec1-b051-b76627515097	CREATE_ENDPOINT	\\xe226b668c58304c7a768035434bfc91be6dfe8e8572c231145e8e0df79965eda	d0b056e9-657f-46c6-8434-cc2ba209bfa2	201	{"endpoint":{"id":"d0b056e9-657f-46c6-8434-cc2ba209bfa2","merchantId":"d912cf2c-49ae-4ac7-a1bb-e5910b2984a3","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","url":"http://127.0.0.1:56730/ok","enabledEvents":["payment.captured","refund.succeeded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"e3c06375-f5c3-43b9-981a-db8198bfee1e","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-26T18:02:11.521075Z"}],"createdAt":"2026-12-26T18:02:11.521075Z","updatedAt":"2026-12-26T18:02:11.521075Z"},"secret":null}	/v1/webhook-endpoints/d0b056e9-657f-46c6-8434-cc2ba209bfa2	2026-12-26 18:02:11.521075+00	2026-12-26 18:02:11.521075+00
2fc5a1bf-b4a6-4c78-9534-0718639fca10	d762a368-9681-4197-b4e7-1bbe2fc5e2b1	ROTATE_SECRET	\\x1d7a7fa5ba6552e0fb73578d98e45b1df23266121fb7799a1b74182fc26e81ee	ffabc6f6-ba0b-407c-9093-e25b5ae25d15	201	{"endpointId":"d0b056e9-657f-46c6-8434-cc2ba209bfa2","secretId":"ffabc6f6-ba0b-407c-9093-e25b5ae25d15","secrets":[{"id":"ffabc6f6-ba0b-407c-9093-e25b5ae25d15","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-26T18:02:11.583275Z"},{"id":"e3c06375-f5c3-43b9-981a-db8198bfee1e","status":"RETIRING","retiresAt":"2026-12-27T18:02:11.583275Z","createdAt":"2026-12-26T18:02:11.521075Z"}],"secret":null}	/v1/webhook-endpoints/d0b056e9-657f-46c6-8434-cc2ba209bfa2	2026-12-26 18:02:11.583275+00	2026-12-26 18:02:11.583275+00
2fc5a1bf-b4a6-4c78-9534-0718639fca10	a6529738-2029-4506-b07d-0ec33a82889c	CREATE_ENDPOINT	\\xa4a0330fede673b8b6e1ab2a98d2f2e6b4e541ea802569fff9d7b92fec8f45d3	8b68dfa9-f5e6-45d2-af48-e4adf0c6d7f9	201	{"endpoint":{"id":"8b68dfa9-f5e6-45d2-af48-e4adf0c6d7f9","merchantId":"d912cf2c-49ae-4ac7-a1bb-e5910b2984a3","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","url":"http://127.0.0.1:56730/retry","enabledEvents":["payment.refunded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"2a1e2145-f561-411a-9f31-af990c6e2804","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-26T18:02:11.623951Z"}],"createdAt":"2026-12-26T18:02:11.623951Z","updatedAt":"2026-12-26T18:02:11.623951Z"},"secret":null}	/v1/webhook-endpoints/8b68dfa9-f5e6-45d2-af48-e4adf0c6d7f9	2026-12-26 18:02:11.623951+00	2026-12-26 18:02:11.623951+00
2fc5a1bf-b4a6-4c78-9534-0718639fca10	e5fbb0d5-6399-40cb-a1bf-87285c40c45c	CREATE_ENDPOINT	\\xb5b6ec7232eecf2ac244ecc04f99a84545751e1f1b012cc56dcc2eb166752ff7	2a658426-6ac1-4782-841b-5cc58461217e	201	{"endpoint":{"id":"2a658426-6ac1-4782-841b-5cc58461217e","merchantId":"d912cf2c-49ae-4ac7-a1bb-e5910b2984a3","ledgerId":"71d6d694-7a4a-445b-8ab9-41339539613c","url":"http://127.0.0.1:56730/off","enabledEvents":["payment.canceled"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"2d607e0a-bbc2-4744-b39e-d8712f19e163","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-26T18:02:11.666932Z"}],"createdAt":"2026-12-26T18:02:11.666932Z","updatedAt":"2026-12-26T18:02:11.666932Z"},"secret":null}	/v1/webhook-endpoints/2a658426-6ac1-4782-841b-5cc58461217e	2026-12-26 18:02:11.666932+00	2026-12-26 18:02:11.666932+00
\.


--
-- Data for Name: webhook_secrets; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_secrets (id, endpoint_id, key_id, nonce, secret_ciphertext, status, retires_at, created_by_api_key_id, created_at) FROM stdin;
e3c06375-f5c3-43b9-981a-db8198bfee1e	d0b056e9-657f-46c6-8434-cc2ba209bfa2	test	\\xb091764c24cf3b465dc3190c	\\x4f637c4f651e70385068da2a41a26709f5af9a4a8a179049e56f12fb6bf43c638737dc45632d961bd9f5abe563bdf10b24103e5cd87e3d33b72c3d63823153980a	RETIRING	2026-12-27 18:02:11.583275+00	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:11.521075+00
ffabc6f6-ba0b-407c-9093-e25b5ae25d15	d0b056e9-657f-46c6-8434-cc2ba209bfa2	test	\\x285d29301b499f9efcfce563	\\xfc47ca7bea0e034699d43ec961bd07a6c0f628c74b520adf4758cef181b1a7147d1b719b1ef37577ddc2e22cf3e3ca9c7aa3cf44d8b64d4b99bb8e93dade5d7b49	ACTIVE	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:11.583275+00
2a1e2145-f561-411a-9f31-af990c6e2804	8b68dfa9-f5e6-45d2-af48-e4adf0c6d7f9	test	\\xac023c16924462b317a1cb44	\\x8bf81a3240400d40a55f8b38a5d43b3450654514d00c4de89f1fd0cadb5b2a9943bceb1aa16bab3107a1f6bd1afea19584a0ae9c65b1d51417c0d627227e363bef	ACTIVE	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:11.623951+00
2d607e0a-bbc2-4744-b39e-d8712f19e163	2a658426-6ac1-4782-841b-5cc58461217e	test	\\x72336010b6b7f8a56fca9ff4	\\x958cde63cec557ec9fe5bfba12a692801d160271c52c9c25d043d15e77ff48cf164193d155216129594baeb6ad5525283811a1193464818b97c8db12aa3629a4aa	ACTIVE	\N	2fc5a1bf-b4a6-4c78-9534-0718639fca10	2026-12-26 18:02:11.666932+00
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

SELECT pg_catalog.setval('ledger.ledger_transactions_booking_seq_seq', 25, true);


--
-- Name: outbox_events_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.outbox_events_seq_seq', 67, true);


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
-- Name: merchant_payout_settings merchant_payout_settings_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_payout_settings
    ADD CONSTRAINT merchant_payout_settings_pkey PRIMARY KEY (merchant_id);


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
-- Name: payout_events payout_events_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_events
    ADD CONSTRAINT payout_events_pkey PRIMARY KEY (id);


--
-- Name: payout_events payout_events_status_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_events
    ADD CONSTRAINT payout_events_status_key UNIQUE (payout_id, status);


--
-- Name: payout_files payout_files_natural_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_files
    ADD CONSTRAINT payout_files_natural_key UNIQUE (ledger_id, currency, payout_date, file_sequence);


--
-- Name: payout_files payout_files_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_files
    ADD CONSTRAINT payout_files_pkey PRIMARY KEY (id);


--
-- Name: payout_items payout_items_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_items
    ADD CONSTRAINT payout_items_pkey PRIMARY KEY (id);


--
-- Name: payouts payouts_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_pkey PRIMARY KEY (id);


--
-- Name: payouts payouts_reversal_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_reversal_key UNIQUE (reversal_transaction_id);


--
-- Name: payouts payouts_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_transaction_key UNIQUE (payout_transaction_id);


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
-- Name: payout_events_payout_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payout_events_payout_idx ON ledger.payout_events USING btree (payout_id);


--
-- Name: payout_items_one_active_per_source; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX payout_items_one_active_per_source ON ledger.payout_items USING btree (source_transaction_id) WHERE active;


--
-- Name: payout_items_payout_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payout_items_payout_idx ON ledger.payout_items USING btree (payout_id, id);


--
-- Name: payouts_file_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payouts_file_idx ON ledger.payouts USING btree (payout_file_id);


--
-- Name: payouts_ledger_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payouts_ledger_idx ON ledger.payouts USING btree (ledger_id, payout_date, id);


--
-- Name: payouts_one_live_per_merchant_date; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX payouts_one_live_per_merchant_date ON ledger.payouts USING btree (merchant_id, payout_date) WHERE (status = ANY (ARRAY['CREATED'::text, 'SUBMITTED'::text, 'PAID'::text]));


--
-- Name: payouts_status_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payouts_status_idx ON ledger.payouts USING btree (status, ledger_id, currency, payout_date);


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
-- Name: ledger_transactions ledger_transactions_payout_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_payout_recorded AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = ANY (ARRAY['PAYOUT'::text, 'PAYOUT_REVERSAL'::text]))) EXECUTE FUNCTION ledger.check_payout_transaction_row();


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
-- Name: merchant_payout_settings merchant_payout_settings_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER merchant_payout_settings_guard BEFORE DELETE OR UPDATE ON ledger.merchant_payout_settings FOR EACH ROW EXECUTE FUNCTION ledger.guard_merchant_payout_settings();


--
-- Name: merchant_payout_settings merchant_payout_settings_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER merchant_payout_settings_no_truncate BEFORE TRUNCATE ON ledger.merchant_payout_settings FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: payout_events payout_events_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payout_events_consistent AFTER INSERT ON ledger.payout_events DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_row();


--
-- Name: payout_events payout_events_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_events_immutable BEFORE DELETE OR UPDATE ON ledger.payout_events FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_record();


--
-- Name: payout_events payout_events_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_events_no_truncate BEFORE TRUNCATE ON ledger.payout_events FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: payout_events payout_events_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payout_events_outbox_complete AFTER INSERT ON ledger.payout_events DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('payout_events');


--
-- Name: payout_files payout_files_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payout_files_consistent AFTER INSERT ON ledger.payout_files DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_file_row();


--
-- Name: payout_files payout_files_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_files_immutable BEFORE DELETE OR UPDATE ON ledger.payout_files FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_record();


--
-- Name: payout_files payout_files_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_files_no_truncate BEFORE TRUNCATE ON ledger.payout_files FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: payout_items payout_items_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payout_items_consistent AFTER INSERT OR UPDATE ON ledger.payout_items DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_row();


--
-- Name: payout_items payout_items_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_items_guard BEFORE INSERT OR DELETE OR UPDATE ON ledger.payout_items FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_item();


--
-- Name: payout_items payout_items_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_items_no_truncate BEFORE TRUNCATE ON ledger.payout_items FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: payouts payouts_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payouts_consistent AFTER INSERT OR UPDATE ON ledger.payouts DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_row();


--
-- Name: payouts payouts_file_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payouts_file_consistent AFTER UPDATE OF payout_file_id ON ledger.payouts DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_file_row();


--
-- Name: payouts payouts_funded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER payouts_funded AFTER INSERT ON ledger.payouts DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_payout_funded();


--
-- Name: payouts payouts_guard; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payouts_guard BEFORE INSERT OR DELETE OR UPDATE ON ledger.payouts FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout();


--
-- Name: payouts payouts_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payouts_no_truncate BEFORE TRUNCATE ON ledger.payouts FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: merchant_payout_settings merchant_payout_settings_calendar_code_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_payout_settings
    ADD CONSTRAINT merchant_payout_settings_calendar_code_fkey FOREIGN KEY (calendar_code) REFERENCES ledger.business_calendars(code);


--
-- Name: merchant_payout_settings merchant_payout_settings_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_payout_settings
    ADD CONSTRAINT merchant_payout_settings_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: merchant_payout_settings merchant_payout_settings_merchant_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_payout_settings
    ADD CONSTRAINT merchant_payout_settings_merchant_fk FOREIGN KEY (merchant_id, ledger_id, currency) REFERENCES ledger.merchants(id, ledger_id, currency);


--
-- Name: merchant_payout_settings merchant_payout_settings_updated_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_payout_settings
    ADD CONSTRAINT merchant_payout_settings_updated_by_api_key_id_fkey FOREIGN KEY (updated_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: payout_events payout_events_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_events
    ADD CONSTRAINT payout_events_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: payout_events payout_events_payout_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_events
    ADD CONSTRAINT payout_events_payout_id_fkey FOREIGN KEY (payout_id) REFERENCES ledger.payouts(id);


--
-- Name: payout_files payout_files_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_files
    ADD CONSTRAINT payout_files_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: payout_files payout_files_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_files
    ADD CONSTRAINT payout_files_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: payout_files payout_files_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_files
    ADD CONSTRAINT payout_files_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: payout_items payout_items_payout_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_items
    ADD CONSTRAINT payout_items_payout_id_fkey FOREIGN KEY (payout_id) REFERENCES ledger.payouts(id);


--
-- Name: payout_items payout_items_source_transaction_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_items
    ADD CONSTRAINT payout_items_source_transaction_id_fkey FOREIGN KEY (source_transaction_id) REFERENCES ledger.ledger_transactions(id);


--
-- Name: payouts payouts_created_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_created_by_api_key_id_fkey FOREIGN KEY (created_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: payouts payouts_merchant_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_merchant_fk FOREIGN KEY (merchant_id, ledger_id, currency) REFERENCES ledger.merchants(id, ledger_id, currency);


--
-- Name: payouts payouts_outcome_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_outcome_by_api_key_id_fkey FOREIGN KEY (outcome_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: payouts payouts_payout_file_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_payout_file_id_fkey FOREIGN KEY (payout_file_id) REFERENCES ledger.payout_files(id);


--
-- Name: payouts payouts_reversal_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_reversal_fk FOREIGN KEY (reversal_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


--
-- Name: payouts payouts_transaction_fk; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payouts
    ADD CONSTRAINT payouts_transaction_fk FOREIGN KEY (payout_transaction_id, ledger_id) REFERENCES ledger.ledger_transactions(id, ledger_id);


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
-- Name: FUNCTION check_payout(p_payout_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT ALL ON FUNCTION ledger.check_payout(p_payout_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_payout_file(p_file_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT ALL ON FUNCTION ledger.check_payout_file(p_file_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_payout_file_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payout_file_row() FROM PUBLIC;


--
-- Name: FUNCTION check_payout_funded(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payout_funded() FROM PUBLIC;


--
-- Name: FUNCTION check_payout_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payout_row() FROM PUBLIC;


--
-- Name: FUNCTION check_payout_transaction(p_transaction_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT ALL ON FUNCTION ledger.check_payout_transaction(p_transaction_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_payout_transaction_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_payout_transaction_row() FROM PUBLIC;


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
-- Name: FUNCTION guard_merchant_payout_settings(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_merchant_payout_settings() FROM PUBLIC;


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
-- Name: FUNCTION guard_payout(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payout() FROM PUBLIC;


--
-- Name: FUNCTION guard_payout_item(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payout_item() FROM PUBLIC;


--
-- Name: FUNCTION guard_payout_record(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payout_record() FROM PUBLIC;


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
-- Name: TABLE accounts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.accounts TO ledgerline_app;


--
-- Name: TABLE account_balances_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.account_balances_view TO ledgerline_app;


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
-- Name: TABLE business_calendars_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.business_calendars_view TO ledgerline_app;


--
-- Name: TABLE calendar_holidays; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT,DELETE ON TABLE ledger.calendar_holidays TO ledgerline_app;


--
-- Name: TABLE calendar_holidays_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.calendar_holidays_view TO ledgerline_app;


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
-- Name: TABLE merchant_payable_movements_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.merchant_payable_movements_view TO ledgerline_app;


--
-- Name: TABLE merchant_payout_settings; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.schedule; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(schedule) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.weekly_day; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(weekly_day) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.calendar_code; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(calendar_code) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.payout_lag_business_days; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(payout_lag_business_days) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.minimum_payout_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(minimum_payout_minor) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.destination_token; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(destination_token) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.destination_last4; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(destination_last4) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.payouts_enabled; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(payouts_enabled) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.wallet_hold_business_days; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(wallet_hold_business_days) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.updated_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_by_api_key_id) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: TABLE merchants_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.merchants_view TO ledgerline_app;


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
-- Name: TABLE payout_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payout_events TO ledgerline_app;


--
-- Name: TABLE payout_files; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payout_files TO ledgerline_app;


--
-- Name: TABLE payout_items; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payout_items TO ledgerline_app;


--
-- Name: COLUMN payout_items.active; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(active) ON TABLE ledger.payout_items TO ledgerline_app;


--
-- Name: COLUMN payout_items.deactivated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(deactivated_at) ON TABLE ledger.payout_items TO ledgerline_app;


--
-- Name: TABLE payouts; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.reversal_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(reversal_transaction_id) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.payout_file_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(payout_file_id) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.return_reason; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(return_reason) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.outcome_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(outcome_by_api_key_id) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.submitted_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(submitted_at) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.paid_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(paid_at) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.returned_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(returned_at) ON TABLE ledger.payouts TO ledgerline_app;


--
-- Name: COLUMN payouts.canceled_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(canceled_at) ON TABLE ledger.payouts TO ledgerline_app;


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
-- Name: TABLE settled_items_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.settled_items_view TO ledgerline_app;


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
-- Name: TABLE transaction_entries_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.transaction_entries_view TO ledgerline_app;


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

\unrestrict oNjnRQropZVFG7vhgszTsY38pB3N7cWJutXLZV48KF61PgT3OI9zZt4hdw142wT

