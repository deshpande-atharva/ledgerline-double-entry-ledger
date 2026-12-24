--
-- PostgreSQL database dump
--

\restrict jKKfdAuvFXxIcG59V7hYGMYcPVBb1nfUAYR0jI2Yaq22hwkd0cIw68QXCdQfavQ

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
-- Name: processors; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.processors (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    code text NOT NULL,
    base_url text NOT NULL,
    currency character(3) NOT NULL,
    receivable_account_id uuid NOT NULL,
    priority integer NOT NULL,
    enabled boolean NOT NULL,
    created_by_api_key_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT processors_base_url_format CHECK (((base_url ~ '^https?://[^\s/?#]+(/[^\s?#]*)?$'::text) AND (length(base_url) <= 2048))),
    CONSTRAINT processors_code_format CHECK ((code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'::text)),
    CONSTRAINT processors_priority_non_negative CHECK ((priority >= 0))
);


ALTER TABLE ledger.processors OWNER TO ledgerline_owner;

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
dd6a4283-f7a1-43c3-baf0-ded16db8bcf2	DEBIT	t	0	0	0	0	0	2026-12-24 17:43:12.166683+00
8c7cdce1-9293-4b71-87b6-43606fb33d27	DEBIT	t	0	0	0	0	0	2026-12-24 17:43:12.166683+00
f75280ad-1f5c-4171-b585-7abcd5cdd528	DEBIT	t	0	0	0	0	0	2026-12-24 17:43:12.434975+00
8d7c604e-6778-4053-ad4e-08144ff8d601	CREDIT	t	0	10	0	0	1	2026-12-24 17:43:12.715574+00
afe35d7f-b56d-4ee0-9b91-e4eccb8caf1d	DEBIT	t	10	0	0	0	1	2026-12-24 17:43:12.715574+00
26d4f5e7-e179-4e65-a683-838387babdc9	CREDIT	t	0	900	0	300	6	2026-12-24 17:43:12.952182+00
a3a5f571-7e8e-4ab0-8a56-a93a6c841756	DEBIT	t	56500	4000	0	0	4	2026-12-24 17:43:13.006063+00
acb5838e-7fb4-4a17-b186-6cda0aaed65a	DEBIT	t	1084	0	0	0	1	2026-12-24 17:43:13.149812+00
791032d3-ed1c-4ea5-a0af-b56777b9dc5c	CREDIT	f	0	1084	0	0	1	2026-12-24 17:43:13.149812+00
9f1d5cf6-5f88-4bf1-9e0d-c5ab9b121379	DEBIT	t	0	1000	0	0	1	2026-12-24 17:43:13.149812+00
17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	DEBIT	t	15500	5000	0	0	5	2026-12-24 17:43:13.920373+00
fe1c9c74-6c32-4010-b394-e105e684010d	CREDIT	t	0	686	0	0	4	2026-12-24 17:43:14.273807+00
5f507389-c5ab-4a14-92fb-1cd9ab566c39	CREDIT	f	9900	57500	1100	0	18	2026-12-24 17:43:14.533156+00
76c2edc1-7fa1-476c-a941-3e4a29793ea8	CREDIT	t	6146	18960	0	800	13	2026-12-24 17:43:14.533156+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
371c629f-1691-473f-8b77-e3ee97bdd488	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-24 17:43:12.166683+00	\N	\N
44541f6d-fa41-4820-afaa-a99f951bb7b2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-24 17:43:12.166683+00	\N	\N
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-24 17:43:12.984108+00	2026-12-24 17:43:13.047615+00	63322e6e-07fb-4607-9e87-81997a11b9e4
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
a3a5f571-7e8e-4ab0-8a56-a93a6c841756	33e55c3e-71e9-4729-8d37-7283e49fe6ea	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-24 17:43:12.166683+00	\N
dd6a4283-f7a1-43c3-baf0-ded16db8bcf2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-24 17:43:12.166683+00	\N
8c7cdce1-9293-4b71-87b6-43606fb33d27	33e55c3e-71e9-4729-8d37-7283e49fe6ea	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-24 17:43:12.166683+00	\N
26d4f5e7-e179-4e65-a683-838387babdc9	33e55c3e-71e9-4729-8d37-7283e49fe6ea	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-24 17:43:12.166683+00	\N
5f507389-c5ab-4a14-92fb-1cd9ab566c39	33e55c3e-71e9-4729-8d37-7283e49fe6ea	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-24 17:43:12.166683+00	\N
fe1c9c74-6c32-4010-b394-e105e684010d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-24 17:43:12.166683+00	FEE_REVENUE
9f1d5cf6-5f88-4bf1-9e0d-c5ab9b121379	33e55c3e-71e9-4729-8d37-7283e49fe6ea	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-24 17:43:12.166683+00	FX_POSITION
8d7c604e-6778-4053-ad4e-08144ff8d601	33e55c3e-71e9-4729-8d37-7283e49fe6ea	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-24 17:43:12.166683+00	\N
afe35d7f-b56d-4ee0-9b91-e4eccb8caf1d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-24 17:43:12.166683+00	\N
76c2edc1-7fa1-476c-a941-3e4a29793ea8	33e55c3e-71e9-4729-8d37-7283e49fe6ea	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-24 17:43:12.300796+00	\N
17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-24 17:43:12.400231+00	\N
f75280ad-1f5c-4171-b585-7abcd5cdd528	33e55c3e-71e9-4729-8d37-7283e49fe6ea	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-24 17:43:12.434975+00	\N
791032d3-ed1c-4ea5-a0af-b56777b9dc5c	33e55c3e-71e9-4729-8d37-7283e49fe6ea	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-24 17:43:13.097722+00	\N
acb5838e-7fb4-4a17-b186-6cda0aaed65a	33e55c3e-71e9-4729-8d37-7283e49fe6ea	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-24 17:43:13.116953+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-24 17:43:06.851262+00	2026-12-24 17:43:06.851262+00
63322e6e-07fb-4607-9e87-81997a11b9e4	test-5bca8717-5eee-41f8-8977-c4bead252608	\\xe98846ab444893d03a6d905c3c48bce1cf18b728cb20b52546932fd270fe5755	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-24 17:43:11.894884+00	\N
\.


--
-- Data for Name: balance_rebuilds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.balance_rebuilds (id, ledger_id, mode, requested_by_api_key_id, started_at, finished_at, accounts_checked, differences, repaired_accounts) FROM stdin;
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
-- Data for Name: entries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.entries (id, transaction_id, ledger_id, account_id, currency, direction, amount_minor, status, effective_at, account_version, created_at) FROM stdin;
4b9fc6e0-0c18-492e-bb13-7bbe604af118	e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a	33e55c3e-71e9-4729-8d37-7283e49fe6ea	a3a5f571-7e8e-4ab0-8a56-a93a6c841756	USD	DEBIT	50000	POSTED	2026-12-24 17:43:12.545843+00	1	2026-12-24 17:43:12.533534+00
10cb6d46-16fe-44ea-a559-b1ba127fae64	e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	CREDIT	50000	POSTED	2026-12-24 17:43:12.545843+00	1	2026-12-24 17:43:12.533534+00
acb5caa7-9fa8-40af-a947-f89feb57cca0	20e0326e-1e14-4f47-b724-659bd2bd18eb	33e55c3e-71e9-4729-8d37-7283e49fe6ea	a3a5f571-7e8e-4ab0-8a56-a93a6c841756	USD	DEBIT	4000	POSTED	2026-12-24 17:43:12.616482+00	2	2026-12-24 17:43:12.609707+00
fc07eef9-ef2f-421e-b399-bfec0c9b3529	20e0326e-1e14-4f47-b724-659bd2bd18eb	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	CREDIT	4000	POSTED	2026-12-24 17:43:12.616482+00	2	2026-12-24 17:43:12.609707+00
d4b0c504-ca98-460c-9317-8209c9641abc	0c4c71de-3989-4d85-9cf6-f067373ae5f8	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	4000	POSTED	2026-12-24 17:43:12.673193+00	3	2026-12-24 17:43:12.662009+00
1fcf0b5c-82ce-4fdf-bc82-f9790d239c6d	0c4c71de-3989-4d85-9cf6-f067373ae5f8	33e55c3e-71e9-4729-8d37-7283e49fe6ea	a3a5f571-7e8e-4ab0-8a56-a93a6c841756	USD	CREDIT	4000	POSTED	2026-12-24 17:43:12.673193+00	3	2026-12-24 17:43:12.662009+00
a2efbe90-ff4a-40bd-be05-6b18d0e37e72	f582ded9-3fb6-48df-8033-7891802be3ab	33e55c3e-71e9-4729-8d37-7283e49fe6ea	afe35d7f-b56d-4ee0-9b91-e4eccb8caf1d	USD	DEBIT	10	POSTED	2026-12-24 17:43:12.723053+00	1	2026-12-24 17:43:12.715574+00
b99cac51-2bad-4d5d-9502-b423a6e6ff89	f582ded9-3fb6-48df-8033-7891802be3ab	33e55c3e-71e9-4729-8d37-7283e49fe6ea	8d7c604e-6778-4053-ad4e-08144ff8d601	USD	CREDIT	10	POSTED	2026-12-24 17:43:12.723053+00	1	2026-12-24 17:43:12.715574+00
6469a429-fa9a-4019-a83a-b1e5cdba81ca	c0fd7781-ac04-4df1-859d-81d775f033f7	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	1200	DISCARDED	2026-12-24 17:43:12.770983+00	4	2026-12-24 17:43:12.765232+00
4da48fb1-c6c5-4d65-96cd-185f6b3131b7	c0fd7781-ac04-4df1-859d-81d775f033f7	33e55c3e-71e9-4729-8d37-7283e49fe6ea	26d4f5e7-e179-4e65-a683-838387babdc9	USD	CREDIT	1200	DISCARDED	2026-12-24 17:43:12.770983+00	1	2026-12-24 17:43:12.765232+00
2bc10f43-e6ef-48a0-b3d1-8c8a99365144	8b19ae0e-a19c-4900-969c-29f8d2a83445	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	900	POSTED	2026-12-24 17:43:12.830978+00	6	2026-12-24 17:43:12.825058+00
e7628d13-87db-42a5-8fea-db05c97da2a8	8b19ae0e-a19c-4900-969c-29f8d2a83445	33e55c3e-71e9-4729-8d37-7283e49fe6ea	26d4f5e7-e179-4e65-a683-838387babdc9	USD	CREDIT	900	POSTED	2026-12-24 17:43:12.830978+00	3	2026-12-24 17:43:12.825058+00
1c76e9e3-18b7-4b8a-bb6d-43e4252880cf	071dd904-7a41-48fc-a79c-3f917c18adcd	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	700	DISCARDED	2026-12-24 17:43:12.889782+00	7	2026-12-24 17:43:12.884851+00
c8319555-ad86-4ebf-a01b-0476f3c1ecca	071dd904-7a41-48fc-a79c-3f917c18adcd	33e55c3e-71e9-4729-8d37-7283e49fe6ea	26d4f5e7-e179-4e65-a683-838387babdc9	USD	CREDIT	700	DISCARDED	2026-12-24 17:43:12.889782+00	4	2026-12-24 17:43:12.884851+00
18bccc4e-0832-4812-ac76-a47ea90afd06	f3a3035f-034b-4c7f-b30f-ccbcd9132c0e	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	300	PENDING	2026-12-24 17:43:12.956053+00	9	2026-12-24 17:43:12.952182+00
e33cac6c-37d5-44e7-b597-67798e18b5d1	f3a3035f-034b-4c7f-b30f-ccbcd9132c0e	33e55c3e-71e9-4729-8d37-7283e49fe6ea	26d4f5e7-e179-4e65-a683-838387babdc9	USD	CREDIT	300	PENDING	2026-12-24 17:43:12.956053+00	6	2026-12-24 17:43:12.952182+00
8dd78f57-8702-4807-997f-804bbf442c0a	98e5b0a1-e1f5-4b5e-be93-5e10086df7b7	33e55c3e-71e9-4729-8d37-7283e49fe6ea	a3a5f571-7e8e-4ab0-8a56-a93a6c841756	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-24 17:43:13.006063+00
2e5b68d8-dfe0-4036-a9e8-b7e0e8ab1d63	98e5b0a1-e1f5-4b5e-be93-5e10086df7b7	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-24 17:43:13.006063+00
40dee4a7-c87c-4029-b1e7-818752c8a448	8877934b-3c63-4d7b-b52c-b1f307508b70	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	1000	POSTED	2026-12-24 17:43:13.168215+00	11	2026-12-24 17:43:13.149812+00
9e01d317-923f-46ef-bfb8-0882d1429e6b	8877934b-3c63-4d7b-b52c-b1f307508b70	33e55c3e-71e9-4729-8d37-7283e49fe6ea	9f1d5cf6-5f88-4bf1-9e0d-c5ab9b121379	USD	CREDIT	1000	POSTED	2026-12-24 17:43:13.168215+00	1	2026-12-24 17:43:13.149812+00
38360fc9-51ab-442d-a3c1-ed6658f38def	8877934b-3c63-4d7b-b52c-b1f307508b70	33e55c3e-71e9-4729-8d37-7283e49fe6ea	acb5838e-7fb4-4a17-b186-6cda0aaed65a	EUR	DEBIT	1084	POSTED	2026-12-24 17:43:13.168215+00	1	2026-12-24 17:43:13.149812+00
46b56f03-a66c-4a1d-adaa-d56e7bc5183c	8877934b-3c63-4d7b-b52c-b1f307508b70	33e55c3e-71e9-4729-8d37-7283e49fe6ea	791032d3-ed1c-4ea5-a0af-b56777b9dc5c	EUR	CREDIT	1084	POSTED	2026-12-24 17:43:13.168215+00	1	2026-12-24 17:43:13.149812+00
1f9a4fbf-8e91-4c4d-b31a-2f58e7a29b7f	ba919e21-81d7-4608-8c1a-2a3a465e9ada	33e55c3e-71e9-4729-8d37-7283e49fe6ea	17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	USD	DEBIT	10000	POSTED	2026-12-24 17:43:13.435594+00	1	2026-12-24 17:43:13.423598+00
0432467d-971a-4f0d-a8b1-8818e55db290	ba919e21-81d7-4608-8c1a-2a3a465e9ada	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	CREDIT	9680	POSTED	2026-12-24 17:43:13.435594+00	1	2026-12-24 17:43:13.423598+00
7e4ad921-56cc-4339-8733-83f2a0bdbdec	ba919e21-81d7-4608-8c1a-2a3a465e9ada	33e55c3e-71e9-4729-8d37-7283e49fe6ea	fe1c9c74-6c32-4010-b394-e105e684010d	USD	CREDIT	320	POSTED	2026-12-24 17:43:13.435594+00	1	2026-12-24 17:43:13.423598+00
0b97e39f-c91f-4015-b151-bd82882f5fe4	901161a8-7c93-437d-84bd-f39593143dfa	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	DEBIT	3000	POSTED	2026-12-24 17:43:13.544796+00	2	2026-12-24 17:43:13.535325+00
64b16e26-1fa2-4102-8453-b4a2562eb559	901161a8-7c93-437d-84bd-f39593143dfa	33e55c3e-71e9-4729-8d37-7283e49fe6ea	17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	USD	CREDIT	3000	POSTED	2026-12-24 17:43:13.544796+00	2	2026-12-24 17:43:13.535325+00
41d6390d-b972-473e-aa9e-947e085f4f68	b31aded4-1713-441c-be44-17e9855c428d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	USD	DEBIT	2000	POSTED	2026-12-24 17:43:13.656341+00	3	2026-12-24 17:43:13.650992+00
3dce4ef4-08ed-4efa-80e5-adce9d23ca0b	b31aded4-1713-441c-be44-17e9855c428d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	CREDIT	1912	POSTED	2026-12-24 17:43:13.656341+00	3	2026-12-24 17:43:13.650992+00
34232228-7793-4fe4-b34a-631b3ab91802	b31aded4-1713-441c-be44-17e9855c428d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	fe1c9c74-6c32-4010-b394-e105e684010d	USD	CREDIT	88	POSTED	2026-12-24 17:43:13.656341+00	2	2026-12-24 17:43:13.650992+00
7fc2b84a-39e8-4c66-9624-3edede79cb84	64c8e619-1f8e-44e0-bc51-fa1604ddef24	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	DEBIT	2000	POSTED	2026-12-24 17:43:13.754298+00	4	2026-12-24 17:43:13.746846+00
00644408-6e5b-436f-833e-80df0827c01d	64c8e619-1f8e-44e0-bc51-fa1604ddef24	33e55c3e-71e9-4729-8d37-7283e49fe6ea	17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	USD	CREDIT	2000	POSTED	2026-12-24 17:43:13.754298+00	4	2026-12-24 17:43:13.746846+00
2ab81732-5a0b-46be-8bbc-54ee6412d418	5d37c12a-8488-4f6b-9ce9-9d8baacedb05	33e55c3e-71e9-4729-8d37-7283e49fe6ea	17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	USD	DEBIT	3500	POSTED	2026-12-24 17:43:13.927112+00	5	2026-12-24 17:43:13.920373+00
84813513-dccc-4513-8f8b-80c9df950fe6	5d37c12a-8488-4f6b-9ce9-9d8baacedb05	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	CREDIT	3368	POSTED	2026-12-24 17:43:13.927112+00	5	2026-12-24 17:43:13.920373+00
ff56eab1-1cf6-4ee4-bb98-c92a3560675e	5d37c12a-8488-4f6b-9ce9-9d8baacedb05	33e55c3e-71e9-4729-8d37-7283e49fe6ea	fe1c9c74-6c32-4010-b394-e105e684010d	USD	CREDIT	132	POSTED	2026-12-24 17:43:13.927112+00	3	2026-12-24 17:43:13.920373+00
c83cd955-c3e0-421e-82c8-f6122c6270cc	269e4dc9-252c-40c7-b527-caf4f1d61737	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	4000	DISCARDED	2026-12-24 17:43:14.251756+00	12	2026-12-24 17:43:14.241342+00
9eb3ab76-c8e4-4d0b-a4b4-9c36368dffa1	269e4dc9-252c-40c7-b527-caf4f1d61737	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	CREDIT	4000	DISCARDED	2026-12-24 17:43:14.251756+00	6	2026-12-24 17:43:14.241342+00
b6115ebd-a113-44cb-88d2-59e86005e36b	c22a2329-3abe-46de-9062-51fd3b92aa7b	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	4000	POSTED	2026-12-24 17:43:14.283192+00	14	2026-12-24 17:43:14.273807+00
4f5efcc8-9dd2-4ad0-b07d-7dbf4436fde7	c22a2329-3abe-46de-9062-51fd3b92aa7b	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	CREDIT	4000	POSTED	2026-12-24 17:43:14.283192+00	8	2026-12-24 17:43:14.273807+00
03385ab5-6322-4482-92f2-4c5d20c17e9f	bd51eeeb-bcc5-4570-800d-6efe1b2b39e2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	DEBIT	146	POSTED	2026-12-24 17:43:14.27765+00	9	2026-12-24 17:43:14.273807+00
bb3a4af5-2342-463d-b077-d0c33c454948	bd51eeeb-bcc5-4570-800d-6efe1b2b39e2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	fe1c9c74-6c32-4010-b394-e105e684010d	USD	CREDIT	146	POSTED	2026-12-24 17:43:14.27765+00	4	2026-12-24 17:43:14.273807+00
21ba055b-33b3-4c2f-b511-181e1fca68d4	df85c611-a671-4501-98e0-85ce1daa3f34	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	DEBIT	1000	POSTED	2026-12-24 17:43:14.373531+00	10	2026-12-24 17:43:14.366121+00
16d6d51e-8974-4399-8e30-41626b8d6127	df85c611-a671-4501-98e0-85ce1daa3f34	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	CREDIT	1000	POSTED	2026-12-24 17:43:14.373531+00	15	2026-12-24 17:43:14.366121+00
2fa030bc-9699-4604-884d-54abecd1953e	8417aaf3-df2d-4b0f-915d-56377a168bf2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	800	PENDING	2026-12-24 17:43:14.427286+00	16	2026-12-24 17:43:14.417696+00
dc7bbb29-2ceb-48f1-8914-9216d7e88d52	8417aaf3-df2d-4b0f-915d-56377a168bf2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	CREDIT	800	PENDING	2026-12-24 17:43:14.427286+00	11	2026-12-24 17:43:14.417696+00
b2e640a6-e9ed-451f-928d-3b33436c7a3d	27459ce1-f2b6-4428-9978-5f93e32c52db	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	DEBIT	600	DISCARDED	2026-12-24 17:43:14.481209+00	17	2026-12-24 17:43:14.471756+00
f8edbdc6-7599-4707-a0b4-b059c3c94bf1	27459ce1-f2b6-4428-9978-5f93e32c52db	33e55c3e-71e9-4729-8d37-7283e49fe6ea	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	CREDIT	600	DISCARDED	2026-12-24 17:43:14.481209+00	12	2026-12-24 17:43:14.471756+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-24 12:43:06.613618	13	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-24 12:43:06.667121	13	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-24 12:43:06.703609	55	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-24 12:43:06.782952	20	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-24 12:43:06.821509	6	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-24 12:43:06.843495	20	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-24 12:43:06.87797	24	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-24 12:43:06.918681	8	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-24 12:43:06.938812	21	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-24 12:43:06.973302	69	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-24 12:43:07.060135	39	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-24 12:43:07.119775	11	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-24 12:43:07.14373	3	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-24 12:43:07.157541	30	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-24 12:43:07.203178	103	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-24 12:43:07.330302	12	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-24 12:43:07.353862	13	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-24 12:43:07.380695	41	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-24 12:43:07.436581	24	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-24 12:43:07.474001	36	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
dfc15218-7d8c-4595-adb6-0fbc239b8696	33e55c3e-71e9-4729-8d37-7283e49fe6ea	8877934b-3c63-4d7b-b52c-b1f307508b70	5f507389-c5ab-4a14-92fb-1cd9ab566c39	791032d3-ed1c-4ea5-a0af-b56777b9dc5c	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.149812+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
a10946ba-75a2-4a61-9f85-d906e45c2b9b	33e55c3e-71e9-4729-8d37-7283e49fe6ea	c0fd7781-ac04-4df1-859d-81d775f033f7	5f507389-c5ab-4a14-92fb-1cd9ab566c39	26d4f5e7-e179-4e65-a683-838387babdc9	USD	1200	CAPTURED	900	8b19ae0e-a19c-4900-969c-29f8d2a83445	2026-12-25 17:43:12.742509+00	63322e6e-07fb-4607-9e87-81997a11b9e4	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:12.765232+00	2026-12-24 17:43:12.825058+00	\N
c8ab85a6-d608-48d5-8b0c-0a2c5bee246a	33e55c3e-71e9-4729-8d37-7283e49fe6ea	071dd904-7a41-48fc-a79c-3f917c18adcd	5f507389-c5ab-4a14-92fb-1cd9ab566c39	26d4f5e7-e179-4e65-a683-838387babdc9	USD	700	RELEASED	\N	\N	2026-12-25 17:43:12.871814+00	63322e6e-07fb-4607-9e87-81997a11b9e4	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:12.884851+00	2026-12-24 17:43:12.925101+00	\N
910758ac-8b6c-4c37-9927-595e40d40379	33e55c3e-71e9-4729-8d37-7283e49fe6ea	f3a3035f-034b-4c7f-b30f-ccbcd9132c0e	5f507389-c5ab-4a14-92fb-1cd9ab566c39	26d4f5e7-e179-4e65-a683-838387babdc9	USD	300	AUTHORIZED	\N	\N	2026-12-25 17:43:12.942143+00	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	2026-12-24 17:43:12.952182+00	\N	\N
1dcad49d-ec6f-47bf-9c38-9efb7996ba30	33e55c3e-71e9-4729-8d37-7283e49fe6ea	269e4dc9-252c-40c7-b527-caf4f1d61737	5f507389-c5ab-4a14-92fb-1cd9ab566c39	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	4000	CAPTURED	4000	c22a2329-3abe-46de-9062-51fd3b92aa7b	2026-12-31 17:43:14.250233+00	63322e6e-07fb-4607-9e87-81997a11b9e4	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.241342+00	2026-12-24 17:43:14.273807+00	PAYMENTS
a7deb7a5-35ca-42a4-8bdb-e58d7067a7b8	33e55c3e-71e9-4729-8d37-7283e49fe6ea	8417aaf3-df2d-4b0f-915d-56377a168bf2	5f507389-c5ab-4a14-92fb-1cd9ab566c39	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	800	AUTHORIZED	\N	\N	2026-12-31 17:43:14.425181+00	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	2026-12-24 17:43:14.417696+00	\N	PAYMENTS
4501263d-3fb3-4c62-9c7f-71d7fe5be959	33e55c3e-71e9-4729-8d37-7283e49fe6ea	27459ce1-f2b6-4428-9978-5f93e32c52db	5f507389-c5ab-4a14-92fb-1cd9ab566c39	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	600	RELEASED	\N	\N	2026-12-31 17:43:14.479064+00	63322e6e-07fb-4607-9e87-81997a11b9e4	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.471756+00	2026-12-24 17:43:14.533156+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
63322e6e-07fb-4607-9e87-81997a11b9e4	c95d861d-33d0-4107-970c-5c521efcfad6	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\x08390413076f68b5cac82c78166d34cfed0946e97d20183a454bf09310d1d7b6	e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a	201	{"id":"e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T17:43:12.545843Z","createdAt":"2026-12-24T17:43:12.533534Z","bookingSeq":1,"createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a","accountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T17:43:12.545843Z"},{"transactionId":"e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a","accountId":"a3a5f571-7e8e-4ab0-8a56-a93a6c841756","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T17:43:12.545843Z"}]}	2026-12-24 17:43:12.533534+00	2026-12-24 17:43:12.533534+00	POST_TRANSACTION	TRANSACTION	e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a	/v1/transactions/e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a
63322e6e-07fb-4607-9e87-81997a11b9e4	bb8eff7e-57f5-4f2f-86d2-1ffe3a74ec7e	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\xdcfc8741a56ab88ef6e7e4564d3cfe1c89808b53271132421902b2b2fc30772a	20e0326e-1e14-4f47-b724-659bd2bd18eb	201	{"id":"20e0326e-1e14-4f47-b724-659bd2bd18eb","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T17:43:12.616482Z","createdAt":"2026-12-24T17:43:12.609707Z","bookingSeq":2,"createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"20e0326e-1e14-4f47-b724-659bd2bd18eb","accountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-24T17:43:12.616482Z"},{"transactionId":"20e0326e-1e14-4f47-b724-659bd2bd18eb","accountId":"a3a5f571-7e8e-4ab0-8a56-a93a6c841756","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-24T17:43:12.616482Z"}]}	2026-12-24 17:43:12.609707+00	2026-12-24 17:43:12.609707+00	POST_TRANSACTION	TRANSACTION	20e0326e-1e14-4f47-b724-659bd2bd18eb	/v1/transactions/20e0326e-1e14-4f47-b724-659bd2bd18eb
63322e6e-07fb-4607-9e87-81997a11b9e4	1241221a-8b47-489d-899a-afdc04995c69	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\x2a66f7c4ab912d2e9eac2e81ce9a3f7bc7d8e956d679d8c6521cbe1a3fd5f0bd	0c4c71de-3989-4d85-9cf6-f067373ae5f8	201	{"id":"0c4c71de-3989-4d85-9cf6-f067373ae5f8","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","status":"POSTED","kind":"REVERSAL","description":"Reversal of 20e0326e-1e14-4f47-b724-659bd2bd18eb","externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T17:43:12.673193Z","createdAt":"2026-12-24T17:43:12.662009Z","bookingSeq":3,"createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","reversesTransactionId":"20e0326e-1e14-4f47-b724-659bd2bd18eb","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"0c4c71de-3989-4d85-9cf6-f067373ae5f8","accountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-24T17:43:12.673193Z"},{"transactionId":"0c4c71de-3989-4d85-9cf6-f067373ae5f8","accountId":"a3a5f571-7e8e-4ab0-8a56-a93a6c841756","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-24T17:43:12.673193Z"}]}	2026-12-24 17:43:12.662009+00	2026-12-24 17:43:12.662009+00	REVERSE_TRANSACTION	TRANSACTION	0c4c71de-3989-4d85-9cf6-f067373ae5f8	/v1/transactions/0c4c71de-3989-4d85-9cf6-f067373ae5f8
63322e6e-07fb-4607-9e87-81997a11b9e4	88b36f72-b83a-431b-930b-62e3acd374d1	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\x02c6adf6e31e7782bd25dffbb3aa8ca952a898a1283da7d67eb6e6b6af727b43	f582ded9-3fb6-48df-8033-7891802be3ab	201	{"id":"f582ded9-3fb6-48df-8033-7891802be3ab","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-24T17:43:12.723053Z","createdAt":"2026-12-24T17:43:12.715574Z","bookingSeq":4,"createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","reversesTransactionId":null,"adjustsTransactionId":"20e0326e-1e14-4f47-b724-659bd2bd18eb","reason":"bank fee correction","entries":[{"transactionId":"f582ded9-3fb6-48df-8033-7891802be3ab","accountId":"8d7c604e-6778-4053-ad4e-08144ff8d601","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T17:43:12.723053Z"},{"transactionId":"f582ded9-3fb6-48df-8033-7891802be3ab","accountId":"afe35d7f-b56d-4ee0-9b91-e4eccb8caf1d","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-24T17:43:12.723053Z"}]}	2026-12-24 17:43:12.715574+00	2026-12-24 17:43:12.715574+00	POST_TRANSACTION	TRANSACTION	f582ded9-3fb6-48df-8033-7891802be3ab	/v1/transactions/f582ded9-3fb6-48df-8033-7891802be3ab
63322e6e-07fb-4607-9e87-81997a11b9e4	e21d02fb-a8bf-472a-bfc0-201dba4f1d71	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\x299fbe5140c13c5b24223e3f583554057b6a3337f180f6ba212192ff435c2c8d	c0fd7781-ac04-4df1-859d-81d775f033f7	201	{"id":"a10946ba-75a2-4a61-9f85-d906e45c2b9b","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","state":"AUTHORIZED","sourceAccountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","destinationAccountId":"26d4f5e7-e179-4e65-a683-838387babdc9","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"c0fd7781-ac04-4df1-859d-81d775f033f7","captureTransactionId":null,"expiresAt":"2026-12-25T17:43:12.742509Z","createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","closedBy":null,"createdAt":"2026-12-24T17:43:12.765232Z","closedAt":null}	2026-12-24 17:43:12.765232+00	2026-12-24 17:43:12.765232+00	AUTHORIZE_HOLD	HOLD	a10946ba-75a2-4a61-9f85-d906e45c2b9b	/v1/holds/a10946ba-75a2-4a61-9f85-d906e45c2b9b
63322e6e-07fb-4607-9e87-81997a11b9e4	c6cc1f76-2e80-4161-b2d2-ee3d99788585	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\xb46e423005a993db1237369016aff2a9cdf4ee8fca59c823110816b2f152e696	8b19ae0e-a19c-4900-969c-29f8d2a83445	200	{"id":"a10946ba-75a2-4a61-9f85-d906e45c2b9b","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","state":"CAPTURED","sourceAccountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","destinationAccountId":"26d4f5e7-e179-4e65-a683-838387babdc9","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"c0fd7781-ac04-4df1-859d-81d775f033f7","captureTransactionId":"8b19ae0e-a19c-4900-969c-29f8d2a83445","expiresAt":"2026-12-25T17:43:12.742509Z","createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","closedBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","createdAt":"2026-12-24T17:43:12.765232Z","closedAt":"2026-12-24T17:43:12.825058Z"}	2026-12-24 17:43:12.825058+00	2026-12-24 17:43:12.825058+00	CAPTURE_HOLD	HOLD	a10946ba-75a2-4a61-9f85-d906e45c2b9b	/v1/holds/a10946ba-75a2-4a61-9f85-d906e45c2b9b
63322e6e-07fb-4607-9e87-81997a11b9e4	5b0d3fb3-d934-48b1-b205-3e36d0b2a2a6	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\xd43f02c11c67d2a78107ae4798e0b59c3a8e0b9475d241f635c96d5d339faa68	071dd904-7a41-48fc-a79c-3f917c18adcd	201	{"id":"c8ab85a6-d608-48d5-8b0c-0a2c5bee246a","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","state":"AUTHORIZED","sourceAccountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","destinationAccountId":"26d4f5e7-e179-4e65-a683-838387babdc9","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"071dd904-7a41-48fc-a79c-3f917c18adcd","captureTransactionId":null,"expiresAt":"2026-12-25T17:43:12.871814Z","createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","closedBy":null,"createdAt":"2026-12-24T17:43:12.884851Z","closedAt":null}	2026-12-24 17:43:12.884851+00	2026-12-24 17:43:12.884851+00	AUTHORIZE_HOLD	HOLD	c8ab85a6-d608-48d5-8b0c-0a2c5bee246a	/v1/holds/c8ab85a6-d608-48d5-8b0c-0a2c5bee246a
63322e6e-07fb-4607-9e87-81997a11b9e4	4e7f810b-f8bf-4bf1-8e6b-1f1b03027846	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\xdc9ef7281351cc619c450f0a1dc3177c1937b52b35fd6278aae118f28aa35172	\N	200	{"id":"c8ab85a6-d608-48d5-8b0c-0a2c5bee246a","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","state":"RELEASED","sourceAccountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","destinationAccountId":"26d4f5e7-e179-4e65-a683-838387babdc9","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"071dd904-7a41-48fc-a79c-3f917c18adcd","captureTransactionId":null,"expiresAt":"2026-12-25T17:43:12.871814Z","createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","closedBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","createdAt":"2026-12-24T17:43:12.884851Z","closedAt":"2026-12-24T17:43:12.925101Z"}	2026-12-24 17:43:12.925101+00	2026-12-24 17:43:12.925101+00	RELEASE_HOLD	HOLD	c8ab85a6-d608-48d5-8b0c-0a2c5bee246a	/v1/holds/c8ab85a6-d608-48d5-8b0c-0a2c5bee246a
63322e6e-07fb-4607-9e87-81997a11b9e4	c60522d6-94aa-4d18-b09e-1895bf60c222	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\x17482cf07d7f4e027f4d2487eb172b50c2acb3bfdd62abcc7f078cccbd8f608c	f3a3035f-034b-4c7f-b30f-ccbcd9132c0e	201	{"id":"910758ac-8b6c-4c37-9927-595e40d40379","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","state":"AUTHORIZED","sourceAccountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","destinationAccountId":"26d4f5e7-e179-4e65-a683-838387babdc9","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"f3a3035f-034b-4c7f-b30f-ccbcd9132c0e","captureTransactionId":null,"expiresAt":"2026-12-25T17:43:12.942143Z","createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","closedBy":null,"createdAt":"2026-12-24T17:43:12.952182Z","closedAt":null}	2026-12-24 17:43:12.952182+00	2026-12-24 17:43:12.952182+00	AUTHORIZE_HOLD	HOLD	910758ac-8b6c-4c37-9927-595e40d40379	/v1/holds/910758ac-8b6c-4c37-9927-595e40d40379
63322e6e-07fb-4607-9e87-81997a11b9e4	d71beb9c-6532-4e9c-8592-dba88fcd7514	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\xa6137919f7292154cc9c1849b6dcac95b8cdeac6cf2da9e1ac4b21abb3f105e5	98e5b0a1-e1f5-4b5e-be93-5e10086df7b7	201	{"id":"98e5b0a1-e1f5-4b5e-be93-5e10086df7b7","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-24T17:43:13.006063Z","bookingSeq":9,"createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"98e5b0a1-e1f5-4b5e-be93-5e10086df7b7","accountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"98e5b0a1-e1f5-4b5e-be93-5e10086df7b7","accountId":"a3a5f571-7e8e-4ab0-8a56-a93a6c841756","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-24 17:43:13.006063+00	2026-12-24 17:43:13.006063+00	POST_TRANSACTION	TRANSACTION	98e5b0a1-e1f5-4b5e-be93-5e10086df7b7	/v1/transactions/98e5b0a1-e1f5-4b5e-be93-5e10086df7b7
63322e6e-07fb-4607-9e87-81997a11b9e4	54b88933-4b37-4028-bfaf-38fb6cd32516	33e55c3e-71e9-4729-8d37-7283e49fe6ea	\\x281a4e6f51a37ebbda648bca9d992ec766bfbcd1b840cf8389606f4a4acabfb2	8877934b-3c63-4d7b-b52c-b1f307508b70	201	{"id":"dfc15218-7d8c-4595-adb6-0fbc239b8696","ledgerId":"33e55c3e-71e9-4729-8d37-7283e49fe6ea","transactionId":"8877934b-3c63-4d7b-b52c-b1f307508b70","sourceAccountId":"5f507389-c5ab-4a14-92fb-1cd9ab566c39","targetAccountId":"791032d3-ed1c-4ea5-a0af-b56777b9dc5c","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"63322e6e-07fb-4607-9e87-81997a11b9e4","createdAt":"2026-12-24T17:43:13.149812Z"}	2026-12-24 17:43:13.149812+00	2026-12-24 17:43:13.149812+00	CONVERT_FX	FX_CONVERSION	dfc15218-7d8c-4595-adb6-0fbc239b8696	/v1/fx-conversions/dfc15218-7d8c-4595-adb6-0fbc239b8696
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason) FROM stdin;
e9a4f2d4-d3cf-433c-8d6d-f2ebbfc2851a	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	transfer	2026-12-24 17:43:12.545843+00	2026-12-24 17:43:12.533534+00	1	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	STANDARD	\N	\N	\N
20e0326e-1e14-4f47-b724-659bd2bd18eb	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	transfer	2026-12-24 17:43:12.616482+00	2026-12-24 17:43:12.609707+00	2	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	STANDARD	\N	\N	\N
0c4c71de-3989-4d85-9cf6-f067373ae5f8	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Reversal of 20e0326e-1e14-4f47-b724-659bd2bd18eb	2026-12-24 17:43:12.673193+00	2026-12-24 17:43:12.662009+00	3	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	REVERSAL	20e0326e-1e14-4f47-b724-659bd2bd18eb	\N	\N
f582ded9-3fb6-48df-8033-7891802be3ab	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	\N	2026-12-24 17:43:12.723053+00	2026-12-24 17:43:12.715574+00	4	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	ADJUSTMENT	\N	20e0326e-1e14-4f47-b724-659bd2bd18eb	bank fee correction
c0fd7781-ac04-4df1-859d-81d775f033f7	33e55c3e-71e9-4729-8d37-7283e49fe6ea	ARCHIVED	\N	2026-12-24 17:43:12.770983+00	2026-12-24 17:43:12.765232+00	5	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
8b19ae0e-a19c-4900-969c-29f8d2a83445	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Capture of hold a10946ba-75a2-4a61-9f85-d906e45c2b9b	2026-12-24 17:43:12.830978+00	2026-12-24 17:43:12.825058+00	6	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_CAPTURE	\N	\N	\N
071dd904-7a41-48fc-a79c-3f917c18adcd	33e55c3e-71e9-4729-8d37-7283e49fe6ea	ARCHIVED	\N	2026-12-24 17:43:12.889782+00	2026-12-24 17:43:12.884851+00	7	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
f3a3035f-034b-4c7f-b30f-ccbcd9132c0e	33e55c3e-71e9-4729-8d37-7283e49fe6ea	PENDING	\N	2026-12-24 17:43:12.956053+00	2026-12-24 17:43:12.952182+00	8	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
98e5b0a1-e1f5-4b5e-be93-5e10086df7b7	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-24 17:43:13.006063+00	9	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	STANDARD	\N	\N	\N
8877934b-3c63-4d7b-b52c-b1f307508b70	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	\N	2026-12-24 17:43:13.168215+00	2026-12-24 17:43:13.149812+00	10	63322e6e-07fb-4607-9e87-81997a11b9e4	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N
ba919e21-81d7-4608-8c1a-2a3a465e9ada	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Capture of payment 709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	2026-12-24 17:43:13.435594+00	2026-12-24 17:43:13.423598+00	11	00000000-0000-0000-0000-000000000000	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
901161a8-7c93-437d-84bd-f39593143dfa	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Refund 2d0b70d6-fcb1-4058-be97-e03702a8252e of payment 709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	2026-12-24 17:43:13.544796+00	2026-12-24 17:43:13.535325+00	12	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	REFUND	\N	\N	\N
b31aded4-1713-441c-be44-17e9855c428d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Capture of payment ed0d01ef-88cc-4659-bb1b-249e8d81f265	2026-12-24 17:43:13.656341+00	2026-12-24 17:43:13.650992+00	13	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
64c8e619-1f8e-44e0-bc51-fa1604ddef24	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Refund 8eb4f112-db7a-49fc-a07f-b11e83a93ce8 of payment ed0d01ef-88cc-4659-bb1b-249e8d81f265	2026-12-24 17:43:13.754298+00	2026-12-24 17:43:13.746846+00	14	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	REFUND	\N	\N	\N
5d37c12a-8488-4f6b-9ce9-9d8baacedb05	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Capture of payment f47e6ca3-f91e-4ee8-be4f-0c3547538133	2026-12-24 17:43:13.927112+00	2026-12-24 17:43:13.920373+00	15	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
269e4dc9-252c-40c7-b527-caf4f1d61737	33e55c3e-71e9-4729-8d37-7283e49fe6ea	ARCHIVED	Payment 5993fc63-7ce5-4c72-b708-1cc3feb6e75d	2026-12-24 17:43:14.251756+00	2026-12-24 17:43:14.241342+00	16	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
c22a2329-3abe-46de-9062-51fd3b92aa7b	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Capture of hold 1dcad49d-ec6f-47bf-9c38-9efb7996ba30	2026-12-24 17:43:14.283192+00	2026-12-24 17:43:14.273807+00	17	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_CAPTURE	\N	\N	\N
bd51eeeb-bcc5-4570-800d-6efe1b2b39e2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Fee of hold capture 1dcad49d-ec6f-47bf-9c38-9efb7996ba30	2026-12-24 17:43:14.27765+00	2026-12-24 17:43:14.273807+00	18	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	PAYMENT_FEE	\N	\N	\N
df85c611-a671-4501-98e0-85ce1daa3f34	33e55c3e-71e9-4729-8d37-7283e49fe6ea	POSTED	Refund b2c9ff60-cf5d-4abd-bdeb-e90e58c9a9a5 of payment 5993fc63-7ce5-4c72-b708-1cc3feb6e75d	2026-12-24 17:43:14.373531+00	2026-12-24 17:43:14.366121+00	19	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	REFUND	\N	\N	\N
8417aaf3-df2d-4b0f-915d-56377a168bf2	33e55c3e-71e9-4729-8d37-7283e49fe6ea	PENDING	Payment 535833c2-cf12-46a3-932d-f5d1e578a300	2026-12-24 17:43:14.427286+00	2026-12-24 17:43:14.417696+00	20	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
27459ce1-f2b6-4428-9978-5f93e32c52db	33e55c3e-71e9-4729-8d37-7283e49fe6ea	ARCHIVED	Payment dae9c80a-8eec-446d-bacd-5688b0611036	2026-12-24 17:43:14.481209+00	2026-12-24 17:43:14.471756+00	21	63322e6e-07fb-4607-9e87-81997a11b9e4	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
33e55c3e-71e9-4729-8d37-7283e49fe6ea	ledger-8d6b1fec-e22a-4529-b967-9ba17a057c63	USD	2026-12-24 17:43:12.166683+00
\.


--
-- Data for Name: merchants; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchants (id, ledger_id, code, name, currency, payable_account_id, fee_bps, fee_fixed_minor, created_by_api_key_id, created_at) FROM stdin;
dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	33e55c3e-71e9-4729-8d37-7283e49fe6ea	M1	Merchant one	USD	76c2edc1-7fa1-476c-a941-3e4a29793ea8	290	30	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:12.300796+00
\.


--
-- Data for Name: payment_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_attempts (id, payment_id, processor_id, operation, request_kind, processor_idempotency_key, attempt_no, amount_minor, sent_at, completed_at, outcome, http_status, error_class, latency_ms, created_at, refund_id) FROM stdin;
98d1ee9a-a761-43a0-a736-e76c3e6808df	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	AUTHORIZE	SEND	pay_709e3bbc-ea34-4ec9-9446-1d5dbdaa1831_authorize_1	1	10000	2026-12-24 17:43:13.283189+00	2026-12-24 17:43:13.374381+00	SUCCEEDED	\N	CALLBACK	0	2026-12-24 17:43:13.226226+00	\N
251b4340-6c10-4556-981e-94662ea537c6	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	CAPTURE	SEND	pay_709e3bbc-ea34-4ec9-9446-1d5dbdaa1831_capture_1	2	10000	2026-12-24 17:43:13.41459+00	2026-12-24 17:43:13.427534+00	SUCCEEDED	200	\N	2	2026-12-24 17:43:13.406149+00	\N
cb9e8b14-4b70-42b6-8ca2-adce862191a8	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	REFUND	SEND	pay_709e3bbc-ea34-4ec9-9446-1d5dbdaa1831_refund_2d0b70d6-fcb1-4058-be97-e03702a8252e_1	3	3000	2026-12-24 17:43:13.520118+00	2026-12-24 17:43:13.539989+00	SUCCEEDED	200	\N	1	2026-12-24 17:43:13.51456+00	2d0b70d6-fcb1-4058-be97-e03702a8252e
98685748-e620-423b-8ae0-9ae87eb1b908	ed0d01ef-88cc-4659-bb1b-249e8d81f265	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	AUTHORIZE	SEND	pay_ed0d01ef-88cc-4659-bb1b-249e8d81f265_authorize_1	1	2000	2026-12-24 17:43:13.618066+00	2026-12-24 17:43:13.629648+00	SUCCEEDED	200	\N	1	2026-12-24 17:43:13.605584+00	\N
f97ad916-49fd-4ba4-9781-4e5fe8999fd7	ed0d01ef-88cc-4659-bb1b-249e8d81f265	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	CAPTURE	SEND	pay_ed0d01ef-88cc-4659-bb1b-249e8d81f265_capture_1	2	2000	2026-12-24 17:43:13.643455+00	2026-12-24 17:43:13.653354+00	SUCCEEDED	200	\N	1	2026-12-24 17:43:13.637151+00	\N
1234e251-0843-4603-a560-2102f212c6c0	ed0d01ef-88cc-4659-bb1b-249e8d81f265	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	REFUND	SEND	pay_ed0d01ef-88cc-4659-bb1b-249e8d81f265_refund_8eb4f112-db7a-49fc-a07f-b11e83a93ce8_1	3	2000	2026-12-24 17:43:13.726143+00	2026-12-24 17:43:13.750491+00	SUCCEEDED	200	\N	2	2026-12-24 17:43:13.720883+00	8eb4f112-db7a-49fc-a07f-b11e83a93ce8
80652939-c513-411a-8c11-572dc0a2f88a	f47e6ca3-f91e-4ee8-be4f-0c3547538133	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	AUTHORIZE	SEND	pay_f47e6ca3-f91e-4ee8-be4f-0c3547538133_authorize_1	1	5000	2026-12-24 17:43:13.828894+00	2026-12-24 17:43:13.842102+00	SUCCEEDED	200	\N	2	2026-12-24 17:43:13.815288+00	\N
a6377d4e-5d30-4374-9dbb-d76b54365c9e	f47e6ca3-f91e-4ee8-be4f-0c3547538133	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	CAPTURE	SEND	pay_f47e6ca3-f91e-4ee8-be4f-0c3547538133_capture_1	2	3500	2026-12-24 17:43:13.910358+00	2026-12-24 17:43:13.92284+00	SUCCEEDED	200	\N	2	2026-12-24 17:43:13.900929+00	\N
779f6b62-ceab-4901-a919-e477f85d0ae5	25eb75f8-0946-4b87-bb7b-26efccb62bae	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	AUTHORIZE	SEND	pay_25eb75f8-0946-4b87-bb7b-26efccb62bae_authorize_1	1	1500	2026-12-24 17:43:14.002858+00	2026-12-24 17:43:14.012481+00	SUCCEEDED	200	\N	1	2026-12-24 17:43:13.991317+00	\N
03fca753-c5b3-420f-8f84-eb915d7c25ca	25eb75f8-0946-4b87-bb7b-26efccb62bae	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	CANCEL	SEND	pay_25eb75f8-0946-4b87-bb7b-26efccb62bae_cancel_1	2	\N	2026-12-24 17:43:14.067922+00	2026-12-24 17:43:14.079814+00	SUCCEEDED	200	\N	2	2026-12-24 17:43:14.061357+00	\N
c42ffe9d-05be-466e-8b62-dae047d95729	bba4fdfe-daff-415e-ac0c-76e7617de308	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	AUTHORIZE	SEND	pay_bba4fdfe-daff-415e-ac0c-76e7617de308_authorize_1	1	6000	2026-12-24 17:43:14.133079+00	2026-12-24 17:43:14.141715+00	SUCCEEDED	200	\N	1	2026-12-24 17:43:14.123545+00	\N
d43645e1-7d1c-40fe-a82a-922f695df5fc	4bd0945d-b6c1-479a-9f01-1aa468c3c1c1	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	AUTHORIZE	SEND	pay_4bd0945d-b6c1-479a-9f01-1aa468c3c1c1_authorize_1	1	2000	2026-12-24 17:43:14.191223+00	2026-12-24 17:43:14.204063+00	DECLINED	200	\N	1	2026-12-24 17:43:14.181766+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
4be54dbf-84b6-4dfb-b567-bd65d5a33589	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.226226+00
e926242c-b9ed-4d82-a557-041b8aa8effe	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	98d1ee9a-a761-43a0-a736-e76c3e6808df	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.226226+00
53b1ccd8-e78f-4563-b232-9dec86e0b499	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	98d1ee9a-a761-43a0-a736-e76c3e6808df	00000000-0000-0000-0000-000000000000	2026-12-24 17:43:13.354677+00
de593ec3-3c08-4c67-bd86-b59db4e384bb	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	251b4340-6c10-4556-981e-94662ea537c6	00000000-0000-0000-0000-000000000000	2026-12-24 17:43:13.406149+00
061b0344-e551-4cbb-b7c4-52a90f3028a3	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	251b4340-6c10-4556-981e-94662ea537c6	00000000-0000-0000-0000-000000000000	2026-12-24 17:43:13.423598+00
9018786e-7b0c-4795-990a-86db47270ca4	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	6	CAPTURED	CAPTURED	REFUND_SENT	cb9e8b14-4b70-42b6-8ca2-adce862191a8	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.51456+00
92b9f932-bee7-4397-9bb2-613e4091572a	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	cb9e8b14-4b70-42b6-8ca2-adce862191a8	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.535325+00
741e4a7d-f132-40a5-ba24-41616c44688f	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.605584+00
71189afc-bea4-441a-9824-e53eb7349cda	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	98685748-e620-423b-8ae0-9ae87eb1b908	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.605584+00
ece59625-f3a2-4d46-ba34-fba8f7a2ff1c	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	98685748-e620-423b-8ae0-9ae87eb1b908	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.626341+00
13c06e55-8c60-4d92-98d8-9a8a806fafe0	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	f97ad916-49fd-4ba4-9781-4e5fe8999fd7	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.637151+00
80f62402-c2dd-412c-9084-96ecf902b600	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	f97ad916-49fd-4ba4-9781-4e5fe8999fd7	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.650992+00
c9002fb1-170b-4f5f-8faa-33bd1593f79b	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	6	CAPTURED	CAPTURED	REFUND_SENT	1234e251-0843-4603-a560-2102f212c6c0	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.720883+00
342d3a8a-9565-4add-93d1-429508462143	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	1234e251-0843-4603-a560-2102f212c6c0	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.746846+00
3a790b25-24c0-4178-aa5b-05ada16c30cd	f47e6ca3-f91e-4ee8-be4f-0c3547538133	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.815288+00
c8cf7012-e9eb-4def-93f9-069caff48fb8	f47e6ca3-f91e-4ee8-be4f-0c3547538133	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	80652939-c513-411a-8c11-572dc0a2f88a	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.815288+00
e9693da4-7b18-4a43-804d-f3865df7478e	f47e6ca3-f91e-4ee8-be4f-0c3547538133	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	80652939-c513-411a-8c11-572dc0a2f88a	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.839523+00
b9f69eee-63ff-4150-ae9f-f1f739fc73a3	f47e6ca3-f91e-4ee8-be4f-0c3547538133	33e55c3e-71e9-4729-8d37-7283e49fe6ea	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	a6377d4e-5d30-4374-9dbb-d76b54365c9e	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.900929+00
052e311e-c529-4274-8a42-9a74088d582a	f47e6ca3-f91e-4ee8-be4f-0c3547538133	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	a6377d4e-5d30-4374-9dbb-d76b54365c9e	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.920373+00
4de766dd-f76a-47d3-aea7-5d096b4ad2e0	25eb75f8-0946-4b87-bb7b-26efccb62bae	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.991317+00
086df862-0210-45c2-a8a8-ea304406fd3c	25eb75f8-0946-4b87-bb7b-26efccb62bae	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	779f6b62-ceab-4901-a919-e477f85d0ae5	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.991317+00
9e698a79-7766-409e-91d0-1e34cdf6b375	25eb75f8-0946-4b87-bb7b-26efccb62bae	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	779f6b62-ceab-4901-a919-e477f85d0ae5	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.010272+00
b90feff3-30bc-45aa-b2a8-a098eada6e0b	25eb75f8-0946-4b87-bb7b-26efccb62bae	33e55c3e-71e9-4729-8d37-7283e49fe6ea	4	AUTHORIZED	CANCELING	CANCEL_SENT	03fca753-c5b3-420f-8f84-eb915d7c25ca	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.061357+00
bcfe7105-5990-4a76-a19f-582ef0727774	25eb75f8-0946-4b87-bb7b-26efccb62bae	33e55c3e-71e9-4729-8d37-7283e49fe6ea	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	03fca753-c5b3-420f-8f84-eb915d7c25ca	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.07683+00
a3fc597e-cd98-41a8-bf3a-ac451b017009	bba4fdfe-daff-415e-ac0c-76e7617de308	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.123545+00
2089e713-c765-42b8-a9c5-6d0125b06721	bba4fdfe-daff-415e-ac0c-76e7617de308	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	c42ffe9d-05be-466e-8b62-dae047d95729	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.123545+00
965fb555-364d-4fa2-b75b-087280c126c0	bba4fdfe-daff-415e-ac0c-76e7617de308	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	c42ffe9d-05be-466e-8b62-dae047d95729	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.139677+00
31c6fe4f-f19c-488f-8598-42a18ba8baac	4bd0945d-b6c1-479a-9f01-1aa468c3c1c1	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.181766+00
ba84f72c-c326-4491-b3b9-0ff65b874308	4bd0945d-b6c1-479a-9f01-1aa468c3c1c1	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	d43645e1-7d1c-40fe-a82a-922f695df5fc	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.181766+00
98d309ab-8a67-499d-8c23-72204c7d4a14	4bd0945d-b6c1-479a-9f01-1aa468c3c1c1	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	d43645e1-7d1c-40fe-a82a-922f695df5fc	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.201417+00
55ec9099-67a0-4be8-943a-b5cd6e15cb4f	5993fc63-7ce5-4c72-b708-1cc3feb6e75d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.241342+00
502ab95c-28ec-4444-a7f5-a61b01fb9a3d	5993fc63-7ce5-4c72-b708-1cc3feb6e75d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.241342+00
48c95c07-5dca-46af-9af9-2596c5a25d6a	5993fc63-7ce5-4c72-b708-1cc3feb6e75d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.273807+00
ed07107f-78eb-48ef-9ba9-10bb1e9860de	5993fc63-7ce5-4c72-b708-1cc3feb6e75d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.366121+00
2a7a9e89-7eaa-4abd-803a-2a721337b4d6	535833c2-cf12-46a3-932d-f5d1e578a300	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.417696+00
9106d642-b91b-4000-89d4-5a0765d005bb	535833c2-cf12-46a3-932d-f5d1e578a300	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.417696+00
039890e4-9f2e-4d2a-abed-a7e9f1668332	dae9c80a-8eec-446d-bacd-5688b0611036	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1	\N	CREATED	CREATED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.471756+00
76c0b129-bd00-49ea-95a4-b0c9cc80bdad	dae9c80a-8eec-446d-bacd-5688b0611036	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.471756+00
07cf18d6-e96d-4da0-bbbd-8b8cbd84a7ac	dae9c80a-8eec-446d-bacd-5688b0611036	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.533156+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
63322e6e-07fb-4607-9e87-81997a11b9e4	aa204bc9-20d8-4b20-91c0-94ade2b992db	CREATE_PAYMENT	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	\\xf184bc669a1863ce55b38b47f7803c2169397e522130eb8d16968a64270faf5a	2026-12-24 17:43:13.226226+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	7bee346d-9d94-4623-8711-63dfb50b3eae	REFUND_PAYMENT	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	\\x1e98e94e1bde1d27f9a0d0042329b513acad3758955375a3b8efcdbb2560ec5d	2026-12-24 17:43:13.51456+00	2d0b70d6-fcb1-4058-be97-e03702a8252e
63322e6e-07fb-4607-9e87-81997a11b9e4	5b9733cc-f6a9-480b-bbd4-a6d53710f0a8	CREATE_PAYMENT	ed0d01ef-88cc-4659-bb1b-249e8d81f265	\\x09cbf85906b6071b50cb1b5e27b16d0c4c6f85fb3a64b1de76b7ba0a039eb7a6	2026-12-24 17:43:13.605584+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	b737cc83-90aa-4113-8f76-11e777932895	REFUND_PAYMENT	ed0d01ef-88cc-4659-bb1b-249e8d81f265	\\x6f57b7e1e1081a7b37cdec366ccd5e5694fa5abe55cd2550c2dd9c291a0656e8	2026-12-24 17:43:13.720883+00	8eb4f112-db7a-49fc-a07f-b11e83a93ce8
63322e6e-07fb-4607-9e87-81997a11b9e4	eff6e1c4-0104-482b-8f2b-fa1317e6a3e4	CREATE_PAYMENT	f47e6ca3-f91e-4ee8-be4f-0c3547538133	\\x658a563212a50225bb979223c7edd97691b44e7499f19662217544a4250c722a	2026-12-24 17:43:13.815288+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	0ee3a93f-831c-4cd9-9422-b7da8ce563ec	CAPTURE_PAYMENT	f47e6ca3-f91e-4ee8-be4f-0c3547538133	\\x45e47e8ac4065d7733b92a79a7671a8c8509554a9eed74763c4c5d589deddb0f	2026-12-24 17:43:13.900929+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	d9f93b93-5b27-450d-9c10-771da9eb24e8	CREATE_PAYMENT	25eb75f8-0946-4b87-bb7b-26efccb62bae	\\x6bee7b47e5f6a27c3765ebf39df23d0b9dca13a853fbefe640315c6a59c2eabb	2026-12-24 17:43:13.991317+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	ac1c7f8d-b029-4810-a537-dde974e2ec7f	CANCEL_PAYMENT	25eb75f8-0946-4b87-bb7b-26efccb62bae	\\xc231f038fcd586e5df9270f7f7cc802dbcf50c89bbb6e5317d837685e0c314a1	2026-12-24 17:43:14.061357+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	ee5b2b76-5432-421f-80c5-f83278e5c71c	CREATE_PAYMENT	bba4fdfe-daff-415e-ac0c-76e7617de308	\\xfb000f26741942ac5a2751db40a0f26acefd22c36e901e714d64c33c973014d7	2026-12-24 17:43:14.123545+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	60676a52-69b9-423d-be99-01f89669e5af	CREATE_PAYMENT	4bd0945d-b6c1-479a-9f01-1aa468c3c1c1	\\x9ea28fd59888b0ba9e832cd775adbeaa3025aafc29e14c9f81f32b5274cdb3f4	2026-12-24 17:43:14.181766+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	5f961658-65c7-49dc-a474-062c4b8e61bd	CREATE_PAYMENT	5993fc63-7ce5-4c72-b708-1cc3feb6e75d	\\xf3cdca9b4b350a5255264ce61d39f9bbdcb6490e13f80620197e9a06da831509	2026-12-24 17:43:14.241342+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	ed357b70-e658-4474-b82b-dce0de3f1608	REFUND_PAYMENT	5993fc63-7ce5-4c72-b708-1cc3feb6e75d	\\x1a1b8d0fc2b83dfbcf3f1ed094fd1d3cc6d78f4ed285c5b75aea12b12d3f3626	2026-12-24 17:43:14.366121+00	b2c9ff60-cf5d-4abd-bdeb-e90e58c9a9a5
63322e6e-07fb-4607-9e87-81997a11b9e4	8e821f01-4a87-4596-8f94-8d4fc3d899c2	CREATE_PAYMENT	535833c2-cf12-46a3-932d-f5d1e578a300	\\x8372d30944254b6f9515ac8b60a99606f618b949cf51a47adeea745c5b70a8e3	2026-12-24 17:43:14.417696+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	2e479c04-bf42-47c6-9e52-ceaeb4e4554c	CREATE_PAYMENT	dae9c80a-8eec-446d-bacd-5688b0611036	\\x207404af9b178c1785c2b58650f5edde56b363455b3a8933f41e224fbf0c388b	2026-12-24 17:43:14.471756+00	\N
63322e6e-07fb-4607-9e87-81997a11b9e4	a740dc6c-3a11-46ad-903e-0a2eb22779fe	CANCEL_PAYMENT	dae9c80a-8eec-446d-bacd-5688b0611036	\\x86201b6143515ced6fbb216b54374d7efb04f4e48205174cd3feb7cb717b8722	2026-12-24 17:43:14.533156+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	fe1c9c74-6c32-4010-b394-e105e684010d	ba919e21-81d7-4608-8c1a-2a3a465e9ada	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.226226+00	2026-12-24 17:43:13.535325+00	5	\N	2026-12-31 17:43:13.283189+00
ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	fe1c9c74-6c32-4010-b394-e105e684010d	b31aded4-1713-441c-be44-17e9855c428d	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.605584+00	2026-12-24 17:43:13.746846+00	5	\N	2026-12-31 17:43:13.618066+00
f47e6ca3-f91e-4ee8-be4f-0c3547538133	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	fe1c9c74-6c32-4010-b394-e105e684010d	5d37c12a-8488-4f6b-9ce9-9d8baacedb05	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.815288+00	2026-12-24 17:43:13.920373+00	4	\N	2026-12-31 17:43:13.828894+00
25eb75f8-0946-4b87-bb7b-26efccb62bae	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.991317+00	2026-12-24 17:43:14.07683+00	4	\N	2026-12-31 17:43:14.002858+00
bba4fdfe-daff-415e-ac0c-76e7617de308	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.123545+00	2026-12-24 17:43:14.139677+00	2	\N	2026-12-31 17:43:14.133079+00
4bd0945d-b6c1-479a-9f01-1aa468c3c1c1	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.181766+00	2026-12-24 17:43:14.201417+00	2	\N	\N
5993fc63-7ce5-4c72-b708-1cc3feb6e75d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	WALLET	4000	USD	AUTOMATIC	\N	5f507389-c5ab-4a14-92fb-1cd9ab566c39	1dcad49d-ec6f-47bf-9c38-9efb7996ba30	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	fe1c9c74-6c32-4010-b394-e105e684010d	\N	bd51eeeb-bcc5-4570-800d-6efe1b2b39e2	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.241342+00	2026-12-24 17:43:14.366121+00	3	\N	2026-12-31 17:43:14.250233+00
535833c2-cf12-46a3-932d-f5d1e578a300	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	WALLET	800	USD	MANUAL	\N	5f507389-c5ab-4a14-92fb-1cd9ab566c39	a7deb7a5-35ca-42a4-8bdb-e58d7067a7b8	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.417696+00	2026-12-24 17:43:14.417696+00	1	\N	2026-12-31 17:43:14.425181+00
dae9c80a-8eec-446d-bacd-5688b0611036	33e55c3e-71e9-4729-8d37-7283e49fe6ea	dbc6b651-aa00-4c6d-b8ef-15a01d2fa0e6	WALLET	600	USD	MANUAL	\N	5f507389-c5ab-4a14-92fb-1cd9ab566c39	4501263d-3fb3-4c62-9c7f-71d7fe5be959	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.471756+00	2026-12-24 17:43:14.533156+00	2	\N	2026-12-31 17:43:14.479064+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
2d0b70d6-fcb1-4058-be97-e03702a8252e	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	33e55c3e-71e9-4729-8d37-7283e49fe6ea	3000	customer request	SUCCEEDED	901161a8-7c93-437d-84bd-f39593143dfa	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.520118+00	2026-12-24 17:43:13.553886+00	2026-12-24 17:43:13.535325+00
8eb4f112-db7a-49fc-a07f-b11e83a93ce8	ed0d01ef-88cc-4659-bb1b-249e8d81f265	33e55c3e-71e9-4729-8d37-7283e49fe6ea	2000	customer request	SUCCEEDED	64c8e619-1f8e-44e0-bc51-fa1604ddef24	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:13.726143+00	2026-12-24 17:43:13.769188+00	2026-12-24 17:43:13.746846+00
b2c9ff60-cf5d-4abd-bdeb-e90e58c9a9a5	5993fc63-7ce5-4c72-b708-1cc3feb6e75d	33e55c3e-71e9-4729-8d37-7283e49fe6ea	1000	customer request	SUCCEEDED	df85c611-a671-4501-98e0-85ce1daa3f34	\N	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:14.369148+00	2026-12-24 17:43:14.381503+00	2026-12-24 17:43:14.366121+00
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	26d4f5e7-e179-4e65-a683-838387babdc9	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	5f507389-c5ab-4a14-92fb-1cd9ab566c39	USD	0	2500
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	76c2edc1-7fa1-476c-a941-3e4a29793ea8	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	8c7cdce1-9293-4b71-87b6-43606fb33d27	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	8d7c604e-6778-4053-ad4e-08144ff8d601	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	9f1d5cf6-5f88-4bf1-9e0d-c5ab9b121379	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	a3a5f571-7e8e-4ab0-8a56-a93a6c841756	USD	2500	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	afe35d7f-b56d-4ee0-9b91-e4eccb8caf1d	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	dd6a4283-f7a1-43c3-baf0-ded16db8bcf2	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	f75280ad-1f5c-4171-b585-7abcd5cdd528	USD	0	0
ac3ad4bb-76cb-44e2-b6cd-1b77751f3a87	fe1c9c74-6c32-4010-b394-e105e684010d	USD	0	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note) FROM stdin;
8ab0bada-2fc4-4c1c-8d2e-42edfeaa7798	SIM-A	evt_3e7602c6bbaa481d9575a9def7310db1	2026-12-24 17:43:13.354677+00	t	{"eventId":"evt_3e7602c6bbaa481d9575a9def7310db1","operation":"AUTHORIZE","idempotencyKey":"pay_709e3bbc-ea34-4ec9-9446-1d5dbdaa1831_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-24T17:43:13.337451600Z"}	APPLIED	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	98d1ee9a-a761-43a0-a736-e76c3e6808df	1	\N	2026-12-24 17:43:13.354677+00	applied as the outcome of AUTHORIZE
99fdbfd6-a9b5-4439-8693-5768a74cbc91	SIM-A	evt_657b9b8eebfe48dcb1d7162e80ff78e8	2026-12-24 17:43:13.427607+00	t	{"eventId":"evt_657b9b8eebfe48dcb1d7162e80ff78e8","operation":"CAPTURE","idempotencyKey":"pay_709e3bbc-ea34-4ec9-9446-1d5dbdaa1831_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-24T17:43:13.420448400Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	251b4340-6c10-4556-981e-94662ea537c6	1	\N	2026-12-24 17:43:13.427607+00	agrees with the recorded outcome
25f13d0a-f1df-489c-bbb4-330754d64d67	SIM-A	evt_0ce8165e8762489792f8799417c11a8f	2026-12-24 17:43:13.536778+00	t	{"eventId":"evt_0ce8165e8762489792f8799417c11a8f","operation":"REFUND","idempotencyKey":"pay_709e3bbc-ea34-4ec9-9446-1d5dbdaa1831_refund_2d0b70d6-fcb1-4058-be97-e03702a8252e_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-24T17:43:13.532394800Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	709e3bbc-ea34-4ec9-9446-1d5dbdaa1831	cb9e8b14-4b70-42b6-8ca2-adce862191a8	1	\N	2026-12-24 17:43:13.536778+00	agrees with the recorded outcome
7118ac0b-14e3-4133-b67d-3f2e106f79a5	SIM-A	evt_638ff39de84f4ea2aa3593e2fa27188e	2026-12-24 17:43:13.628029+00	t	{"eventId":"evt_638ff39de84f4ea2aa3593e2fa27188e","operation":"AUTHORIZE","idempotencyKey":"pay_ed0d01ef-88cc-4659-bb1b-249e8d81f265_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-24T17:43:13.623627200Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	ed0d01ef-88cc-4659-bb1b-249e8d81f265	98685748-e620-423b-8ae0-9ae87eb1b908	1	\N	2026-12-24 17:43:13.628029+00	agrees with the recorded outcome
de726782-ad3e-47fa-af67-7ab0af948429	SIM-A	evt_c2180557e3394c6c9f419f29d1572753	2026-12-24 17:43:13.652036+00	t	{"eventId":"evt_c2180557e3394c6c9f419f29d1572753","operation":"CAPTURE","idempotencyKey":"pay_ed0d01ef-88cc-4659-bb1b-249e8d81f265_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-24T17:43:13.648242100Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	ed0d01ef-88cc-4659-bb1b-249e8d81f265	f97ad916-49fd-4ba4-9781-4e5fe8999fd7	1	\N	2026-12-24 17:43:13.652036+00	agrees with the recorded outcome
b62509ba-58f8-452f-a206-109df7a37e40	SIM-A	evt_84b102ee22034b21bc53fd066f6d780b	2026-12-24 17:43:13.749085+00	t	{"eventId":"evt_84b102ee22034b21bc53fd066f6d780b","operation":"REFUND","idempotencyKey":"pay_ed0d01ef-88cc-4659-bb1b-249e8d81f265_refund_8eb4f112-db7a-49fc-a07f-b11e83a93ce8_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-24T17:43:13.744113300Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	ed0d01ef-88cc-4659-bb1b-249e8d81f265	1234e251-0843-4603-a560-2102f212c6c0	1	\N	2026-12-24 17:43:13.749085+00	agrees with the recorded outcome
685334da-f22f-4070-a2f9-79029e96f3fe	SIM-A	evt_c340886bcb864abdac12b4a609fa9ea1	2026-12-24 17:43:13.841492+00	t	{"eventId":"evt_c340886bcb864abdac12b4a609fa9ea1","operation":"AUTHORIZE","idempotencyKey":"pay_f47e6ca3-f91e-4ee8-be4f-0c3547538133_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-24T17:43:13.835985500Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	f47e6ca3-f91e-4ee8-be4f-0c3547538133	80652939-c513-411a-8c11-572dc0a2f88a	1	\N	2026-12-24 17:43:13.841492+00	agrees with the recorded outcome
32a6621f-e5f3-4b3e-8585-53bdd395d2d3	SIM-A	evt_e30f7f44632c41679677fea97171ebbb	2026-12-24 17:43:13.921841+00	t	{"eventId":"evt_e30f7f44632c41679677fea97171ebbb","operation":"CAPTURE","idempotencyKey":"pay_f47e6ca3-f91e-4ee8-be4f-0c3547538133_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-24T17:43:13.917357100Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	f47e6ca3-f91e-4ee8-be4f-0c3547538133	a6377d4e-5d30-4374-9dbb-d76b54365c9e	1	\N	2026-12-24 17:43:13.921841+00	agrees with the recorded outcome
db75031a-f91b-4e5e-ab27-f7d699269c2d	SIM-A	evt_8996b241476a4334b8fec77b7e9873d4	2026-12-24 17:43:14.01144+00	t	{"eventId":"evt_8996b241476a4334b8fec77b7e9873d4","operation":"AUTHORIZE","idempotencyKey":"pay_25eb75f8-0946-4b87-bb7b-26efccb62bae_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-24T17:43:14.007588700Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	25eb75f8-0946-4b87-bb7b-26efccb62bae	779f6b62-ceab-4901-a919-e477f85d0ae5	1	\N	2026-12-24 17:43:14.01144+00	agrees with the recorded outcome
bdcbb750-4f4b-4bab-a759-6d0d152814e9	SIM-A	evt_b6b4a63e177141168df0b27cf96cb763	2026-12-24 17:43:14.20246+00	t	{"eventId":"evt_b6b4a63e177141168df0b27cf96cb763","operation":"AUTHORIZE","idempotencyKey":"pay_4bd0945d-b6c1-479a-9f01-1aa468c3c1c1_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-24T17:43:14.197914300Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	4bd0945d-b6c1-479a-9f01-1aa468c3c1c1	d43645e1-7d1c-40fe-a82a-922f695df5fc	1	\N	2026-12-24 17:43:14.20246+00	agrees with the recorded outcome
cb0957bc-629a-484d-bb43-125b992e7001	SIM-A	evt_1005c19299dc4117bd334f7110a08f78	2026-12-24 17:43:14.079475+00	t	{"eventId":"evt_1005c19299dc4117bd334f7110a08f78","operation":"CANCEL","idempotencyKey":"pay_25eb75f8-0946-4b87-bb7b-26efccb62bae_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-24T17:43:14.072669300Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	25eb75f8-0946-4b87-bb7b-26efccb62bae	03fca753-c5b3-420f-8f84-eb915d7c25ca	1	\N	2026-12-24 17:43:14.079475+00	agrees with the recorded outcome
f5cba3a1-c3fe-4b47-9c44-4b962a582d99	SIM-A	evt_b3b7921d3ec24621b5c8d4b0cb4116cb	2026-12-24 17:43:14.140629+00	t	{"eventId":"evt_b3b7921d3ec24621b5c8d4b0cb4116cb","operation":"AUTHORIZE","idempotencyKey":"pay_bba4fdfe-daff-415e-ac0c-76e7617de308_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-24T17:43:14.136951200Z"}	NO_OP	7e7bf8bd-22ce-432b-b120-7c11a3b40de4	bba4fdfe-daff-415e-ac0c-76e7617de308	c42ffe9d-05be-466e-8b62-dae047d95729	1	\N	2026-12-24 17:43:14.140629+00	agrees with the recorded outcome
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, base_url, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at) FROM stdin;
7e7bf8bd-22ce-432b-b120-7c11a3b40de4	33e55c3e-71e9-4729-8d37-7283e49fe6ea	SIM-A	http://localhost:57559	USD	17786b7f-7c2a-44e2-9c60-3fd7016d0a8d	0	t	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:12.400231+00
5fb6a179-9072-442f-a7be-005af2e05d42	33e55c3e-71e9-4729-8d37-7283e49fe6ea	SIM-B	http://localhost:57561	USD	f75280ad-1f5c-4171-b585-7abcd5cdd528	1	t	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:12.434975+00
\.


--
-- Data for Name: schema_info; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.schema_info (id, baseline_version, created_at) FROM stdin;
1	1	2026-12-24 17:43:06.640083+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
d99ae981-d1e2-4bb4-84c9-5bfeadfefc69	33e55c3e-71e9-4729-8d37-7283e49fe6ea	ON_DEMAND	63322e6e-07fb-4607-9e87-81997a11b9e4	2026-12-24 17:43:15.656686+00	2026-12-24 17:43:15.723209+00	PASSED	repeatable read, read only	21	47	14	0	[]	[]
\.


--
-- Name: ledger_transactions_booking_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.ledger_transactions_booking_seq_seq', 21, true);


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
-- Name: currencies currencies_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.currencies
    ADD CONSTRAINT currencies_pkey PRIMARY KEY (code);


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
-- Name: FUNCTION reject_truncate(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.reject_truncate() FROM PUBLIC;


--
-- Name: FUNCTION require_open_period(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.require_open_period() FROM PUBLIC;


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
-- Name: TABLE currencies; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.currencies TO ledgerline_app;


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
-- Name: TABLE merchants; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.merchants TO ledgerline_app;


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
-- Name: TABLE processors; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.processors TO ledgerline_app;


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

\unrestrict jKKfdAuvFXxIcG59V7hYGMYcPVBb1nfUAYR0jI2Yaq22hwkd0cIw68QXCdQfavQ

