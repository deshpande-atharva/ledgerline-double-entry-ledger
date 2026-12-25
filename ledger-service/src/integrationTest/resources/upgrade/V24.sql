--
-- PostgreSQL database dump
--

\restrict cfhc3oH3JQDHeetv1eBUnqAct1i7r5C5MIvb2DbLXx778SzMHqeH8qwwiOYgKnu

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
    IF OLD.status IN ('FAILED', 'CANCELED') AND NEW.status = 'PENDING'
       AND (NEW.redeliveries <> OLD.redeliveries + 1 OR NEW.cycle_attempts <> 0) THEN
        RAISE EXCEPTION 'webhook delivery % is redelivered only with a new attempt cycle', OLD.id
            USING ERRCODE = 'LL129';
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
-- Data for Name: account_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.account_balances (account_id, normal_balance, allow_negative, posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at) FROM stdin;
57a85459-c5eb-4459-adf6-a5486cf9ed27	DEBIT	t	0	0	0	0	0	2026-12-25 19:32:38.719825+00
301b12cc-7da8-4d19-9a20-a9b98a9a7e83	DEBIT	t	0	0	0	0	0	2026-12-25 19:32:38.719825+00
ee4912c4-0b9e-4a63-820d-3151d3a45879	DEBIT	t	0	0	0	0	0	2026-12-25 19:32:39.161876+00
3683b2d8-36b2-402b-baf4-8c4f88314077	DEBIT	t	10	0	0	0	1	2026-12-25 19:32:39.760719+00
0ea7a6a0-64cd-4b4b-83eb-1a1785e69a2f	CREDIT	t	0	10	0	0	1	2026-12-25 19:32:39.760719+00
b6b8f571-2418-4163-aedd-f555b5ffc5d8	CREDIT	t	0	900	0	300	6	2026-12-25 19:32:40.118273+00
e4a9dbf2-7de7-49fc-a4d2-256c4c929a02	DEBIT	t	56500	4000	0	0	4	2026-12-25 19:32:40.226553+00
0ff1993d-ace7-43e9-86a1-e491a8c0f9d5	DEBIT	t	1084	0	0	0	1	2026-12-25 19:32:40.485936+00
766e9d3d-652d-4554-a768-507083ce1b63	CREDIT	f	0	1084	0	0	1	2026-12-25 19:32:40.485936+00
e46ef440-6f9d-494a-bb3c-134cc54dbcc5	DEBIT	t	0	1000	0	0	1	2026-12-25 19:32:40.485936+00
b38901d5-6130-4c2f-b6b2-60b938c65070	DEBIT	t	15500	5000	0	0	5	2026-12-25 19:32:42.143463+00
d8a13eca-d3d1-4908-a42d-00264e3fe240	CREDIT	t	0	686	0	0	4	2026-12-25 19:32:42.892942+00
d881d89a-9f37-4bca-a88d-01d98fa5d038	CREDIT	f	9900	57500	1100	0	18	2026-12-25 19:32:43.316487+00
583fb649-5ef9-4401-9b31-aa26aae873e5	CREDIT	t	6146	18960	0	800	13	2026-12-25 19:32:43.316487+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
15a0bd05-2ef6-4f2b-93b8-b3a3eae5ce9a	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-25 19:32:38.719825+00	\N	\N
94c47318-9eef-42d9-bc90-5ce86bc5ad50	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-25 19:32:38.719825+00	\N	\N
93802219-d335-4346-bbf7-7b4c31f47763	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-25 19:32:40.181104+00	2026-12-25 19:32:40.30661+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
e4a9dbf2-7de7-49fc-a4d2-256c4c929a02	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-25 19:32:38.719825+00	\N
57a85459-c5eb-4459-adf6-a5486cf9ed27	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-25 19:32:38.719825+00	\N
301b12cc-7da8-4d19-9a20-a9b98a9a7e83	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-25 19:32:38.719825+00	\N
b6b8f571-2418-4163-aedd-f555b5ffc5d8	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-25 19:32:38.719825+00	\N
d881d89a-9f37-4bca-a88d-01d98fa5d038	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-25 19:32:38.719825+00	\N
d8a13eca-d3d1-4908-a42d-00264e3fe240	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-25 19:32:38.719825+00	FEE_REVENUE
e46ef440-6f9d-494a-bb3c-134cc54dbcc5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-25 19:32:38.719825+00	FX_POSITION
0ea7a6a0-64cd-4b4b-83eb-1a1785e69a2f	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-25 19:32:38.719825+00	\N
3683b2d8-36b2-402b-baf4-8c4f88314077	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-25 19:32:38.719825+00	\N
583fb649-5ef9-4401-9b31-aa26aae873e5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-25 19:32:38.9097+00	\N
b38901d5-6130-4c2f-b6b2-60b938c65070	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-25 19:32:39.095165+00	\N
ee4912c4-0b9e-4a63-820d-3151d3a45879	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-25 19:32:39.161876+00	\N
766e9d3d-652d-4554-a768-507083ce1b63	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-25 19:32:40.414444+00	\N
0ff1993d-ace7-43e9-86a1-e491a8c0f9d5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-25 19:32:40.441726+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-25 19:32:26.49585+00	2026-12-25 19:32:26.49585+00
3e916d44-ca32-4b1c-88ee-158b8dba80f1	test-d6f964d6-48f9-415a-b90c-b425804345c8	\\x2190e3e75142f4f466a4f4a7535c6e24bb18e07399412b963f0d99de549b37e1	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-25 19:32:38.261304+00	\N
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
b933e311-eade-4a4e-90d3-13a08cde3501	53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	e4a9dbf2-7de7-49fc-a4d2-256c4c929a02	USD	DEBIT	50000	POSTED	2026-12-25 19:32:39.324207+00	1	2026-12-25 19:32:39.304617+00
370a1ac8-60a4-4f06-8bfb-ec98e8d26c39	53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	CREDIT	50000	POSTED	2026-12-25 19:32:39.324207+00	1	2026-12-25 19:32:39.304617+00
a0490499-43e7-49e2-9753-cf3fd7848adf	567b828e-1ca6-428d-b191-d94f3ec420bc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	e4a9dbf2-7de7-49fc-a4d2-256c4c929a02	USD	DEBIT	4000	POSTED	2026-12-25 19:32:39.602528+00	2	2026-12-25 19:32:39.595265+00
eb5a3eb7-c76d-40ce-97cf-893f54246348	567b828e-1ca6-428d-b191-d94f3ec420bc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	CREDIT	4000	POSTED	2026-12-25 19:32:39.602528+00	2	2026-12-25 19:32:39.595265+00
7a521b3b-f472-4db1-bd50-a985b0deb835	0fd567ef-e46b-41cd-bf48-8f5fc3755e77	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	4000	POSTED	2026-12-25 19:32:39.687835+00	3	2026-12-25 19:32:39.670812+00
c0b18d34-ea53-4f4b-847c-a9d1804198c9	0fd567ef-e46b-41cd-bf48-8f5fc3755e77	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	e4a9dbf2-7de7-49fc-a4d2-256c4c929a02	USD	CREDIT	4000	POSTED	2026-12-25 19:32:39.687835+00	3	2026-12-25 19:32:39.670812+00
9f97bcf1-3b97-4632-b0a3-f50ffcda72b6	61e3570f-eb20-46c0-869a-dec83a5699fe	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3683b2d8-36b2-402b-baf4-8c4f88314077	USD	DEBIT	10	POSTED	2026-12-25 19:32:39.771252+00	1	2026-12-25 19:32:39.760719+00
289ae00a-d84d-4855-8688-9d91c4cb267a	61e3570f-eb20-46c0-869a-dec83a5699fe	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	0ea7a6a0-64cd-4b4b-83eb-1a1785e69a2f	USD	CREDIT	10	POSTED	2026-12-25 19:32:39.771252+00	1	2026-12-25 19:32:39.760719+00
eda0141b-a30a-4e8a-9df7-9b79892bc588	f9f2cd5e-6cf1-474e-8572-3d1caa846c35	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	1200	DISCARDED	2026-12-25 19:32:39.843459+00	4	2026-12-25 19:32:39.834077+00
d152286a-74fa-4d1f-9fe3-112ad8f792f5	f9f2cd5e-6cf1-474e-8572-3d1caa846c35	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	CREDIT	1200	DISCARDED	2026-12-25 19:32:39.843459+00	1	2026-12-25 19:32:39.834077+00
a87020bb-23ef-48b0-a0fe-e70fadfa5c93	046b42cf-dbc0-4751-b118-37ef679c08c3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	900	POSTED	2026-12-25 19:32:39.923805+00	6	2026-12-25 19:32:39.917719+00
a72736ca-4b8b-4355-afd5-d7586e498a72	046b42cf-dbc0-4751-b118-37ef679c08c3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	CREDIT	900	POSTED	2026-12-25 19:32:39.923805+00	3	2026-12-25 19:32:39.917719+00
10be1155-2d39-4cf9-9925-897642e7614c	ee5dbea8-8524-41a9-b1e9-0f4675194a27	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	700	DISCARDED	2026-12-25 19:32:40.014481+00	7	2026-12-25 19:32:40.005507+00
01c5a905-f5e5-4c92-9c14-1bb81fc44ca3	ee5dbea8-8524-41a9-b1e9-0f4675194a27	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	CREDIT	700	DISCARDED	2026-12-25 19:32:40.014481+00	4	2026-12-25 19:32:40.005507+00
9b315364-d69b-4fe7-a5be-0145b8c51a62	c6caacf5-6999-4e6c-a721-f26573c6b3fc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	300	PENDING	2026-12-25 19:32:40.124804+00	9	2026-12-25 19:32:40.118273+00
11d4d0f6-75e5-4877-a688-7f4b78c80ef8	c6caacf5-6999-4e6c-a721-f26573c6b3fc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	CREDIT	300	PENDING	2026-12-25 19:32:40.124804+00	6	2026-12-25 19:32:40.118273+00
0975f326-a138-4bb2-9fa1-8a01caca9459	4415b1bb-ae83-44b8-b1b1-a36170fc80cb	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	e4a9dbf2-7de7-49fc-a4d2-256c4c929a02	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-25 19:32:40.226553+00
5337c7db-b1ac-48c5-9e0c-7cb66e330ca6	4415b1bb-ae83-44b8-b1b1-a36170fc80cb	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-25 19:32:40.226553+00
671b49af-3318-4f8a-a663-9593fd8c2093	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	1000	POSTED	2026-12-25 19:32:40.513086+00	11	2026-12-25 19:32:40.485936+00
15605169-b57b-4248-80df-1ed634535086	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	e46ef440-6f9d-494a-bb3c-134cc54dbcc5	USD	CREDIT	1000	POSTED	2026-12-25 19:32:40.513086+00	1	2026-12-25 19:32:40.485936+00
31be7897-a9cb-4db5-b9bf-314b6d9b3652	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	0ff1993d-ace7-43e9-86a1-e491a8c0f9d5	EUR	DEBIT	1084	POSTED	2026-12-25 19:32:40.513086+00	1	2026-12-25 19:32:40.485936+00
ab484ef4-ad6d-45a1-9446-1be908a8e327	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	766e9d3d-652d-4554-a768-507083ce1b63	EUR	CREDIT	1084	POSTED	2026-12-25 19:32:40.513086+00	1	2026-12-25 19:32:40.485936+00
aa74c89f-082f-4e3b-9f2b-464e88834857	a918d296-7b8e-49ed-b41b-ccaafcec2f1d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b38901d5-6130-4c2f-b6b2-60b938c65070	USD	DEBIT	10000	POSTED	2026-12-25 19:32:41.0476+00	1	2026-12-25 19:32:41.026344+00
9e47423e-adfc-402d-a5f1-8f79aedc8c5b	a918d296-7b8e-49ed-b41b-ccaafcec2f1d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	CREDIT	9680	POSTED	2026-12-25 19:32:41.0476+00	1	2026-12-25 19:32:41.026344+00
59bd1d80-3984-4110-af7c-3be351d218e6	a918d296-7b8e-49ed-b41b-ccaafcec2f1d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d8a13eca-d3d1-4908-a42d-00264e3fe240	USD	CREDIT	320	POSTED	2026-12-25 19:32:41.0476+00	1	2026-12-25 19:32:41.026344+00
ef70746c-0ce9-410a-9424-9febbbd32bdd	267c6b3c-e90d-4c8e-9c49-bc97363d2dc7	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	DEBIT	3000	POSTED	2026-12-25 19:32:41.373579+00	2	2026-12-25 19:32:41.357441+00
f8a8b2e7-ce1d-47b2-b98c-e7853380a140	267c6b3c-e90d-4c8e-9c49-bc97363d2dc7	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b38901d5-6130-4c2f-b6b2-60b938c65070	USD	CREDIT	3000	POSTED	2026-12-25 19:32:41.373579+00	2	2026-12-25 19:32:41.357441+00
05a484e0-ab66-425b-9f54-4c4f54072b7f	9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b38901d5-6130-4c2f-b6b2-60b938c65070	USD	DEBIT	2000	POSTED	2026-12-25 19:32:41.615738+00	3	2026-12-25 19:32:41.605023+00
affaec41-edde-4276-87bd-dce2313fd55b	9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	CREDIT	1912	POSTED	2026-12-25 19:32:41.615738+00	3	2026-12-25 19:32:41.605023+00
268cfd26-b95e-40c9-829a-2a44bcf19be4	9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d8a13eca-d3d1-4908-a42d-00264e3fe240	USD	CREDIT	88	POSTED	2026-12-25 19:32:41.615738+00	2	2026-12-25 19:32:41.605023+00
ea226c85-b6a0-4067-9c56-9905662313b4	43c4f445-8b96-488e-89d8-2e21cc8cecaf	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	DEBIT	2000	POSTED	2026-12-25 19:32:41.80758+00	4	2026-12-25 19:32:41.795354+00
4f39176b-3bb6-458b-a5df-dcb2b31ba6c6	43c4f445-8b96-488e-89d8-2e21cc8cecaf	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b38901d5-6130-4c2f-b6b2-60b938c65070	USD	CREDIT	2000	POSTED	2026-12-25 19:32:41.80758+00	4	2026-12-25 19:32:41.795354+00
927248f0-6ed5-41dc-966d-596c1e98ad3e	afa6708a-8a3d-42be-b1ea-c0758ef1c492	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	b38901d5-6130-4c2f-b6b2-60b938c65070	USD	DEBIT	3500	POSTED	2026-12-25 19:32:42.155497+00	5	2026-12-25 19:32:42.143463+00
b5fd3e09-9f48-4b4d-8711-5eb2dbe71921	afa6708a-8a3d-42be-b1ea-c0758ef1c492	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	CREDIT	3368	POSTED	2026-12-25 19:32:42.155497+00	5	2026-12-25 19:32:42.143463+00
fc984691-8485-42fb-a7db-e21726c26c40	afa6708a-8a3d-42be-b1ea-c0758ef1c492	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d8a13eca-d3d1-4908-a42d-00264e3fe240	USD	CREDIT	132	POSTED	2026-12-25 19:32:42.155497+00	3	2026-12-25 19:32:42.143463+00
5dd4bcda-7e01-4f9f-9a3e-58f19abb674d	04a50400-c29e-42d4-9af5-6dd60db110e4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	4000	DISCARDED	2026-12-25 19:32:42.842927+00	12	2026-12-25 19:32:42.820154+00
7535c241-2b37-4e67-a335-a67a201ac1a7	04a50400-c29e-42d4-9af5-6dd60db110e4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	CREDIT	4000	DISCARDED	2026-12-25 19:32:42.842927+00	6	2026-12-25 19:32:42.820154+00
a489dd76-f548-43e3-9d57-b8fcc53ae22e	f71a0386-55dc-4bde-a1e2-ccac30af902d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	4000	POSTED	2026-12-25 19:32:42.912206+00	14	2026-12-25 19:32:42.892942+00
47315921-04d7-4e2b-86b9-4c9d1b71b393	f71a0386-55dc-4bde-a1e2-ccac30af902d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	CREDIT	4000	POSTED	2026-12-25 19:32:42.912206+00	8	2026-12-25 19:32:42.892942+00
3246be26-9be6-4253-9073-0ff2aa7cf87a	785ed0f3-ce0f-4ef3-ba29-727a5829fdeb	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	DEBIT	146	POSTED	2026-12-25 19:32:42.899976+00	9	2026-12-25 19:32:42.892942+00
24948473-9c9b-4afc-b34c-a8841a7d5d51	785ed0f3-ce0f-4ef3-ba29-727a5829fdeb	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d8a13eca-d3d1-4908-a42d-00264e3fe240	USD	CREDIT	146	POSTED	2026-12-25 19:32:42.899976+00	4	2026-12-25 19:32:42.892942+00
ee994344-88cb-40c0-8e05-937e4515ff92	4cbcfb3f-7fb0-47ce-873c-5178474d7b86	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	DEBIT	1000	POSTED	2026-12-25 19:32:43.05472+00	10	2026-12-25 19:32:43.044209+00
2cd6d6d0-35d1-441d-a304-7a47ae1dfd74	4cbcfb3f-7fb0-47ce-873c-5178474d7b86	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	CREDIT	1000	POSTED	2026-12-25 19:32:43.05472+00	15	2026-12-25 19:32:43.044209+00
278a1b0a-a432-44ee-a716-576f16f48e2d	a7b6dccb-7edf-46ae-812c-aad7ef654dfc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	800	PENDING	2026-12-25 19:32:43.154709+00	16	2026-12-25 19:32:43.133889+00
4e4e8110-0308-4316-9467-11e75133bb66	a7b6dccb-7edf-46ae-812c-aad7ef654dfc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	CREDIT	800	PENDING	2026-12-25 19:32:43.154709+00	11	2026-12-25 19:32:43.133889+00
3ede90c7-3237-4220-b5c0-03613f69cf88	e840b281-7e06-415c-ab42-18fb99d64009	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	DEBIT	600	DISCARDED	2026-12-25 19:32:43.244964+00	17	2026-12-25 19:32:43.227592+00
4d12c038-e6bf-44b5-bcd1-614bf0e1b801	e840b281-7e06-415c-ab42-18fb99d64009	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	CREDIT	600	DISCARDED	2026-12-25 19:32:43.244964+00	12	2026-12-25 19:32:43.227592+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-25 14:32:26.021382	27	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-25 14:32:26.128048	21	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-25 14:32:26.19422	121	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-25 14:32:26.366307	37	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-25 14:32:26.443894	9	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-25 14:32:26.479378	41	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-25 14:32:26.552088	43	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-25 14:32:26.631763	21	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-25 14:32:26.680212	38	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-25 14:32:26.749029	157	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-25 14:32:26.941129	80	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-25 14:32:27.059372	28	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-25 14:32:27.117215	6	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-25 14:32:27.144606	59	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-25 14:32:27.237531	231	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-25 14:32:27.523564	27	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-25 14:32:27.576995	31	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-25 14:32:27.636052	103	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-25 14:32:27.777343	63	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-25 14:32:27.870945	65	t
21	21	processor integrations	SQL	V21__processor_integrations.sql	1628882992	ledgerline_owner	2026-12-25 14:32:27.976149	76	t
22	22	transactional outbox	SQL	V22__transactional_outbox.sql	1325958976	ledgerline_owner	2026-12-25 14:32:28.087997	73	t
23	23	event consumers	SQL	V23__event_consumers.sql	-848130060	ledgerline_owner	2026-12-25 14:32:28.197001	126	t
24	24	merchant webhooks	SQL	V24__merchant_webhooks.sql	-1999924359	ledgerline_owner	2026-12-25 14:32:28.351492	171	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
50aba10f-2247-4cf8-a1a3-b5044bc9a6e4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	d881d89a-9f37-4bca-a88d-01d98fa5d038	766e9d3d-652d-4554-a768-507083ce1b63	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:40.485936+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
c84a024b-7849-4cdb-b82c-7756da4987bf	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	f9f2cd5e-6cf1-474e-8572-3d1caa846c35	d881d89a-9f37-4bca-a88d-01d98fa5d038	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	1200	CAPTURED	900	046b42cf-dbc0-4751-b118-37ef679c08c3	2026-12-26 19:32:39.802944+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:39.834077+00	2026-12-25 19:32:39.917719+00	\N
4eb25377-1efa-42fc-84a1-e7c2edaac73d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ee5dbea8-8524-41a9-b1e9-0f4675194a27	d881d89a-9f37-4bca-a88d-01d98fa5d038	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	700	RELEASED	\N	\N	2026-12-26 19:32:39.989144+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:40.005507+00	2026-12-25 19:32:40.070905+00	\N
39fbadf1-706d-47a1-bff4-7a09de4caef5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	c6caacf5-6999-4e6c-a721-f26573c6b3fc	d881d89a-9f37-4bca-a88d-01d98fa5d038	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	300	AUTHORIZED	\N	\N	2026-12-26 19:32:40.098899+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	2026-12-25 19:32:40.118273+00	\N	\N
615655f3-ab4a-49be-b3b6-19b2629866b5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	04a50400-c29e-42d4-9af5-6dd60db110e4	d881d89a-9f37-4bca-a88d-01d98fa5d038	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	4000	CAPTURED	4000	f71a0386-55dc-4bde-a1e2-ccac30af902d	2027-01-01 19:32:42.838298+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.820154+00	2026-12-25 19:32:42.892942+00	PAYMENTS
f88e5205-8ba4-462c-97ce-8533df4f7aa6	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	a7b6dccb-7edf-46ae-812c-aad7ef654dfc	d881d89a-9f37-4bca-a88d-01d98fa5d038	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	800	AUTHORIZED	\N	\N	2027-01-01 19:32:43.150895+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	2026-12-25 19:32:43.133889+00	\N	PAYMENTS
4e45b3b1-cb9c-4b02-8d57-2b438d348c1f	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	e840b281-7e06-415c-ab42-18fb99d64009	d881d89a-9f37-4bca-a88d-01d98fa5d038	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	600	RELEASED	\N	\N	2027-01-01 19:32:43.242795+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.227592+00	2026-12-25 19:32:43.316487+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
3e916d44-ca32-4b1c-88ee-158b8dba80f1	f3de96dc-2148-4315-ac46-be8f34d217b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\xc7d2aefa165885ebf4c95b19f38e3d3d51034c1cccf57852a738cf1eff5bed17	53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	201	{"id":"53aae6ef-7ef0-45b5-ba07-c61aea2ba5be","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:32:39.324207Z","createdAt":"2026-12-25T19:32:39.304617Z","bookingSeq":1,"createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"53aae6ef-7ef0-45b5-ba07-c61aea2ba5be","accountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:32:39.324207Z"},{"transactionId":"53aae6ef-7ef0-45b5-ba07-c61aea2ba5be","accountId":"e4a9dbf2-7de7-49fc-a4d2-256c4c929a02","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:32:39.324207Z"}]}	2026-12-25 19:32:39.304617+00	2026-12-25 19:32:39.304617+00	POST_TRANSACTION	TRANSACTION	53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	/v1/transactions/53aae6ef-7ef0-45b5-ba07-c61aea2ba5be
3e916d44-ca32-4b1c-88ee-158b8dba80f1	4b5ca80f-4bdd-43f7-8a1f-16441770025f	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\xfb90541d51fc0f155777af5cb0801dd576c40621af8c4c7eb4bb11207729fec2	567b828e-1ca6-428d-b191-d94f3ec420bc	201	{"id":"567b828e-1ca6-428d-b191-d94f3ec420bc","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:32:39.602528Z","createdAt":"2026-12-25T19:32:39.595265Z","bookingSeq":2,"createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"567b828e-1ca6-428d-b191-d94f3ec420bc","accountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-25T19:32:39.602528Z"},{"transactionId":"567b828e-1ca6-428d-b191-d94f3ec420bc","accountId":"e4a9dbf2-7de7-49fc-a4d2-256c4c929a02","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-25T19:32:39.602528Z"}]}	2026-12-25 19:32:39.595265+00	2026-12-25 19:32:39.595265+00	POST_TRANSACTION	TRANSACTION	567b828e-1ca6-428d-b191-d94f3ec420bc	/v1/transactions/567b828e-1ca6-428d-b191-d94f3ec420bc
3e916d44-ca32-4b1c-88ee-158b8dba80f1	8377f3a6-b221-4398-91d4-e909f00e161f	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\xe39a36f8c693c5181d7b79fcd3d7905fb2b105991766205a9667dfce4b13829e	0fd567ef-e46b-41cd-bf48-8f5fc3755e77	201	{"id":"0fd567ef-e46b-41cd-bf48-8f5fc3755e77","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","status":"POSTED","kind":"REVERSAL","description":"Reversal of 567b828e-1ca6-428d-b191-d94f3ec420bc","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:32:39.687835Z","createdAt":"2026-12-25T19:32:39.670812Z","bookingSeq":3,"createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","reversesTransactionId":"567b828e-1ca6-428d-b191-d94f3ec420bc","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"0fd567ef-e46b-41cd-bf48-8f5fc3755e77","accountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-25T19:32:39.687835Z"},{"transactionId":"0fd567ef-e46b-41cd-bf48-8f5fc3755e77","accountId":"e4a9dbf2-7de7-49fc-a4d2-256c4c929a02","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-25T19:32:39.687835Z"}]}	2026-12-25 19:32:39.670812+00	2026-12-25 19:32:39.670812+00	REVERSE_TRANSACTION	TRANSACTION	0fd567ef-e46b-41cd-bf48-8f5fc3755e77	/v1/transactions/0fd567ef-e46b-41cd-bf48-8f5fc3755e77
3e916d44-ca32-4b1c-88ee-158b8dba80f1	21ef47c0-0169-48e4-a88a-acb4d76499f0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\x3755dd225d489998118e6ca737650d4232b86a86e93cd55d1eb61859c31b2044	61e3570f-eb20-46c0-869a-dec83a5699fe	201	{"id":"61e3570f-eb20-46c0-869a-dec83a5699fe","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:32:39.771252Z","createdAt":"2026-12-25T19:32:39.760719Z","bookingSeq":4,"createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","reversesTransactionId":null,"adjustsTransactionId":"567b828e-1ca6-428d-b191-d94f3ec420bc","reason":"bank fee correction","entries":[{"transactionId":"61e3570f-eb20-46c0-869a-dec83a5699fe","accountId":"0ea7a6a0-64cd-4b4b-83eb-1a1785e69a2f","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:32:39.771252Z"},{"transactionId":"61e3570f-eb20-46c0-869a-dec83a5699fe","accountId":"3683b2d8-36b2-402b-baf4-8c4f88314077","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:32:39.771252Z"}]}	2026-12-25 19:32:39.760719+00	2026-12-25 19:32:39.760719+00	POST_TRANSACTION	TRANSACTION	61e3570f-eb20-46c0-869a-dec83a5699fe	/v1/transactions/61e3570f-eb20-46c0-869a-dec83a5699fe
3e916d44-ca32-4b1c-88ee-158b8dba80f1	9ea3d35f-100e-4043-a5f0-928564bb8529	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\x7fcc613b281cad04b22bc3ae68ce691730dc98a4c803ab25f206217c60bdd612	f9f2cd5e-6cf1-474e-8572-3d1caa846c35	201	{"id":"c84a024b-7849-4cdb-b82c-7756da4987bf","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","state":"AUTHORIZED","sourceAccountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","destinationAccountId":"b6b8f571-2418-4163-aedd-f555b5ffc5d8","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"f9f2cd5e-6cf1-474e-8572-3d1caa846c35","captureTransactionId":null,"expiresAt":"2026-12-26T19:32:39.802944Z","createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","closedBy":null,"createdAt":"2026-12-25T19:32:39.834077Z","closedAt":null}	2026-12-25 19:32:39.834077+00	2026-12-25 19:32:39.834077+00	AUTHORIZE_HOLD	HOLD	c84a024b-7849-4cdb-b82c-7756da4987bf	/v1/holds/c84a024b-7849-4cdb-b82c-7756da4987bf
3e916d44-ca32-4b1c-88ee-158b8dba80f1	198d2990-8498-4e35-b95c-6eed2166b7cd	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\xc79ce3b52a20a4816f41407b6372d58d8ca20203987c0c87582ee0b11623e28b	046b42cf-dbc0-4751-b118-37ef679c08c3	200	{"id":"c84a024b-7849-4cdb-b82c-7756da4987bf","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","state":"CAPTURED","sourceAccountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","destinationAccountId":"b6b8f571-2418-4163-aedd-f555b5ffc5d8","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"f9f2cd5e-6cf1-474e-8572-3d1caa846c35","captureTransactionId":"046b42cf-dbc0-4751-b118-37ef679c08c3","expiresAt":"2026-12-26T19:32:39.802944Z","createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","closedBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","createdAt":"2026-12-25T19:32:39.834077Z","closedAt":"2026-12-25T19:32:39.917719Z"}	2026-12-25 19:32:39.917719+00	2026-12-25 19:32:39.917719+00	CAPTURE_HOLD	HOLD	c84a024b-7849-4cdb-b82c-7756da4987bf	/v1/holds/c84a024b-7849-4cdb-b82c-7756da4987bf
3e916d44-ca32-4b1c-88ee-158b8dba80f1	ca1b5749-51fa-4b00-950d-ba4fdff67fec	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\x446f684d92c72d401dec78904bf529594594a03e898a617fada73eab8ef59574	ee5dbea8-8524-41a9-b1e9-0f4675194a27	201	{"id":"4eb25377-1efa-42fc-84a1-e7c2edaac73d","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","state":"AUTHORIZED","sourceAccountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","destinationAccountId":"b6b8f571-2418-4163-aedd-f555b5ffc5d8","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"ee5dbea8-8524-41a9-b1e9-0f4675194a27","captureTransactionId":null,"expiresAt":"2026-12-26T19:32:39.989144Z","createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","closedBy":null,"createdAt":"2026-12-25T19:32:40.005507Z","closedAt":null}	2026-12-25 19:32:40.005507+00	2026-12-25 19:32:40.005507+00	AUTHORIZE_HOLD	HOLD	4eb25377-1efa-42fc-84a1-e7c2edaac73d	/v1/holds/4eb25377-1efa-42fc-84a1-e7c2edaac73d
3e916d44-ca32-4b1c-88ee-158b8dba80f1	6f26cd19-7dbc-4f45-a76d-55a959dbe339	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\xcabda06eca596a98f6fcd84fbce84b72b58fa39f3546502f706a2aa5b7369954	\N	200	{"id":"4eb25377-1efa-42fc-84a1-e7c2edaac73d","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","state":"RELEASED","sourceAccountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","destinationAccountId":"b6b8f571-2418-4163-aedd-f555b5ffc5d8","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"ee5dbea8-8524-41a9-b1e9-0f4675194a27","captureTransactionId":null,"expiresAt":"2026-12-26T19:32:39.989144Z","createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","closedBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","createdAt":"2026-12-25T19:32:40.005507Z","closedAt":"2026-12-25T19:32:40.070905Z"}	2026-12-25 19:32:40.070905+00	2026-12-25 19:32:40.070905+00	RELEASE_HOLD	HOLD	4eb25377-1efa-42fc-84a1-e7c2edaac73d	/v1/holds/4eb25377-1efa-42fc-84a1-e7c2edaac73d
3e916d44-ca32-4b1c-88ee-158b8dba80f1	e7c0a648-60b6-458f-b0c6-b2a2048ca999	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\xab792768842d8f4dddd903ec1b49c97780c79407e13fb59ef1da7fc63b9a2ace	c6caacf5-6999-4e6c-a721-f26573c6b3fc	201	{"id":"39fbadf1-706d-47a1-bff4-7a09de4caef5","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","state":"AUTHORIZED","sourceAccountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","destinationAccountId":"b6b8f571-2418-4163-aedd-f555b5ffc5d8","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"c6caacf5-6999-4e6c-a721-f26573c6b3fc","captureTransactionId":null,"expiresAt":"2026-12-26T19:32:40.098899Z","createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","closedBy":null,"createdAt":"2026-12-25T19:32:40.118273Z","closedAt":null}	2026-12-25 19:32:40.118273+00	2026-12-25 19:32:40.118273+00	AUTHORIZE_HOLD	HOLD	39fbadf1-706d-47a1-bff4-7a09de4caef5	/v1/holds/39fbadf1-706d-47a1-bff4-7a09de4caef5
3e916d44-ca32-4b1c-88ee-158b8dba80f1	b73020e5-87fa-4a65-92ce-64315ccd9b92	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\x966198bde1538f8f904c4500a09470dd663652e624e03e2d1d0cfe5b1a7d85ad	4415b1bb-ae83-44b8-b1b1-a36170fc80cb	201	{"id":"4415b1bb-ae83-44b8-b1b1-a36170fc80cb","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-25T19:32:40.226553Z","bookingSeq":9,"createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"4415b1bb-ae83-44b8-b1b1-a36170fc80cb","accountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"4415b1bb-ae83-44b8-b1b1-a36170fc80cb","accountId":"e4a9dbf2-7de7-49fc-a4d2-256c4c929a02","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-25 19:32:40.226553+00	2026-12-25 19:32:40.226553+00	POST_TRANSACTION	TRANSACTION	4415b1bb-ae83-44b8-b1b1-a36170fc80cb	/v1/transactions/4415b1bb-ae83-44b8-b1b1-a36170fc80cb
3e916d44-ca32-4b1c-88ee-158b8dba80f1	fb95dc8f-21ac-4c0a-ba6d-db8f6f261039	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	\\x8abe6126b214b18117536e33ac7af8035f4f5f52fc04ce83256738e932bc6561	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	201	{"id":"50aba10f-2247-4cf8-a1a3-b5044bc9a6e4","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","transactionId":"0f7f9a78-7e2b-4b05-8839-070fcb44b2ed","sourceAccountId":"d881d89a-9f37-4bca-a88d-01d98fa5d038","targetAccountId":"766e9d3d-652d-4554-a768-507083ce1b63","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"3e916d44-ca32-4b1c-88ee-158b8dba80f1","createdAt":"2026-12-25T19:32:40.485936Z"}	2026-12-25 19:32:40.485936+00	2026-12-25 19:32:40.485936+00	CONVERT_FX	FX_CONVERSION	50aba10f-2247-4cf8-a1a3-b5044bc9a6e4	/v1/fx-conversions/50aba10f-2247-4cf8-a1a3-b5044bc9a6e4
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason) FROM stdin;
53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	transfer	2026-12-25 19:32:39.324207+00	2026-12-25 19:32:39.304617+00	1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	STANDARD	\N	\N	\N
567b828e-1ca6-428d-b191-d94f3ec420bc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	transfer	2026-12-25 19:32:39.602528+00	2026-12-25 19:32:39.595265+00	2	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	STANDARD	\N	\N	\N
0fd567ef-e46b-41cd-bf48-8f5fc3755e77	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Reversal of 567b828e-1ca6-428d-b191-d94f3ec420bc	2026-12-25 19:32:39.687835+00	2026-12-25 19:32:39.670812+00	3	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	REVERSAL	567b828e-1ca6-428d-b191-d94f3ec420bc	\N	\N
61e3570f-eb20-46c0-869a-dec83a5699fe	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	\N	2026-12-25 19:32:39.771252+00	2026-12-25 19:32:39.760719+00	4	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	ADJUSTMENT	\N	567b828e-1ca6-428d-b191-d94f3ec420bc	bank fee correction
f9f2cd5e-6cf1-474e-8572-3d1caa846c35	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ARCHIVED	\N	2026-12-25 19:32:39.843459+00	2026-12-25 19:32:39.834077+00	5	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
046b42cf-dbc0-4751-b118-37ef679c08c3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Capture of hold c84a024b-7849-4cdb-b82c-7756da4987bf	2026-12-25 19:32:39.923805+00	2026-12-25 19:32:39.917719+00	6	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_CAPTURE	\N	\N	\N
ee5dbea8-8524-41a9-b1e9-0f4675194a27	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ARCHIVED	\N	2026-12-25 19:32:40.014481+00	2026-12-25 19:32:40.005507+00	7	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
c6caacf5-6999-4e6c-a721-f26573c6b3fc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	PENDING	\N	2026-12-25 19:32:40.124804+00	2026-12-25 19:32:40.118273+00	8	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
4415b1bb-ae83-44b8-b1b1-a36170fc80cb	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-25 19:32:40.226553+00	9	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	STANDARD	\N	\N	\N
0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	\N	2026-12-25 19:32:40.513086+00	2026-12-25 19:32:40.485936+00	10	3e916d44-ca32-4b1c-88ee-158b8dba80f1	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N
a918d296-7b8e-49ed-b41b-ccaafcec2f1d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Capture of payment 161b32be-274f-453a-9443-6962e73728b0	2026-12-25 19:32:41.0476+00	2026-12-25 19:32:41.026344+00	11	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
267c6b3c-e90d-4c8e-9c49-bc97363d2dc7	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Refund fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd of payment 161b32be-274f-453a-9443-6962e73728b0	2026-12-25 19:32:41.373579+00	2026-12-25 19:32:41.357441+00	12	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	REFUND	\N	\N	\N
9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Capture of payment 09c3b692-24aa-470c-a316-b5790ca6f3ed	2026-12-25 19:32:41.615738+00	2026-12-25 19:32:41.605023+00	13	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
43c4f445-8b96-488e-89d8-2e21cc8cecaf	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Refund a2f45ee1-223f-433e-b1e9-d0a10ba99068 of payment 09c3b692-24aa-470c-a316-b5790ca6f3ed	2026-12-25 19:32:41.80758+00	2026-12-25 19:32:41.795354+00	14	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	REFUND	\N	\N	\N
afa6708a-8a3d-42be-b1ea-c0758ef1c492	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Capture of payment eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	2026-12-25 19:32:42.155497+00	2026-12-25 19:32:42.143463+00	15	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
04a50400-c29e-42d4-9af5-6dd60db110e4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ARCHIVED	Payment 239b5602-f3f8-4ead-b6d2-347f87fe61f9	2026-12-25 19:32:42.842927+00	2026-12-25 19:32:42.820154+00	16	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
f71a0386-55dc-4bde-a1e2-ccac30af902d	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Capture of hold 615655f3-ab4a-49be-b3b6-19b2629866b5	2026-12-25 19:32:42.912206+00	2026-12-25 19:32:42.892942+00	17	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_CAPTURE	\N	\N	\N
785ed0f3-ce0f-4ef3-ba29-727a5829fdeb	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Fee of hold capture 615655f3-ab4a-49be-b3b6-19b2629866b5	2026-12-25 19:32:42.899976+00	2026-12-25 19:32:42.892942+00	18	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	PAYMENT_FEE	\N	\N	\N
4cbcfb3f-7fb0-47ce-873c-5178474d7b86	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	POSTED	Refund ba26763c-7774-4379-b4a4-64aca6b184f0 of payment 239b5602-f3f8-4ead-b6d2-347f87fe61f9	2026-12-25 19:32:43.05472+00	2026-12-25 19:32:43.044209+00	19	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	REFUND	\N	\N	\N
a7b6dccb-7edf-46ae-812c-aad7ef654dfc	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	PENDING	Payment 5b282a30-d351-4b98-af93-b5469ee388bd	2026-12-25 19:32:43.154709+00	2026-12-25 19:32:43.133889+00	20	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
e840b281-7e06-415c-ab42-18fb99d64009	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ARCHIVED	Payment 6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	2026-12-25 19:32:43.244964+00	2026-12-25 19:32:43.227592+00	21	3e916d44-ca32-4b1c-88ee-158b8dba80f1	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger-11b357dd-73f2-4692-a27a-bc733ea0ef34	USD	2026-12-25 19:32:38.719825+00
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
58bf499f-3903-4d44-9c82-a58e5eddd9b1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	M1	Merchant one	USD	583fb649-5ef9-4401-9b31-aa26aae873e5	290	30	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:38.9097+00
\.


--
-- Data for Name: outbox_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.outbox_events (id, seq, aggregate_type, aggregate_id, aggregate_version, ledger_id, source_table, source_id, topic, partition_key, event_type, schema_subject, payload_json, created_at, published_at, publish_attempts, last_error) FROM stdin;
57318412-3628-47ca-a38f-9a827ade5cd0	1	LEDGER_TRANSACTION	53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	ledgerline.ledger.transactions	53aae6ef-7ef0-45b5-ba07-c61aea2ba5be	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "b933e311-eade-4a4e-90d3-13a08cde3501", "direction": "DEBIT", "account_id": "e4a9dbf2-7de7-49fc-a4d2-256c4c929a02", "amount_minor": 50000, "account_version": 1}, {"currency": "USD", "entry_id": "370a1ac8-60a4-4f06-8bfb-ec98e8d26c39", "direction": "CREDIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 50000, "account_version": 1}], "envelope": {"event_id": "57318412-3628-47ca-a38f-9a827ade5cd0", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227159324207, "recorded_at": 1798227159497431, "aggregate_id": "53aae6ef-7ef0-45b5-ba07-c61aea2ba5be", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "8f251c88-f756-46f7-9fd3-5b7820ce0dcd", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 1, "description": {"string": "transfer"}, "effective_at": 1798227159324207, "transaction_id": "53aae6ef-7ef0-45b5-ba07-c61aea2ba5be", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:39.304617+00	\N	0	\N
e7ce7341-8562-48a4-bdd7-20fb90b3c654	2	LEDGER_TRANSACTION	567b828e-1ca6-428d-b191-d94f3ec420bc	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	567b828e-1ca6-428d-b191-d94f3ec420bc	ledgerline.ledger.transactions	567b828e-1ca6-428d-b191-d94f3ec420bc	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "a0490499-43e7-49e2-9753-cf3fd7848adf", "direction": "DEBIT", "account_id": "e4a9dbf2-7de7-49fc-a4d2-256c4c929a02", "amount_minor": 4000, "account_version": 2}, {"currency": "USD", "entry_id": "eb5a3eb7-c76d-40ce-97cf-893f54246348", "direction": "CREDIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 4000, "account_version": 2}], "envelope": {"event_id": "e7ce7341-8562-48a4-bdd7-20fb90b3c654", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227159602528, "recorded_at": 1798227159620323, "aggregate_id": "567b828e-1ca6-428d-b191-d94f3ec420bc", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "8b0b8c1b-5500-4e9f-b93f-c32b7a27581f", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 2, "description": {"string": "transfer"}, "effective_at": 1798227159602528, "transaction_id": "567b828e-1ca6-428d-b191-d94f3ec420bc", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:39.595265+00	\N	0	\N
a418961f-5021-4987-8723-a9f8a94ff8fb	3	LEDGER_TRANSACTION	0fd567ef-e46b-41cd-bf48-8f5fc3755e77	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	0fd567ef-e46b-41cd-bf48-8f5fc3755e77	ledgerline.ledger.transactions	0fd567ef-e46b-41cd-bf48-8f5fc3755e77	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "7a521b3b-f472-4db1-bd50-a985b0deb835", "direction": "DEBIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 4000, "account_version": 3}, {"currency": "USD", "entry_id": "c0b18d34-ea53-4f4b-847c-a9d1804198c9", "direction": "CREDIT", "account_id": "e4a9dbf2-7de7-49fc-a4d2-256c4c929a02", "amount_minor": 4000, "account_version": 3}], "envelope": {"event_id": "a418961f-5021-4987-8723-a9f8a94ff8fb", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227159687835, "recorded_at": 1798227159713052, "aggregate_id": "0fd567ef-e46b-41cd-bf48-8f5fc3755e77", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "d68313c6-18ff-4f6f-8cae-c3b0cf4ae43a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 3, "description": {"string": "Reversal of 567b828e-1ca6-428d-b191-d94f3ec420bc"}, "effective_at": 1798227159687835, "transaction_id": "0fd567ef-e46b-41cd-bf48-8f5fc3755e77", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": {"string": "567b828e-1ca6-428d-b191-d94f3ec420bc"}}	2026-12-25 19:32:39.670812+00	\N	0	\N
290e8535-d90a-4ed9-bebf-2e77967a8aee	4	LEDGER_TRANSACTION	61e3570f-eb20-46c0-869a-dec83a5699fe	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	61e3570f-eb20-46c0-869a-dec83a5699fe	ledgerline.ledger.transactions	61e3570f-eb20-46c0-869a-dec83a5699fe	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "bank fee correction"}, "entries": [{"currency": "USD", "entry_id": "9f97bcf1-3b97-4632-b0a3-f50ffcda72b6", "direction": "DEBIT", "account_id": "3683b2d8-36b2-402b-baf4-8c4f88314077", "amount_minor": 10, "account_version": 1}, {"currency": "USD", "entry_id": "289ae00a-d84d-4855-8688-9d91c4cb267a", "direction": "CREDIT", "account_id": "0ea7a6a0-64cd-4b4b-83eb-1a1785e69a2f", "amount_minor": 10, "account_version": 1}], "envelope": {"event_id": "290e8535-d90a-4ed9-bebf-2e77967a8aee", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227159771252, "recorded_at": 1798227159787702, "aggregate_id": "61e3570f-eb20-46c0-869a-dec83a5699fe", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "3480744b-8aec-413b-866f-a26603f4288d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 4, "description": null, "effective_at": 1798227159771252, "transaction_id": "61e3570f-eb20-46c0-869a-dec83a5699fe", "external_reference": null, "adjusts_transaction_id": {"string": "567b828e-1ca6-428d-b191-d94f3ec420bc"}, "reverses_transaction_id": null}	2026-12-25 19:32:39.760719+00	\N	0	\N
3cbbb837-063b-4b14-8840-b09290736ea9	5	LEDGER_TRANSACTION	046b42cf-dbc0-4751-b118-37ef679c08c3	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	046b42cf-dbc0-4751-b118-37ef679c08c3	ledgerline.ledger.transactions	046b42cf-dbc0-4751-b118-37ef679c08c3	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "a87020bb-23ef-48b0-a0fe-e70fadfa5c93", "direction": "DEBIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 900, "account_version": 6}, {"currency": "USD", "entry_id": "a72736ca-4b8b-4355-afd5-d7586e498a72", "direction": "CREDIT", "account_id": "b6b8f571-2418-4163-aedd-f555b5ffc5d8", "amount_minor": 900, "account_version": 3}], "envelope": {"event_id": "3cbbb837-063b-4b14-8840-b09290736ea9", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227159923805, "recorded_at": 1798227159962611, "aggregate_id": "046b42cf-dbc0-4751-b118-37ef679c08c3", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "95ac6023-7f6e-4e90-9cbc-753c57c2fb0d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 6, "description": {"string": "Capture of hold c84a024b-7849-4cdb-b82c-7756da4987bf"}, "effective_at": 1798227159923805, "transaction_id": "046b42cf-dbc0-4751-b118-37ef679c08c3", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:39.917719+00	\N	0	\N
a28f1e54-c0c6-46be-9cc5-b737902220bf	6	LEDGER_TRANSACTION	4415b1bb-ae83-44b8-b1b1-a36170fc80cb	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	4415b1bb-ae83-44b8-b1b1-a36170fc80cb	ledgerline.ledger.transactions	4415b1bb-ae83-44b8-b1b1-a36170fc80cb	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "0975f326-a138-4bb2-9fa1-8a01caca9459", "direction": "DEBIT", "account_id": "e4a9dbf2-7de7-49fc-a4d2-256c4c929a02", "amount_minor": 2500, "account_version": 4}, {"currency": "USD", "entry_id": "5337c7db-b1ac-48c5-9e0c-7cb66e330ca6", "direction": "CREDIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 2500, "account_version": 10}], "envelope": {"event_id": "a28f1e54-c0c6-46be-9cc5-b737902220bf", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1794355200000000, "recorded_at": 1798227160254602, "aggregate_id": "4415b1bb-ae83-44b8-b1b1-a36170fc80cb", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "fe63b14a-b2f4-4901-92fb-186686e31609", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 9, "description": {"string": "transfer"}, "effective_at": 1794355200000000, "transaction_id": "4415b1bb-ae83-44b8-b1b1-a36170fc80cb", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:40.226553+00	\N	0	\N
b506da10-63f7-495e-abd4-a666822fc7ac	7	ACCOUNTING_PERIOD	93802219-d335-4346-bbf7-7b4c31f47763	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	accounting_periods	93802219-d335-4346-bbf7-7b4c31f47763	ledgerline.periods	93802219-d335-4346-bbf7-7b4c31f47763	AccountingPeriodClosed	com.ledgerline.events.v1.AccountingPeriodClosed	{"ends_at": 1796083200000000, "envelope": {"event_id": "b506da10-63f7-495e-abd4-a666822fc7ac", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "AccountingPeriodClosed", "occurred_at": 1798227160306610, "recorded_at": 1798227160324979, "aggregate_id": "93802219-d335-4346-bbf7-7b4c31f47763", "aggregate_type": "ACCOUNTING_PERIOD", "correlation_id": "cac0a2e2-c0f4-45e4-88ed-3d2f7f79a02a", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798227160306610, "closed_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "period_id": "93802219-d335-4346-bbf7-7b4c31f47763", "starts_at": 1793491200000000, "closing_balances": [{"currency": "USD", "account_id": "0ea7a6a0-64cd-4b4b-83eb-1a1785e69a2f", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "301b12cc-7da8-4d19-9a20-a9b98a9a7e83", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "3683b2d8-36b2-402b-baf4-8c4f88314077", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "57a85459-c5eb-4459-adf6-a5486cf9ed27", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "b38901d5-6130-4c2f-b6b2-60b938c65070", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "b6b8f571-2418-4163-aedd-f555b5ffc5d8", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "posted_debits_minor": 0, "posted_credits_minor": 2500}, {"currency": "USD", "account_id": "d8a13eca-d3d1-4908-a42d-00264e3fe240", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "e46ef440-6f9d-494a-bb3c-134cc54dbcc5", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "e4a9dbf2-7de7-49fc-a4d2-256c4c929a02", "posted_debits_minor": 2500, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "ee4912c4-0b9e-4a63-820d-3151d3a45879", "posted_debits_minor": 0, "posted_credits_minor": 0}]}	2026-12-25 19:32:40.293998+00	\N	0	\N
41b6c564-6b81-4bc5-b530-7d9b69f59f31	8	LEDGER_TRANSACTION	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	ledgerline.ledger.transactions	0f7f9a78-7e2b-4b05-8839-070fcb44b2ed	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "FX_CONVERSION", "reason": null, "entries": [{"currency": "USD", "entry_id": "671b49af-3318-4f8a-a663-9593fd8c2093", "direction": "DEBIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 1000, "account_version": 11}, {"currency": "USD", "entry_id": "15605169-b57b-4248-80df-1ed634535086", "direction": "CREDIT", "account_id": "e46ef440-6f9d-494a-bb3c-134cc54dbcc5", "amount_minor": 1000, "account_version": 1}, {"currency": "EUR", "entry_id": "31be7897-a9cb-4db5-b9bf-314b6d9b3652", "direction": "DEBIT", "account_id": "0ff1993d-ace7-43e9-86a1-e491a8c0f9d5", "amount_minor": 1084, "account_version": 1}, {"currency": "EUR", "entry_id": "ab484ef4-ad6d-45a1-9446-1be908a8e327", "direction": "CREDIT", "account_id": "766e9d3d-652d-4554-a768-507083ce1b63", "amount_minor": 1084, "account_version": 1}], "envelope": {"event_id": "41b6c564-6b81-4bc5-b530-7d9b69f59f31", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227160513086, "recorded_at": 1798227160531130, "aggregate_id": "0f7f9a78-7e2b-4b05-8839-070fcb44b2ed", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "00b5458b-86f9-4f95-9d94-4b30c5b85f02", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 10, "description": null, "effective_at": 1798227160513086, "transaction_id": "0f7f9a78-7e2b-4b05-8839-070fcb44b2ed", "external_reference": {"string": "fx-upgrade"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:40.485936+00	\N	0	\N
929dbe35-1ebe-4d1a-842b-752bef62b482	9	FX_CONVERSION	50aba10f-2247-4cf8-a1a3-b5044bc9a6e4	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	fx_conversions	50aba10f-2247-4cf8-a1a3-b5044bc9a6e4	ledgerline.fx	50aba10f-2247-4cf8-a1a3-b5044bc9a6e4	FxConversionExecuted	com.ledgerline.events.v1.FxConversionExecuted	{"rate": "1.0845", "envelope": {"event_id": "929dbe35-1ebe-4d1a-842b-752bef62b482", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "FxConversionExecuted", "occurred_at": 1798227160513086, "recorded_at": 1798227160548795, "aggregate_id": "50aba10f-2247-4cf8-a1a3-b5044bc9a6e4", "aggregate_type": "FX_CONVERSION", "correlation_id": "00b5458b-86f9-4f95-9d94-4b30c5b85f02", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "rate_source": "treasury-desk", "effective_at": 1798227160513086, "conversion_id": "50aba10f-2247-4cf8-a1a3-b5044bc9a6e4", "rounding_mode": "HALF_EVEN", "residual_minor": "0.5", "transaction_id": "0f7f9a78-7e2b-4b05-8839-070fcb44b2ed", "quote_reference": "quote-upgrade", "source_currency": "USD", "target_currency": "EUR", "source_account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "target_account_id": "766e9d3d-652d-4554-a768-507083ce1b63", "source_amount_minor": 1000, "target_amount_minor": 1084, "unrounded_target_minor": "1084.5"}	2026-12-25 19:32:40.485936+00	\N	0	\N
d8d29b6d-890d-4b02-a932-ee548a11026b	10	PAYMENT	161b32be-274f-453a-9443-6962e73728b0	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	1b343149-1b95-4a5f-944d-31e3fb53055a	ledgerline.payments	161b32be-274f-453a-9443-6962e73728b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d8d29b6d-890d-4b02-a932-ee548a11026b", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227160624834, "recorded_at": 1798227160661448, "aggregate_id": "161b32be-274f-453a-9443-6962e73728b0", "aggregate_type": "PAYMENT", "correlation_id": "65c89aa8-5d69-48cf-b627-cfb0cf396ad9", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "161b32be-274f-453a-9443-6962e73728b0", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227160624834}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:40.624834+00	\N	0	\N
bd7cf901-e4f6-4415-a349-b7d100416a24	11	PAYMENT	161b32be-274f-453a-9443-6962e73728b0	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	71afad98-f8b0-4069-ae69-e0f5c5f35bd5	ledgerline.payments	161b32be-274f-453a-9443-6962e73728b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "bd7cf901-e4f6-4415-a349-b7d100416a24", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227160624834, "recorded_at": 1798227160742105, "aggregate_id": "161b32be-274f-453a-9443-6962e73728b0", "aggregate_type": "PAYMENT", "correlation_id": "65c89aa8-5d69-48cf-b627-cfb0cf396ad9", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZING", "attempt_id": {"string": "73008857-f0f3-411d-884f-2f04ccec052d"}, "payment_id": "161b32be-274f-453a-9443-6962e73728b0", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227160624834}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:40.624834+00	\N	0	\N
69ec1f99-27c0-41f5-8a6a-40d2cef99a40	12	PAYMENT	161b32be-274f-453a-9443-6962e73728b0	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	4eab75f3-9384-4080-9fb7-40a071a535d5	ledgerline.payments	161b32be-274f-453a-9443-6962e73728b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CALLBACK_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "69ec1f99-27c0-41f5-8a6a-40d2cef99a40", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227160875071, "recorded_at": 1798227160922927, "aggregate_id": "161b32be-274f-453a-9443-6962e73728b0", "aggregate_type": "PAYMENT", "correlation_id": "a16c396b-2cc4-4784-a593-d4db807d8814", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "AUTHORIZED", "attempt_id": {"string": "73008857-f0f3-411d-884f-2f04ccec052d"}, "payment_id": "161b32be-274f-453a-9443-6962e73728b0", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227160624834}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:40.875071+00	\N	0	\N
4ed4ffe3-b32d-4759-84d6-944c8d5976ba	13	PAYMENT	161b32be-274f-453a-9443-6962e73728b0	4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	8780d01b-fea6-4c3a-bdfc-6806d0e47021	ledgerline.payments	161b32be-274f-453a-9443-6962e73728b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4ed4ffe3-b32d-4759-84d6-944c8d5976ba", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227160955386, "recorded_at": 1798227160990627, "aggregate_id": "161b32be-274f-453a-9443-6962e73728b0", "aggregate_type": "PAYMENT", "correlation_id": "65c89aa8-5d69-48cf-b627-cfb0cf396ad9", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CAPTURING", "attempt_id": {"string": "06affe8c-ef2a-48bc-ba72-f6be5187217f"}, "payment_id": "161b32be-274f-453a-9443-6962e73728b0", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227160624834}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:40.955386+00	\N	0	\N
156cdef3-2b49-49bc-896c-200644ed2fd7	14	LEDGER_TRANSACTION	a918d296-7b8e-49ed-b41b-ccaafcec2f1d	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	a918d296-7b8e-49ed-b41b-ccaafcec2f1d	ledgerline.ledger.transactions	a918d296-7b8e-49ed-b41b-ccaafcec2f1d	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "aa74c89f-082f-4e3b-9f2b-464e88834857", "direction": "DEBIT", "account_id": "b38901d5-6130-4c2f-b6b2-60b938c65070", "amount_minor": 10000, "account_version": 1}, {"currency": "USD", "entry_id": "9e47423e-adfc-402d-a5f1-8f79aedc8c5b", "direction": "CREDIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 9680, "account_version": 1}, {"currency": "USD", "entry_id": "59bd1d80-3984-4110-af7c-3be351d218e6", "direction": "CREDIT", "account_id": "d8a13eca-d3d1-4908-a42d-00264e3fe240", "amount_minor": 320, "account_version": 1}], "envelope": {"event_id": "156cdef3-2b49-49bc-896c-200644ed2fd7", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227161047600, "recorded_at": 1798227161075363, "aggregate_id": "a918d296-7b8e-49ed-b41b-ccaafcec2f1d", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "65c89aa8-5d69-48cf-b627-cfb0cf396ad9", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 11, "description": {"string": "Capture of payment 161b32be-274f-453a-9443-6962e73728b0"}, "effective_at": 1798227161047600, "transaction_id": "a918d296-7b8e-49ed-b41b-ccaafcec2f1d", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:41.026344+00	\N	0	\N
32347bff-5429-49a4-8bbf-70a8d54160b9	15	PAYMENT	161b32be-274f-453a-9443-6962e73728b0	5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	d8a2b95c-34fb-441d-b991-d47d75d3fc01	ledgerline.payments	161b32be-274f-453a-9443-6962e73728b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "32347bff-5429-49a4-8bbf-70a8d54160b9", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161026344, "recorded_at": 1798227161093671, "aggregate_id": "161b32be-274f-453a-9443-6962e73728b0", "aggregate_type": "PAYMENT", "correlation_id": "65c89aa8-5d69-48cf-b627-cfb0cf396ad9", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 320}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CAPTURED", "attempt_id": {"string": "06affe8c-ef2a-48bc-ba72-f6be5187217f"}, "payment_id": "161b32be-274f-453a-9443-6962e73728b0", "from_status": {"string": "CAPTURING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227160624834}, "captured_amount_minor": {"long": 10000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.026344+00	\N	0	\N
5fee44ca-066e-40b4-88da-4f975a85aea2	31	PAYMENT	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	0f37ce87-ca12-4dc0-91d5-07950bd034c0	ledgerline.payments	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5fee44ca-066e-40b4-88da-4f975a85aea2", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162099811, "recorded_at": 1798227162124766, "aggregate_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "aggregate_type": "PAYMENT", "correlation_id": "156dc640-2540-4ea6-8732-326421bce62f", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CAPTURING", "attempt_id": {"string": "904f9e37-afce-4b20-9fa5-8a16af508fbc"}, "payment_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227161930596}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.099811+00	\N	0	\N
1422ab1b-e645-4655-8f34-72da63bd4400	32	LEDGER_TRANSACTION	afa6708a-8a3d-42be-b1ea-c0758ef1c492	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	afa6708a-8a3d-42be-b1ea-c0758ef1c492	ledgerline.ledger.transactions	afa6708a-8a3d-42be-b1ea-c0758ef1c492	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "927248f0-6ed5-41dc-966d-596c1e98ad3e", "direction": "DEBIT", "account_id": "b38901d5-6130-4c2f-b6b2-60b938c65070", "amount_minor": 3500, "account_version": 5}, {"currency": "USD", "entry_id": "b5fd3e09-9f48-4b4d-8711-5eb2dbe71921", "direction": "CREDIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 3368, "account_version": 5}, {"currency": "USD", "entry_id": "fc984691-8485-42fb-a7db-e21726c26c40", "direction": "CREDIT", "account_id": "d8a13eca-d3d1-4908-a42d-00264e3fe240", "amount_minor": 132, "account_version": 3}], "envelope": {"event_id": "1422ab1b-e645-4655-8f34-72da63bd4400", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227162155497, "recorded_at": 1798227162178548, "aggregate_id": "afa6708a-8a3d-42be-b1ea-c0758ef1c492", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "156dc640-2540-4ea6-8732-326421bce62f", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 15, "description": {"string": "Capture of payment eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c"}, "effective_at": 1798227162155497, "transaction_id": "afa6708a-8a3d-42be-b1ea-c0758ef1c492", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:42.143463+00	\N	0	\N
5129edcd-89b4-41a7-b4d3-9fbea24cf432	33	PAYMENT	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	fa560091-82db-4d6d-b1f7-63876e3465d1	ledgerline.payments	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5129edcd-89b4-41a7-b4d3-9fbea24cf432", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162143463, "recorded_at": 1798227162214591, "aggregate_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "aggregate_type": "PAYMENT", "correlation_id": "156dc640-2540-4ea6-8732-326421bce62f", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 132}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CAPTURED", "attempt_id": {"string": "904f9e37-afce-4b20-9fa5-8a16af508fbc"}, "payment_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "from_status": {"string": "CAPTURING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227161930596}, "captured_amount_minor": {"long": 3500}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.143463+00	\N	0	\N
7a486e9a-f0f8-407d-8bd4-82e43ba887cd	45	PAYMENT	239b5602-f3f8-4ead-b6d2-347f87fe61f9	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	d76d692d-6818-47b1-9f58-b0787019fcc4	ledgerline.payments	239b5602-f3f8-4ead-b6d2-347f87fe61f9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7a486e9a-f0f8-407d-8bd4-82e43ba887cd", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162820154, "recorded_at": 1798227162834003, "aggregate_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "aggregate_type": "PAYMENT", "correlation_id": "a7b252a3-1d38-4a9c-9ff8-c3f1e5211eb6", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798227162820154}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:42.820154+00	\N	0	\N
98ffbb93-5a91-41d1-93bc-de22f10091cf	16	PAYMENT	161b32be-274f-453a-9443-6962e73728b0	6	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	8b4a6e56-bc6a-4168-93b8-bccfa0e6ebca	ledgerline.payments	161b32be-274f-453a-9443-6962e73728b0	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 3000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "98ffbb93-5a91-41d1-93bc-de22f10091cf", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "RefundStatusChanged", "occurred_at": 1798227161298543, "recorded_at": 1798227161329178, "aggregate_id": "161b32be-274f-453a-9443-6962e73728b0", "aggregate_type": "PAYMENT", "correlation_id": "ba81642f-5e05-4311-bb76-b8abd73c7151", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 320}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "refund_id": "fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd", "attempt_id": {"string": "ebb0e400-e896-417e-86c7-3d157a9a0824"}, "payment_id": "161b32be-274f-453a-9443-6962e73728b0", "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 3000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798227161308212}, "external_reference": null, "payment_created_at": {"long": 1798227160624834}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.298543+00	\N	0	\N
f1018bbe-1ac8-48fa-a8f6-a894007f698a	17	LEDGER_TRANSACTION	267c6b3c-e90d-4c8e-9c49-bc97363d2dc7	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	267c6b3c-e90d-4c8e-9c49-bc97363d2dc7	ledgerline.ledger.transactions	267c6b3c-e90d-4c8e-9c49-bc97363d2dc7	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "ef70746c-0ce9-410a-9424-9febbbd32bdd", "direction": "DEBIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 3000, "account_version": 2}, {"currency": "USD", "entry_id": "f8a8b2e7-ce1d-47b2-b98c-e7853380a140", "direction": "CREDIT", "account_id": "b38901d5-6130-4c2f-b6b2-60b938c65070", "amount_minor": 3000, "account_version": 2}], "envelope": {"event_id": "f1018bbe-1ac8-48fa-a8f6-a894007f698a", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227161373579, "recorded_at": 1798227161390674, "aggregate_id": "267c6b3c-e90d-4c8e-9c49-bc97363d2dc7", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "ba81642f-5e05-4311-bb76-b8abd73c7151", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 12, "description": {"string": "Refund fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd of payment 161b32be-274f-453a-9443-6962e73728b0"}, "effective_at": 1798227161373579, "transaction_id": "267c6b3c-e90d-4c8e-9c49-bc97363d2dc7", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:41.357441+00	\N	0	\N
52f6f482-4809-4d65-bb0e-e7f34f66cc4c	18	PAYMENT	161b32be-274f-453a-9443-6962e73728b0	7	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	f29ebf10-14bd-4f56-8b79-fdf9847f78ab	ledgerline.payments	161b32be-274f-453a-9443-6962e73728b0	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 3000}, "currency": "USD", "envelope": {"event_id": "52f6f482-4809-4d65-bb0e-e7f34f66cc4c", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "RefundStatusChanged", "occurred_at": 1798227161357441, "recorded_at": 1798227161407450, "aggregate_id": "161b32be-274f-453a-9443-6962e73728b0", "aggregate_type": "PAYMENT", "correlation_id": "ba81642f-5e05-4311-bb76-b8abd73c7151", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 320}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "refund_id": "fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd", "attempt_id": {"string": "ebb0e400-e896-417e-86c7-3d157a9a0824"}, "payment_id": "161b32be-274f-453a-9443-6962e73728b0", "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 3000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798227161308212}, "external_reference": null, "payment_created_at": {"long": 1798227160624834}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": {"string": "267c6b3c-e90d-4c8e-9c49-bc97363d2dc7"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.357441+00	\N	0	\N
111d77ae-a160-450e-9a6a-2a210b3c4ff3	19	PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	0ede9c02-df14-4145-ac1a-9301d6e81f15	ledgerline.payments	09c3b692-24aa-470c-a316-b5790ca6f3ed	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "111d77ae-a160-450e-9a6a-2a210b3c4ff3", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161486547, "recorded_at": 1798227161500887, "aggregate_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "aggregate_type": "PAYMENT", "correlation_id": "586ce614-d90d-4254-b7c6-f96d76cc9d10", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227161486547}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:41.486547+00	\N	0	\N
87914176-ccc7-4aff-8920-317e2989e64e	20	PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	d39ea8e5-85bb-4f43-a3cd-0303611964fe	ledgerline.payments	09c3b692-24aa-470c-a316-b5790ca6f3ed	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "87914176-ccc7-4aff-8920-317e2989e64e", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161486547, "recorded_at": 1798227161521166, "aggregate_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "aggregate_type": "PAYMENT", "correlation_id": "586ce614-d90d-4254-b7c6-f96d76cc9d10", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZING", "attempt_id": {"string": "6970ce43-9834-48f0-be1e-c4e1f5b40540"}, "payment_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227161486547}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.486547+00	\N	0	\N
8b2b82b9-e968-42d2-8515-8fbeeff06dc4	21	PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	5b179fb0-a145-406a-b001-3b7c4682d685	ledgerline.payments	09c3b692-24aa-470c-a316-b5790ca6f3ed	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "8b2b82b9-e968-42d2-8515-8fbeeff06dc4", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161541832, "recorded_at": 1798227161558583, "aggregate_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "aggregate_type": "PAYMENT", "correlation_id": "586ce614-d90d-4254-b7c6-f96d76cc9d10", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZED", "attempt_id": {"string": "6970ce43-9834-48f0-be1e-c4e1f5b40540"}, "payment_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227161486547}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.541832+00	\N	0	\N
9ec77ac2-1b29-41f8-b684-8db232c144f2	22	PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	73b7ec9a-fc67-4a13-951e-7f7e132e2b94	ledgerline.payments	09c3b692-24aa-470c-a316-b5790ca6f3ed	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "9ec77ac2-1b29-41f8-b684-8db232c144f2", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161571147, "recorded_at": 1798227161589895, "aggregate_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "aggregate_type": "PAYMENT", "correlation_id": "586ce614-d90d-4254-b7c6-f96d76cc9d10", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CAPTURING", "attempt_id": {"string": "319146ce-d0b4-4b06-b67d-c5ad2da24d07"}, "payment_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227161486547}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.571147+00	\N	0	\N
056807b2-3fc7-48ba-a60d-3a5143394af9	23	LEDGER_TRANSACTION	9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	ledgerline.ledger.transactions	9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "05a484e0-ab66-425b-9f54-4c4f54072b7f", "direction": "DEBIT", "account_id": "b38901d5-6130-4c2f-b6b2-60b938c65070", "amount_minor": 2000, "account_version": 3}, {"currency": "USD", "entry_id": "affaec41-edde-4276-87bd-dce2313fd55b", "direction": "CREDIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 1912, "account_version": 3}, {"currency": "USD", "entry_id": "268cfd26-b95e-40c9-829a-2a44bcf19be4", "direction": "CREDIT", "account_id": "d8a13eca-d3d1-4908-a42d-00264e3fe240", "amount_minor": 88, "account_version": 2}], "envelope": {"event_id": "056807b2-3fc7-48ba-a60d-3a5143394af9", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227161615738, "recorded_at": 1798227161635122, "aggregate_id": "9c04dba7-e144-4fc3-8dd0-fe89fc958dc3", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "586ce614-d90d-4254-b7c6-f96d76cc9d10", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 13, "description": {"string": "Capture of payment 09c3b692-24aa-470c-a316-b5790ca6f3ed"}, "effective_at": 1798227161615738, "transaction_id": "9c04dba7-e144-4fc3-8dd0-fe89fc958dc3", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:41.605023+00	\N	0	\N
76dd3d14-1f50-4174-b7c8-08d568ba4a05	24	PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	d4fa8094-442c-450c-a43e-d451fe092c4f	ledgerline.payments	09c3b692-24aa-470c-a316-b5790ca6f3ed	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "76dd3d14-1f50-4174-b7c8-08d568ba4a05", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161605023, "recorded_at": 1798227161648947, "aggregate_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "aggregate_type": "PAYMENT", "correlation_id": "586ce614-d90d-4254-b7c6-f96d76cc9d10", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 88}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CAPTURED", "attempt_id": {"string": "319146ce-d0b4-4b06-b67d-c5ad2da24d07"}, "payment_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "from_status": {"string": "CAPTURING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227161486547}, "captured_amount_minor": {"long": 2000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.605023+00	\N	0	\N
f77f62bb-39d9-4b0b-bdca-04e6e9c757b7	25	PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	6	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	58e7bd22-c3c5-43e6-986c-8f60c58b7439	ledgerline.payments	09c3b692-24aa-470c-a316-b5790ca6f3ed	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 2000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f77f62bb-39d9-4b0b-bdca-04e6e9c757b7", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "RefundStatusChanged", "occurred_at": 1798227161755208, "recorded_at": 1798227161776977, "aggregate_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "aggregate_type": "PAYMENT", "correlation_id": "768f25ca-0edf-45c2-9b64-6a03862ae8d0", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 88}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "refund_id": "a2f45ee1-223f-433e-b1e9-d0a10ba99068", "attempt_id": {"string": "d3899678-7ec0-43e4-bd3b-f009cdb34a9c"}, "payment_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798227161760489}, "external_reference": null, "payment_created_at": {"long": 1798227161486547}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.755208+00	\N	0	\N
857b577f-4bbb-4bbc-96c7-f2effddb7a50	26	LEDGER_TRANSACTION	43c4f445-8b96-488e-89d8-2e21cc8cecaf	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	43c4f445-8b96-488e-89d8-2e21cc8cecaf	ledgerline.ledger.transactions	43c4f445-8b96-488e-89d8-2e21cc8cecaf	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "ea226c85-b6a0-4067-9c56-9905662313b4", "direction": "DEBIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 2000, "account_version": 4}, {"currency": "USD", "entry_id": "4f39176b-3bb6-458b-a5df-dcb2b31ba6c6", "direction": "CREDIT", "account_id": "b38901d5-6130-4c2f-b6b2-60b938c65070", "amount_minor": 2000, "account_version": 4}], "envelope": {"event_id": "857b577f-4bbb-4bbc-96c7-f2effddb7a50", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227161807580, "recorded_at": 1798227161826467, "aggregate_id": "43c4f445-8b96-488e-89d8-2e21cc8cecaf", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "768f25ca-0edf-45c2-9b64-6a03862ae8d0", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 14, "description": {"string": "Refund a2f45ee1-223f-433e-b1e9-d0a10ba99068 of payment 09c3b692-24aa-470c-a316-b5790ca6f3ed"}, "effective_at": 1798227161807580, "transaction_id": "43c4f445-8b96-488e-89d8-2e21cc8cecaf", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:41.795354+00	\N	0	\N
1d687674-91d5-42c3-bb6a-38fbe9e11a27	27	PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	7	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	f8d09b1c-558a-4180-b8dc-ede0af2978fa	ledgerline.payments	09c3b692-24aa-470c-a316-b5790ca6f3ed	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 2000}, "currency": "USD", "envelope": {"event_id": "1d687674-91d5-42c3-bb6a-38fbe9e11a27", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "RefundStatusChanged", "occurred_at": 1798227161795354, "recorded_at": 1798227161843376, "aggregate_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "aggregate_type": "PAYMENT", "correlation_id": "768f25ca-0edf-45c2-9b64-6a03862ae8d0", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 88}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "refund_id": "a2f45ee1-223f-433e-b1e9-d0a10ba99068", "attempt_id": {"string": "d3899678-7ec0-43e4-bd3b-f009cdb34a9c"}, "payment_id": "09c3b692-24aa-470c-a316-b5790ca6f3ed", "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "refund_status": "SUCCEEDED", "payment_status": "REFUNDED", "refund_created_at": {"long": 1798227161760489}, "external_reference": null, "payment_created_at": {"long": 1798227161486547}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": {"string": "43c4f445-8b96-488e-89d8-2e21cc8cecaf"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.795354+00	\N	0	\N
a965b88b-d855-4674-be30-629aec256592	28	PAYMENT	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	6395f40b-3e8b-4792-80ee-ed9974138ff8	ledgerline.payments	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a965b88b-d855-4674-be30-629aec256592", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161930596, "recorded_at": 1798227161944545, "aggregate_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "aggregate_type": "PAYMENT", "correlation_id": "cc6eef8c-53e2-46ea-8090-f5ae113a207b", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227161930596}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:41.930596+00	\N	0	\N
36fb4db8-2182-463c-841e-929f6e79add3	29	PAYMENT	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	9d33734a-b9ca-4e7d-9cc4-8677f6e0dfc2	ledgerline.payments	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "36fb4db8-2182-463c-841e-929f6e79add3", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161930596, "recorded_at": 1798227161965069, "aggregate_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "aggregate_type": "PAYMENT", "correlation_id": "cc6eef8c-53e2-46ea-8090-f5ae113a207b", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZING", "attempt_id": {"string": "1dbe0e80-7911-43fa-a01e-aae59ef1c29d"}, "payment_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227161930596}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.930596+00	\N	0	\N
03fd5028-6c83-462d-86fb-38fd8c319454	30	PAYMENT	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	f0ba741e-aef5-4af2-b670-f00bf265c065	ledgerline.payments	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "03fd5028-6c83-462d-86fb-38fd8c319454", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227161981861, "recorded_at": 1798227161997677, "aggregate_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "aggregate_type": "PAYMENT", "correlation_id": "cc6eef8c-53e2-46ea-8090-f5ae113a207b", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZED", "attempt_id": {"string": "1dbe0e80-7911-43fa-a01e-aae59ef1c29d"}, "payment_id": "eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227161930596}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:41.981861+00	\N	0	\N
72a92561-93fe-469d-a381-e195853338a3	34	PAYMENT	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	a7d60ae8-b176-4094-a794-082c8f0ef6d6	ledgerline.payments	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "72a92561-93fe-469d-a381-e195853338a3", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162321434, "recorded_at": 1798227162335057, "aggregate_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "aggregate_type": "PAYMENT", "correlation_id": "6a9d186c-758e-4e3a-bba1-12c8f3ee775f", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227162321434}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:42.321434+00	\N	0	\N
4bcd46a6-2b94-4c53-abec-2da2452430e9	35	PAYMENT	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	25c473da-f0e1-4f5d-968d-a3cef96da216	ledgerline.payments	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4bcd46a6-2b94-4c53-abec-2da2452430e9", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162321434, "recorded_at": 1798227162353979, "aggregate_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "aggregate_type": "PAYMENT", "correlation_id": "6a9d186c-758e-4e3a-bba1-12c8f3ee775f", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZING", "attempt_id": {"string": "9cd327df-2411-4bc8-b706-3d36477ea46f"}, "payment_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227162321434}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.321434+00	\N	0	\N
c5f8e58f-1291-4295-b5ee-27767349d781	36	PAYMENT	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	0496e61d-62d4-4411-8261-d17addc2b6ef	ledgerline.payments	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c5f8e58f-1291-4295-b5ee-27767349d781", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162370303, "recorded_at": 1798227162385395, "aggregate_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "aggregate_type": "PAYMENT", "correlation_id": "6a9d186c-758e-4e3a-bba1-12c8f3ee775f", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZED", "attempt_id": {"string": "9cd327df-2411-4bc8-b706-3d36477ea46f"}, "payment_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227162321434}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.370303+00	\N	0	\N
4cc5e31d-321b-4d81-b84a-fd4b31c8d045	37	PAYMENT	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	ad4bec35-aea2-423a-ba72-9bfdee4579b2	ledgerline.payments	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4cc5e31d-321b-4d81-b84a-fd4b31c8d045", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162467185, "recorded_at": 1798227162484176, "aggregate_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "aggregate_type": "PAYMENT", "correlation_id": "b993bc14-302e-4407-b1a5-25f450aff59a", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CANCELING", "attempt_id": {"string": "a976b129-88c0-4fe1-83e7-82137fd60b0a"}, "payment_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227162321434}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.467185+00	\N	0	\N
8d6313c7-58d2-46a9-a101-d57976d68fce	38	PAYMENT	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	5	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	3b545972-616b-4db7-a950-80be22db67df	ledgerline.payments	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "8d6313c7-58d2-46a9-a101-d57976d68fce", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162499499, "recorded_at": 1798227162513103, "aggregate_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "aggregate_type": "PAYMENT", "correlation_id": "b993bc14-302e-4407-b1a5-25f450aff59a", "schema_version": 1, "aggregate_version": 5}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CANCELED", "attempt_id": {"string": "a976b129-88c0-4fe1-83e7-82137fd60b0a"}, "payment_id": "1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3", "from_status": {"string": "CANCELING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227162321434}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.499499+00	\N	0	\N
fcbe6683-2dca-406e-b495-0a4e464ae290	39	PAYMENT	c603aac4-d6cc-4fba-a383-95abc870b840	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	87f5dc56-3466-46ee-9b0b-48f1946bfb05	ledgerline.payments	c603aac4-d6cc-4fba-a383-95abc870b840	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "fcbe6683-2dca-406e-b495-0a4e464ae290", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162583236, "recorded_at": 1798227162598483, "aggregate_id": "c603aac4-d6cc-4fba-a383-95abc870b840", "aggregate_type": "PAYMENT", "correlation_id": "56d39362-06ed-4b69-9958-70c0afab929a", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "c603aac4-d6cc-4fba-a383-95abc870b840", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798227162583236}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:42.583236+00	\N	0	\N
fdb89d39-005c-4757-89a2-a8aa1c1be857	40	PAYMENT	c603aac4-d6cc-4fba-a383-95abc870b840	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	b6896ca6-541a-4617-8c7f-b17c101ee7d1	ledgerline.payments	c603aac4-d6cc-4fba-a383-95abc870b840	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "fdb89d39-005c-4757-89a2-a8aa1c1be857", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162583236, "recorded_at": 1798227162615182, "aggregate_id": "c603aac4-d6cc-4fba-a383-95abc870b840", "aggregate_type": "PAYMENT", "correlation_id": "56d39362-06ed-4b69-9958-70c0afab929a", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZING", "attempt_id": {"string": "4f54fba6-741f-45fb-9f43-d763d790b347"}, "payment_id": "c603aac4-d6cc-4fba-a383-95abc870b840", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798227162583236}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.583236+00	\N	0	\N
5909da02-1069-49e1-8bdb-c71551c55396	41	PAYMENT	c603aac4-d6cc-4fba-a383-95abc870b840	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	e8fb39f7-df1e-4db8-aa4e-55d00f03b647	ledgerline.payments	c603aac4-d6cc-4fba-a383-95abc870b840	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5909da02-1069-49e1-8bdb-c71551c55396", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162630364, "recorded_at": 1798227162644009, "aggregate_id": "c603aac4-d6cc-4fba-a383-95abc870b840", "aggregate_type": "PAYMENT", "correlation_id": "56d39362-06ed-4b69-9958-70c0afab929a", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZED", "attempt_id": {"string": "4f54fba6-741f-45fb-9f43-d763d790b347"}, "payment_id": "c603aac4-d6cc-4fba-a383-95abc870b840", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798227162583236}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.630364+00	\N	0	\N
52c677dd-4784-4164-a87b-ffef05c14cdb	42	PAYMENT	31685170-ef08-4a23-9886-f4791125fe80	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	61b496ae-42b4-4cd7-b595-2229de18512b	ledgerline.payments	31685170-ef08-4a23-9886-f4791125fe80	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "52c677dd-4784-4164-a87b-ffef05c14cdb", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162708528, "recorded_at": 1798227162719530, "aggregate_id": "31685170-ef08-4a23-9886-f4791125fe80", "aggregate_type": "PAYMENT", "correlation_id": "d4816dcd-30d2-474f-9105-ba0ba582c1f7", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "31685170-ef08-4a23-9886-f4791125fe80", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227162708528}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:42.708528+00	\N	0	\N
844b6b5e-6d5f-4595-8c7e-572d93bb4e54	43	PAYMENT	31685170-ef08-4a23-9886-f4791125fe80	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	0df995b7-f275-4a91-b856-34f2acafabae	ledgerline.payments	31685170-ef08-4a23-9886-f4791125fe80	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "844b6b5e-6d5f-4595-8c7e-572d93bb4e54", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162708528, "recorded_at": 1798227162735283, "aggregate_id": "31685170-ef08-4a23-9886-f4791125fe80", "aggregate_type": "PAYMENT", "correlation_id": "d4816dcd-30d2-474f-9105-ba0ba582c1f7", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZING", "attempt_id": {"string": "01ca9c34-ffdd-49f2-b467-5acc0b70b2b7"}, "payment_id": "31685170-ef08-4a23-9886-f4791125fe80", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227162708528}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.708528+00	\N	0	\N
fe572c04-b51c-4a9b-88ea-1bc2d7462aa7	44	PAYMENT	31685170-ef08-4a23-9886-f4791125fe80	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	d3653aed-a71f-4eb6-8b9f-11d67d3f384f	ledgerline.payments	31685170-ef08-4a23-9886-f4791125fe80	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_DECLINED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "fe572c04-b51c-4a9b-88ea-1bc2d7462aa7", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162749119, "recorded_at": 1798227162761215, "aggregate_id": "31685170-ef08-4a23-9886-f4791125fe80", "aggregate_type": "PAYMENT", "correlation_id": "d4816dcd-30d2-474f-9105-ba0ba582c1f7", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "DECLINED", "attempt_id": {"string": "01ca9c34-ffdd-49f2-b467-5acc0b70b2b7"}, "payment_id": "31685170-ef08-4a23-9886-f4791125fe80", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227162708528}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:32:42.749119+00	\N	0	\N
7e004ccc-e05a-4591-9a8a-1fb67db2a75a	50	LEDGER_TRANSACTION	4cbcfb3f-7fb0-47ce-873c-5178474d7b86	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	4cbcfb3f-7fb0-47ce-873c-5178474d7b86	ledgerline.ledger.transactions	4cbcfb3f-7fb0-47ce-873c-5178474d7b86	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "ee994344-88cb-40c0-8e05-937e4515ff92", "direction": "DEBIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 1000, "account_version": 10}, {"currency": "USD", "entry_id": "2cd6d6d0-35d1-441d-a304-7a47ae1dfd74", "direction": "CREDIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 1000, "account_version": 15}], "envelope": {"event_id": "7e004ccc-e05a-4591-9a8a-1fb67db2a75a", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227163054720, "recorded_at": 1798227163067816, "aggregate_id": "4cbcfb3f-7fb0-47ce-873c-5178474d7b86", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "8cb70a8d-828f-415d-ba00-01b6f54d7a33", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 19, "description": {"string": "Refund ba26763c-7774-4379-b4a4-64aca6b184f0 of payment 239b5602-f3f8-4ead-b6d2-347f87fe61f9"}, "effective_at": 1798227163054720, "transaction_id": "4cbcfb3f-7fb0-47ce-873c-5178474d7b86", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:43.044209+00	\N	0	\N
0f374f5e-3b78-4193-98fa-d93066fb8bf8	51	PAYMENT	239b5602-f3f8-4ead-b6d2-347f87fe61f9	4	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	2e832e24-bdf1-4b03-9deb-9383efc2a8f5	ledgerline.payments	239b5602-f3f8-4ead-b6d2-347f87fe61f9	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "WALLET_REFUND_SUCCEEDED", "method": "WALLET", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 1000}, "currency": "USD", "envelope": {"event_id": "0f374f5e-3b78-4193-98fa-d93066fb8bf8", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "RefundStatusChanged", "occurred_at": 1798227163044209, "recorded_at": 1798227163080338, "aggregate_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "aggregate_type": "PAYMENT", "correlation_id": "8cb70a8d-828f-415d-ba00-01b6f54d7a33", "schema_version": 1, "aggregate_version": 4}, "fee_minor": {"long": 146}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "refund_id": "ba26763c-7774-4379-b4a4-64aca6b184f0", "attempt_id": null, "payment_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 1000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798227163048154}, "external_reference": null, "payment_created_at": {"long": 1798227162820154}, "from_payment_status": "CAPTURED", "payment_amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "refund_transaction_id": {"string": "4cbcfb3f-7fb0-47ce-873c-5178474d7b86"}, "processor_integration_code": null}	2026-12-25 19:32:43.044209+00	\N	0	\N
e4a3759a-ba97-41cc-b163-45dc7ca78fcb	46	PAYMENT	239b5602-f3f8-4ead-b6d2-347f87fe61f9	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	e4605f27-84ff-48b1-a9ba-a0a071cdbc04	ledgerline.payments	239b5602-f3f8-4ead-b6d2-347f87fe61f9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e4a3759a-ba97-41cc-b163-45dc7ca78fcb", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162820154, "recorded_at": 1798227162880327, "aggregate_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "aggregate_type": "PAYMENT", "correlation_id": "a7b252a3-1d38-4a9c-9ff8-c3f1e5211eb6", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798227162820154}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:42.820154+00	\N	0	\N
447a4002-5f46-4f1e-bb25-81404b258671	47	LEDGER_TRANSACTION	f71a0386-55dc-4bde-a1e2-ccac30af902d	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	f71a0386-55dc-4bde-a1e2-ccac30af902d	ledgerline.ledger.transactions	f71a0386-55dc-4bde-a1e2-ccac30af902d	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "a489dd76-f548-43e3-9d57-b8fcc53ae22e", "direction": "DEBIT", "account_id": "d881d89a-9f37-4bca-a88d-01d98fa5d038", "amount_minor": 4000, "account_version": 14}, {"currency": "USD", "entry_id": "47315921-04d7-4e2b-86b9-4c9d1b71b393", "direction": "CREDIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 4000, "account_version": 8}], "envelope": {"event_id": "447a4002-5f46-4f1e-bb25-81404b258671", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227162912206, "recorded_at": 1798227162940902, "aggregate_id": "f71a0386-55dc-4bde-a1e2-ccac30af902d", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a7b252a3-1d38-4a9c-9ff8-c3f1e5211eb6", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 17, "description": {"string": "Capture of hold 615655f3-ab4a-49be-b3b6-19b2629866b5"}, "effective_at": 1798227162912206, "transaction_id": "f71a0386-55dc-4bde-a1e2-ccac30af902d", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:42.892942+00	\N	0	\N
a9b0da26-e100-4dda-a924-dffd24ce4119	48	LEDGER_TRANSACTION	785ed0f3-ce0f-4ef3-ba29-727a5829fdeb	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ledger_transactions	785ed0f3-ce0f-4ef3-ba29-727a5829fdeb	ledgerline.ledger.transactions	785ed0f3-ce0f-4ef3-ba29-727a5829fdeb	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "3246be26-9be6-4253-9073-0ff2aa7cf87a", "direction": "DEBIT", "account_id": "583fb649-5ef9-4401-9b31-aa26aae873e5", "amount_minor": 146, "account_version": 9}, {"currency": "USD", "entry_id": "24948473-9c9b-4afc-b34c-a8841a7d5d51", "direction": "CREDIT", "account_id": "d8a13eca-d3d1-4908-a42d-00264e3fe240", "amount_minor": 146, "account_version": 4}], "envelope": {"event_id": "a9b0da26-e100-4dda-a924-dffd24ce4119", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227162899976, "recorded_at": 1798227162969992, "aggregate_id": "785ed0f3-ce0f-4ef3-ba29-727a5829fdeb", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a7b252a3-1d38-4a9c-9ff8-c3f1e5211eb6", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "created_by": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "booking_seq": 18, "description": {"string": "Fee of hold capture 615655f3-ab4a-49be-b3b6-19b2629866b5"}, "effective_at": 1798227162899976, "transaction_id": "785ed0f3-ce0f-4ef3-ba29-727a5829fdeb", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:32:42.892942+00	\N	0	\N
8c8cda69-3c46-44ad-b017-c377d992748f	49	PAYMENT	239b5602-f3f8-4ead-b6d2-347f87fe61f9	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	09629990-6ca1-4017-82c8-45528ab37528	ledgerline.payments	239b5602-f3f8-4ead-b6d2-347f87fe61f9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_CAPTURED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "8c8cda69-3c46-44ad-b017-c377d992748f", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227162892942, "recorded_at": 1798227162980138, "aggregate_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "aggregate_type": "PAYMENT", "correlation_id": "a7b252a3-1d38-4a9c-9ff8-c3f1e5211eb6", "schema_version": 1, "aggregate_version": 3}, "fee_minor": {"long": 146}, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CAPTURED", "attempt_id": null, "payment_id": "239b5602-f3f8-4ead-b6d2-347f87fe61f9", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798227162820154}, "captured_amount_minor": {"long": 4000}, "processor_integration_code": null}	2026-12-25 19:32:42.892942+00	\N	0	\N
9cbcba97-1735-403a-b2a6-6db0071761aa	52	PAYMENT	5b282a30-d351-4b98-af93-b5469ee388bd	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	ff9a42eb-c0d0-46bf-8a02-7ceaeccac9c2	ledgerline.payments	5b282a30-d351-4b98-af93-b5469ee388bd	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "9cbcba97-1735-403a-b2a6-6db0071761aa", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227163133889, "recorded_at": 1798227163145957, "aggregate_id": "5b282a30-d351-4b98-af93-b5469ee388bd", "aggregate_type": "PAYMENT", "correlation_id": "efeddb24-5ca9-4979-b988-6e84e61f9c23", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "5b282a30-d351-4b98-af93-b5469ee388bd", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798227163133889}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:43.133889+00	\N	0	\N
f0cfb060-cc97-45f0-9399-4eecc5fcaf6c	53	PAYMENT	5b282a30-d351-4b98-af93-b5469ee388bd	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	a942f9e3-e2aa-4aa9-9100-aaeca75e600b	ledgerline.payments	5b282a30-d351-4b98-af93-b5469ee388bd	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f0cfb060-cc97-45f0-9399-4eecc5fcaf6c", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227163133889, "recorded_at": 1798227163180279, "aggregate_id": "5b282a30-d351-4b98-af93-b5469ee388bd", "aggregate_type": "PAYMENT", "correlation_id": "efeddb24-5ca9-4979-b988-6e84e61f9c23", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "5b282a30-d351-4b98-af93-b5469ee388bd", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798227163133889}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:43.133889+00	\N	0	\N
ab7bbec8-d4cc-4ae6-bf78-f1c570331463	54	PAYMENT	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	1	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	f1057db7-b3e2-4755-865f-f70cfa3ef548	ledgerline.payments	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ab7bbec8-d4cc-4ae6-bf78-f1c570331463", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227163227592, "recorded_at": 1798227163238800, "aggregate_id": "6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9", "aggregate_type": "PAYMENT", "correlation_id": "846a5f1c-45d7-4c0c-8383-5863fcb7d803", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CREATED", "attempt_id": null, "payment_id": "6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9", "from_status": null, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798227163227592}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:43.227592+00	\N	0	\N
297371f0-9904-4e94-bc12-be5e20147e7e	55	PAYMENT	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	2	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	c5c82e48-fd04-4f25-87af-ee542ca4d76e	ledgerline.payments	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "297371f0-9904-4e94-bc12-be5e20147e7e", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227163227592, "recorded_at": 1798227163266844, "aggregate_id": "6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9", "aggregate_type": "PAYMENT", "correlation_id": "846a5f1c-45d7-4c0c-8383-5863fcb7d803", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9", "from_status": {"string": "CREATED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798227163227592}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:43.227592+00	\N	0	\N
e2c770bf-5855-4e0e-a82b-48a6d21de43c	56	PAYMENT	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	payment_events	d76f0211-3d26-4182-99e6-b5d5607c2848	ledgerline.payments	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_RELEASED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e2c770bf-5855-4e0e-a82b-48a6d21de43c", "producer": "ledger-service", "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "event_type": "PaymentStatusChanged", "occurred_at": 1798227163316487, "recorded_at": 1798227163334577, "aggregate_id": "6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9", "aggregate_type": "PAYMENT", "correlation_id": "c5b5e72b-ae80-48b5-9c03-610555ac25b9", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "63f9dde1-d698-4e4a-9b87-36f32ee7fc3d", "principal": "3e916d44-ca32-4b1c-88ee-158b8dba80f1", "to_status": "CANCELED", "attempt_id": null, "payment_id": "6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "58bf499f-3903-4d44-9c82-a58e5eddd9b1", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798227163227592}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:32:43.316487+00	\N	0	\N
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
73008857-f0f3-411d-884f-2f04ccec052d	161b32be-274f-453a-9443-6962e73728b0	2609beae-10ef-488c-8b35-1d8eae2fd417	AUTHORIZE	SEND	pay_161b32be-274f-453a-9443-6962e73728b0_authorize_1	1	10000	2026-12-25 19:32:40.728803+00	2026-12-25 19:32:40.900989+00	SUCCEEDED	\N	CALLBACK	0	2026-12-25 19:32:40.624834+00	\N
06affe8c-ef2a-48bc-ba72-f6be5187217f	161b32be-274f-453a-9443-6962e73728b0	2609beae-10ef-488c-8b35-1d8eae2fd417	CAPTURE	SEND	pay_161b32be-274f-453a-9443-6962e73728b0_capture_1	2	10000	2026-12-25 19:32:40.976609+00	2026-12-25 19:32:41.032766+00	SUCCEEDED	200	\N	10	2026-12-25 19:32:40.955386+00	\N
ebb0e400-e896-417e-86c7-3d157a9a0824	161b32be-274f-453a-9443-6962e73728b0	2609beae-10ef-488c-8b35-1d8eae2fd417	REFUND	SEND	pay_161b32be-274f-453a-9443-6962e73728b0_refund_fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd_1	3	3000	2026-12-25 19:32:41.308212+00	2026-12-25 19:32:41.364745+00	SUCCEEDED	200	\N	3	2026-12-25 19:32:41.298543+00	fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd
6970ce43-9834-48f0-be1e-c4e1f5b40540	09c3b692-24aa-470c-a316-b5790ca6f3ed	2609beae-10ef-488c-8b35-1d8eae2fd417	AUTHORIZE	SEND	pay_09c3b692-24aa-470c-a316-b5790ca6f3ed_authorize_1	1	2000	2026-12-25 19:32:41.514535+00	2026-12-25 19:32:41.545846+00	SUCCEEDED	200	\N	5	2026-12-25 19:32:41.486547+00	\N
319146ce-d0b4-4b06-b67d-c5ad2da24d07	09c3b692-24aa-470c-a316-b5790ca6f3ed	2609beae-10ef-488c-8b35-1d8eae2fd417	CAPTURE	SEND	pay_09c3b692-24aa-470c-a316-b5790ca6f3ed_capture_1	2	2000	2026-12-25 19:32:41.583513+00	2026-12-25 19:32:41.609349+00	SUCCEEDED	200	\N	3	2026-12-25 19:32:41.571147+00	\N
d3899678-7ec0-43e4-bd3b-f009cdb34a9c	09c3b692-24aa-470c-a316-b5790ca6f3ed	2609beae-10ef-488c-8b35-1d8eae2fd417	REFUND	SEND	pay_09c3b692-24aa-470c-a316-b5790ca6f3ed_refund_a2f45ee1-223f-433e-b1e9-d0a10ba99068_1	3	2000	2026-12-25 19:32:41.760489+00	2026-12-25 19:32:41.801733+00	SUCCEEDED	200	\N	3	2026-12-25 19:32:41.755208+00	a2f45ee1-223f-433e-b1e9-d0a10ba99068
1dbe0e80-7911-43fa-a01e-aae59ef1c29d	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	2609beae-10ef-488c-8b35-1d8eae2fd417	AUTHORIZE	SEND	pay_eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c_authorize_1	1	5000	2026-12-25 19:32:41.958039+00	2026-12-25 19:32:41.98566+00	SUCCEEDED	200	\N	3	2026-12-25 19:32:41.930596+00	\N
904f9e37-afce-4b20-9fa5-8a16af508fbc	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	2609beae-10ef-488c-8b35-1d8eae2fd417	CAPTURE	SEND	pay_eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c_capture_1	2	3500	2026-12-25 19:32:42.11698+00	2026-12-25 19:32:42.147685+00	SUCCEEDED	200	\N	4	2026-12-25 19:32:42.099811+00	\N
9cd327df-2411-4bc8-b706-3d36477ea46f	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	2609beae-10ef-488c-8b35-1d8eae2fd417	AUTHORIZE	SEND	pay_1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3_authorize_1	1	1500	2026-12-25 19:32:42.347564+00	2026-12-25 19:32:42.373849+00	SUCCEEDED	200	\N	3	2026-12-25 19:32:42.321434+00	\N
a976b129-88c0-4fe1-83e7-82137fd60b0a	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	2609beae-10ef-488c-8b35-1d8eae2fd417	CANCEL	SEND	pay_1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3_cancel_1	2	\N	2026-12-25 19:32:42.47826+00	2026-12-25 19:32:42.503618+00	SUCCEEDED	200	\N	3	2026-12-25 19:32:42.467185+00	\N
4f54fba6-741f-45fb-9f43-d763d790b347	c603aac4-d6cc-4fba-a383-95abc870b840	2609beae-10ef-488c-8b35-1d8eae2fd417	AUTHORIZE	SEND	pay_c603aac4-d6cc-4fba-a383-95abc870b840_authorize_1	1	6000	2026-12-25 19:32:42.609498+00	2026-12-25 19:32:42.633971+00	SUCCEEDED	200	\N	3	2026-12-25 19:32:42.583236+00	\N
01ca9c34-ffdd-49f2-b467-5acc0b70b2b7	31685170-ef08-4a23-9886-f4791125fe80	2609beae-10ef-488c-8b35-1d8eae2fd417	AUTHORIZE	SEND	pay_31685170-ef08-4a23-9886-f4791125fe80_authorize_1	1	2000	2026-12-25 19:32:42.729493+00	2026-12-25 19:32:42.752765+00	DECLINED	200	\N	2	2026-12-25 19:32:42.708528+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
1b343149-1b95-4a5f-944d-31e3fb53055a	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:40.624834+00
71afad98-f8b0-4069-ae69-e0f5c5f35bd5	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	73008857-f0f3-411d-884f-2f04ccec052d	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:40.624834+00
4eab75f3-9384-4080-9fb7-40a071a535d5	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	73008857-f0f3-411d-884f-2f04ccec052d	00000000-0000-0000-0000-000000000000	2026-12-25 19:32:40.875071+00
8780d01b-fea6-4c3a-bdfc-6806d0e47021	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	06affe8c-ef2a-48bc-ba72-f6be5187217f	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:40.955386+00
d8a2b95c-34fb-441d-b991-d47d75d3fc01	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	06affe8c-ef2a-48bc-ba72-f6be5187217f	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.026344+00
8b4a6e56-bc6a-4168-93b8-bccfa0e6ebca	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	6	CAPTURED	CAPTURED	REFUND_SENT	ebb0e400-e896-417e-86c7-3d157a9a0824	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.298543+00
f29ebf10-14bd-4f56-8b79-fdf9847f78ab	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	ebb0e400-e896-417e-86c7-3d157a9a0824	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.357441+00
0ede9c02-df14-4145-ac1a-9301d6e81f15	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.486547+00
d39ea8e5-85bb-4f43-a3cd-0303611964fe	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	6970ce43-9834-48f0-be1e-c4e1f5b40540	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.486547+00
5b179fb0-a145-406a-b001-3b7c4682d685	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	6970ce43-9834-48f0-be1e-c4e1f5b40540	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.541832+00
73b7ec9a-fc67-4a13-951e-7f7e132e2b94	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	319146ce-d0b4-4b06-b67d-c5ad2da24d07	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.571147+00
d4fa8094-442c-450c-a43e-d451fe092c4f	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	319146ce-d0b4-4b06-b67d-c5ad2da24d07	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.605023+00
58e7bd22-c3c5-43e6-986c-8f60c58b7439	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	6	CAPTURED	CAPTURED	REFUND_SENT	d3899678-7ec0-43e4-bd3b-f009cdb34a9c	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.755208+00
f8d09b1c-558a-4180-b8dc-ede0af2978fa	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	d3899678-7ec0-43e4-bd3b-f009cdb34a9c	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.795354+00
6395f40b-3e8b-4792-80ee-ed9974138ff8	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.930596+00
9d33734a-b9ca-4e7d-9cc4-8677f6e0dfc2	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	1dbe0e80-7911-43fa-a01e-aae59ef1c29d	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.930596+00
f0ba741e-aef5-4af2-b670-f00bf265c065	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	1dbe0e80-7911-43fa-a01e-aae59ef1c29d	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.981861+00
0f37ce87-ca12-4dc0-91d5-07950bd034c0	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	904f9e37-afce-4b20-9fa5-8a16af508fbc	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.099811+00
fa560091-82db-4d6d-b1f7-63876e3465d1	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	904f9e37-afce-4b20-9fa5-8a16af508fbc	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.143463+00
a7d60ae8-b176-4094-a794-082c8f0ef6d6	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.321434+00
25c473da-f0e1-4f5d-968d-a3cef96da216	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	9cd327df-2411-4bc8-b706-3d36477ea46f	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.321434+00
0496e61d-62d4-4411-8261-d17addc2b6ef	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	9cd327df-2411-4bc8-b706-3d36477ea46f	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.370303+00
ad4bec35-aea2-423a-ba72-9bfdee4579b2	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	4	AUTHORIZED	CANCELING	CANCEL_SENT	a976b129-88c0-4fe1-83e7-82137fd60b0a	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.467185+00
3b545972-616b-4db7-a950-80be22db67df	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	a976b129-88c0-4fe1-83e7-82137fd60b0a	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.499499+00
87f5dc56-3466-46ee-9b0b-48f1946bfb05	c603aac4-d6cc-4fba-a383-95abc870b840	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.583236+00
b6896ca6-541a-4617-8c7f-b17c101ee7d1	c603aac4-d6cc-4fba-a383-95abc870b840	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	4f54fba6-741f-45fb-9f43-d763d790b347	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.583236+00
e8fb39f7-df1e-4db8-aa4e-55d00f03b647	c603aac4-d6cc-4fba-a383-95abc870b840	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	4f54fba6-741f-45fb-9f43-d763d790b347	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.630364+00
61b496ae-42b4-4cd7-b595-2229de18512b	31685170-ef08-4a23-9886-f4791125fe80	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.708528+00
0df995b7-f275-4a91-b856-34f2acafabae	31685170-ef08-4a23-9886-f4791125fe80	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	01ca9c34-ffdd-49f2-b467-5acc0b70b2b7	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.708528+00
d3653aed-a71f-4eb6-8b9f-11d67d3f384f	31685170-ef08-4a23-9886-f4791125fe80	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	01ca9c34-ffdd-49f2-b467-5acc0b70b2b7	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.749119+00
d76d692d-6818-47b1-9f58-b0787019fcc4	239b5602-f3f8-4ead-b6d2-347f87fe61f9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.820154+00
e4605f27-84ff-48b1-a9ba-a0a071cdbc04	239b5602-f3f8-4ead-b6d2-347f87fe61f9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.820154+00
09629990-6ca1-4017-82c8-45528ab37528	239b5602-f3f8-4ead-b6d2-347f87fe61f9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.892942+00
2e832e24-bdf1-4b03-9deb-9383efc2a8f5	239b5602-f3f8-4ead-b6d2-347f87fe61f9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.044209+00
ff9a42eb-c0d0-46bf-8a02-7ceaeccac9c2	5b282a30-d351-4b98-af93-b5469ee388bd	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.133889+00
a942f9e3-e2aa-4aa9-9100-aaeca75e600b	5b282a30-d351-4b98-af93-b5469ee388bd	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.133889+00
f1057db7-b3e2-4755-865f-f70cfa3ef548	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1	\N	CREATED	CREATED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.227592+00
c5c82e48-fd04-4f25-87af-ee542ca4d76e	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.227592+00
d76f0211-3d26-4182-99e6-b5d5607c2848	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.316487+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
3e916d44-ca32-4b1c-88ee-158b8dba80f1	b124c49c-09e9-416e-894a-87507973b9fb	CREATE_PAYMENT	161b32be-274f-453a-9443-6962e73728b0	\\x9747d605c5ea9fb9c866d8778a7ba5ad148bff4d6ddff4b73a7e45b9fcc72834	2026-12-25 19:32:40.624834+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	561d88ef-44e8-46e8-b5cd-93277c2a5ea7	REFUND_PAYMENT	161b32be-274f-453a-9443-6962e73728b0	\\x0a96ee362190e58a263c23496e51d369407582d2f7a68122582c6d003302e287	2026-12-25 19:32:41.298543+00	fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd
3e916d44-ca32-4b1c-88ee-158b8dba80f1	dff8a46f-5d95-4880-b9f8-d95bd320b520	CREATE_PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	\\x117f7d8430e96aa01e7192e1cd72869e4a3aef58cd9a47dab4647e4fd2221054	2026-12-25 19:32:41.486547+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	a370e3bf-f633-4957-b687-78f14a47a20c	REFUND_PAYMENT	09c3b692-24aa-470c-a316-b5790ca6f3ed	\\x4271e3e375b5f9519c6328ca730eb5b249d538ae32d4cacf6be7b0f58fa0b1d9	2026-12-25 19:32:41.755208+00	a2f45ee1-223f-433e-b1e9-d0a10ba99068
3e916d44-ca32-4b1c-88ee-158b8dba80f1	2b359efb-c2b8-4524-a9dc-38bd3618412d	CREATE_PAYMENT	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	\\x7fbdcdcc5374e4f3cf592b59859554b5f32e419e380afd4174cf674b94bbce4e	2026-12-25 19:32:41.930596+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	f245025b-1436-469d-8a6b-3ff506c8c6f3	CAPTURE_PAYMENT	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	\\x029addc661e6ea5cfd39fc89523219482b2ad2a1431ae098c7126e0c8e6fe263	2026-12-25 19:32:42.099811+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	88832f4f-0e54-4d2c-8e2f-3da2e7306ac3	CREATE_PAYMENT	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	\\xa3d637af136f44ef78fdf89df8ad886a1f8dc6823d4dba6ec4e6cbb0ae5b9760	2026-12-25 19:32:42.321434+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	e8561645-d464-4f07-bbaa-e87fa5f961a7	CANCEL_PAYMENT	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	\\xa75852aa582613f8b3e52782ee21691d3574a4d271b54cebf681ec0c7be62cc0	2026-12-25 19:32:42.467185+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	6a5cd091-0f73-4a94-837a-a3bb14ef9f8d	CREATE_PAYMENT	c603aac4-d6cc-4fba-a383-95abc870b840	\\xeee0ba4ab1c41f7001f06177deae7cfa43def2fc6f5fad4a5112ed89e4c35361	2026-12-25 19:32:42.583236+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	c80aa015-256d-451f-8dbb-e9ff73e4044f	CREATE_PAYMENT	31685170-ef08-4a23-9886-f4791125fe80	\\xd4b8a7c5278641e97d7a54ea5b20e7a709b62d71f785fcf3876bbc3f97358188	2026-12-25 19:32:42.708528+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	f67ea8cf-64c6-4720-b5a3-2b5eecf5addb	CREATE_PAYMENT	239b5602-f3f8-4ead-b6d2-347f87fe61f9	\\xb300c49f20f4e0c1a151f1a2dd1a7eea8cf8e98bad6367933334a7803e28cb53	2026-12-25 19:32:42.820154+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	bb2881ac-052d-4ae1-b3c2-c546c9637ee4	REFUND_PAYMENT	239b5602-f3f8-4ead-b6d2-347f87fe61f9	\\xf7cbae32f9e23454ad07c007c964f9e09ef2894a6d6f8e2fd318441c54ef571b	2026-12-25 19:32:43.044209+00	ba26763c-7774-4379-b4a4-64aca6b184f0
3e916d44-ca32-4b1c-88ee-158b8dba80f1	08afcd9c-e6a4-4253-91ba-699674e42210	CREATE_PAYMENT	5b282a30-d351-4b98-af93-b5469ee388bd	\\xbb84a575afaa8644a42f02f0dca33b1533860b5625716f3c3602e4d38974aaef	2026-12-25 19:32:43.133889+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	249fedd2-a9df-4c45-ae02-52a03c4817ed	CREATE_PAYMENT	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	\\xc3121157ee0195c524066a071cb39c4365c8dd268dcb381204b04bea7963262f	2026-12-25 19:32:43.227592+00	\N
3e916d44-ca32-4b1c-88ee-158b8dba80f1	d04e69fc-3693-4877-95f2-16543a10297b	CANCEL_PAYMENT	6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	\\xe177dc3488e46ec3c4b59d97edffd9d826d0e4e4fb5e49b0000de194432ac13b	2026-12-25 19:32:43.316487+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	2609beae-10ef-488c-8b35-1d8eae2fd417	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	d8a13eca-d3d1-4908-a42d-00264e3fe240	a918d296-7b8e-49ed-b41b-ccaafcec2f1d	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:40.624834+00	2026-12-25 19:32:41.357441+00	5	\N	2027-01-01 19:32:40.728803+00
09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	2609beae-10ef-488c-8b35-1d8eae2fd417	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	d8a13eca-d3d1-4908-a42d-00264e3fe240	9c04dba7-e144-4fc3-8dd0-fe89fc958dc3	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.486547+00	2026-12-25 19:32:41.795354+00	5	\N	2027-01-01 19:32:41.514535+00
eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	2609beae-10ef-488c-8b35-1d8eae2fd417	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	d8a13eca-d3d1-4908-a42d-00264e3fe240	afa6708a-8a3d-42be-b1ea-c0758ef1c492	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.930596+00	2026-12-25 19:32:42.143463+00	4	\N	2027-01-01 19:32:41.958039+00
1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	2609beae-10ef-488c-8b35-1d8eae2fd417	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.321434+00	2026-12-25 19:32:42.499499+00	4	\N	2027-01-01 19:32:42.347564+00
c603aac4-d6cc-4fba-a383-95abc870b840	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	2609beae-10ef-488c-8b35-1d8eae2fd417	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.583236+00	2026-12-25 19:32:42.630364+00	2	\N	2027-01-01 19:32:42.609498+00
31685170-ef08-4a23-9886-f4791125fe80	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	2609beae-10ef-488c-8b35-1d8eae2fd417	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.708528+00	2026-12-25 19:32:42.749119+00	2	\N	\N
239b5602-f3f8-4ead-b6d2-347f87fe61f9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	WALLET	4000	USD	AUTOMATIC	\N	d881d89a-9f37-4bca-a88d-01d98fa5d038	615655f3-ab4a-49be-b3b6-19b2629866b5	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	d8a13eca-d3d1-4908-a42d-00264e3fe240	\N	785ed0f3-ce0f-4ef3-ba29-727a5829fdeb	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:42.820154+00	2026-12-25 19:32:43.044209+00	3	\N	2027-01-01 19:32:42.838298+00
5b282a30-d351-4b98-af93-b5469ee388bd	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	WALLET	800	USD	MANUAL	\N	d881d89a-9f37-4bca-a88d-01d98fa5d038	f88e5205-8ba4-462c-97ce-8533df4f7aa6	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.133889+00	2026-12-25 19:32:43.133889+00	1	\N	2027-01-01 19:32:43.150895+00
6c1c5495-6a9c-43be-8fe4-ee4c148ae1b9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	WALLET	600	USD	MANUAL	\N	d881d89a-9f37-4bca-a88d-01d98fa5d038	4e45b3b1-cb9c-4b02-8d57-2b438d348c1f	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.227592+00	2026-12-25 19:32:43.316487+00	2	\N	2027-01-01 19:32:43.242795+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd	161b32be-274f-453a-9443-6962e73728b0	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	3000	customer request	SUCCEEDED	267c6b3c-e90d-4c8e-9c49-bc97363d2dc7	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.308212+00	2026-12-25 19:32:41.394501+00	2026-12-25 19:32:41.357441+00
a2f45ee1-223f-433e-b1e9-d0a10ba99068	09c3b692-24aa-470c-a316-b5790ca6f3ed	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	2000	customer request	SUCCEEDED	43c4f445-8b96-488e-89d8-2e21cc8cecaf	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:41.760489+00	2026-12-25 19:32:41.83114+00	2026-12-25 19:32:41.795354+00
ba26763c-7774-4379-b4a4-64aca6b184f0	239b5602-f3f8-4ead-b6d2-347f87fe61f9	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	1000	customer request	SUCCEEDED	4cbcfb3f-7fb0-47ce-873c-5178474d7b86	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:43.048154+00	2026-12-25 19:32:43.071179+00	2026-12-25 19:32:43.044209+00
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
93802219-d335-4346-bbf7-7b4c31f47763	0ea7a6a0-64cd-4b4b-83eb-1a1785e69a2f	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	301b12cc-7da8-4d19-9a20-a9b98a9a7e83	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	3683b2d8-36b2-402b-baf4-8c4f88314077	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	57a85459-c5eb-4459-adf6-a5486cf9ed27	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	583fb649-5ef9-4401-9b31-aa26aae873e5	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	b38901d5-6130-4c2f-b6b2-60b938c65070	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	b6b8f571-2418-4163-aedd-f555b5ffc5d8	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	d881d89a-9f37-4bca-a88d-01d98fa5d038	USD	0	2500
93802219-d335-4346-bbf7-7b4c31f47763	d8a13eca-d3d1-4908-a42d-00264e3fe240	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	e46ef440-6f9d-494a-bb3c-134cc54dbcc5	USD	0	0
93802219-d335-4346-bbf7-7b4c31f47763	e4a9dbf2-7de7-49fc-a4d2-256c4c929a02	USD	2500	0
93802219-d335-4346-bbf7-7b4c31f47763	ee4912c4-0b9e-4a63-820d-3151d3a45879	USD	0	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note, integration_id) FROM stdin;
bf299f83-12de-4187-9a95-f7bc19286704	SIM-A	evt_fe48c1ab21a84e13a7030ce20a909ee9	2026-12-25 19:32:40.875071+00	t	{"eventId":"evt_fe48c1ab21a84e13a7030ce20a909ee9","operation":"AUTHORIZE","idempotencyKey":"pay_161b32be-274f-453a-9443-6962e73728b0_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-25T19:32:40.820644900Z"}	APPLIED	2609beae-10ef-488c-8b35-1d8eae2fd417	161b32be-274f-453a-9443-6962e73728b0	73008857-f0f3-411d-884f-2f04ccec052d	1	\N	2026-12-25 19:32:40.875071+00	applied as the outcome of AUTHORIZE	4c1e7935-da35-4878-8b69-b8657da2ec15
6ed4a20c-3882-4cdf-addd-82e429b4d795	SIM-A	evt_053d113f097348dbadb985e50fcb9f01	2026-12-25 19:32:41.034328+00	t	{"eventId":"evt_053d113f097348dbadb985e50fcb9f01","operation":"CAPTURE","idempotencyKey":"pay_161b32be-274f-453a-9443-6962e73728b0_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-25T19:32:41.015245100Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	161b32be-274f-453a-9443-6962e73728b0	06affe8c-ef2a-48bc-ba72-f6be5187217f	1	\N	2026-12-25 19:32:41.034328+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
f8096ac8-4609-4f99-b809-beb4e117f0ca	SIM-A	evt_f8af6625f48c466b83d5b710fbf95959	2026-12-25 19:32:41.361384+00	t	{"eventId":"evt_f8af6625f48c466b83d5b710fbf95959","operation":"REFUND","idempotencyKey":"pay_161b32be-274f-453a-9443-6962e73728b0_refund_fb1d74fe-1f15-4d05-8c8c-a14cc37c56fd_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-25T19:32:41.351558300Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	161b32be-274f-453a-9443-6962e73728b0	ebb0e400-e896-417e-86c7-3d157a9a0824	1	\N	2026-12-25 19:32:41.361384+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
775f3728-d808-4daa-bc13-0bc0098f09b1	SIM-A	evt_f8ecdccd5d0845f29f3b9884bc0446a9	2026-12-25 19:32:41.544678+00	t	{"eventId":"evt_f8ecdccd5d0845f29f3b9884bc0446a9","operation":"AUTHORIZE","idempotencyKey":"pay_09c3b692-24aa-470c-a316-b5790ca6f3ed_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T19:32:41.532951400Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	09c3b692-24aa-470c-a316-b5790ca6f3ed	6970ce43-9834-48f0-be1e-c4e1f5b40540	1	\N	2026-12-25 19:32:41.544678+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
d20dc12d-a420-45da-8035-1d470b829039	SIM-A	evt_de8d64ac6f3c47edacc8d78af4320c05	2026-12-25 19:32:41.609518+00	t	{"eventId":"evt_de8d64ac6f3c47edacc8d78af4320c05","operation":"CAPTURE","idempotencyKey":"pay_09c3b692-24aa-470c-a316-b5790ca6f3ed_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T19:32:41.599635700Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	09c3b692-24aa-470c-a316-b5790ca6f3ed	319146ce-d0b4-4b06-b67d-c5ad2da24d07	1	\N	2026-12-25 19:32:41.609518+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
da77749b-9c45-45f8-950f-eef88736dd6d	SIM-A	evt_f85b0d132d8f4d36a59d80eec096bf0e	2026-12-25 19:32:41.801061+00	t	{"eventId":"evt_f85b0d132d8f4d36a59d80eec096bf0e","operation":"REFUND","idempotencyKey":"pay_09c3b692-24aa-470c-a316-b5790ca6f3ed_refund_a2f45ee1-223f-433e-b1e9-d0a10ba99068_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T19:32:41.790138600Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	09c3b692-24aa-470c-a316-b5790ca6f3ed	d3899678-7ec0-43e4-bd3b-f009cdb34a9c	1	\N	2026-12-25 19:32:41.801061+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
5dd5964f-9c72-4304-9ccb-64cd8d8fb483	SIM-A	evt_d9a17bb48a634a298f8ae3cef1683dcb	2026-12-25 19:32:41.987371+00	t	{"eventId":"evt_d9a17bb48a634a298f8ae3cef1683dcb","operation":"AUTHORIZE","idempotencyKey":"pay_eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-25T19:32:41.976554Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	1dbe0e80-7911-43fa-a01e-aae59ef1c29d	1	\N	2026-12-25 19:32:41.987371+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
a16e7af7-472c-4cc4-8412-8a1c0046f14e	SIM-A	evt_f6243d8360c14d4aadcea09c73a5b9eb	2026-12-25 19:32:42.148864+00	t	{"eventId":"evt_f6243d8360c14d4aadcea09c73a5b9eb","operation":"CAPTURE","idempotencyKey":"pay_eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-25T19:32:42.138571500Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	eba1c3f9-f0c2-4755-b2eb-fbc67ef1a69c	904f9e37-afce-4b20-9fa5-8a16af508fbc	1	\N	2026-12-25 19:32:42.148864+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
44d943cf-d2fa-40ee-a6ff-19fbec87e999	SIM-A	evt_6efb061f158f409d8ccfd3f4605d8e93	2026-12-25 19:32:42.374432+00	t	{"eventId":"evt_6efb061f158f409d8ccfd3f4605d8e93","operation":"AUTHORIZE","idempotencyKey":"pay_1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-25T19:32:42.364823800Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	9cd327df-2411-4bc8-b706-3d36477ea46f	1	\N	2026-12-25 19:32:42.374432+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
fa98abff-82b3-49c1-9028-7a3b5a5c712d	SIM-A	evt_29b48db3f1d74bc3964f7bc9a6e5e094	2026-12-25 19:32:42.503334+00	t	{"eventId":"evt_29b48db3f1d74bc3964f7bc9a6e5e094","operation":"CANCEL","idempotencyKey":"pay_1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-25T19:32:42.494149200Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	1d8153bb-6a44-4e8b-aaf8-82ea1f2b0af3	a976b129-88c0-4fe1-83e7-82137fd60b0a	1	\N	2026-12-25 19:32:42.503334+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
ee5e2632-d5ca-40b0-bc09-473d1e97ab8b	SIM-A	evt_4bb1a85eec5346c89d6ede23cb36b0a2	2026-12-25 19:32:42.634056+00	t	{"eventId":"evt_4bb1a85eec5346c89d6ede23cb36b0a2","operation":"AUTHORIZE","idempotencyKey":"pay_c603aac4-d6cc-4fba-a383-95abc870b840_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-25T19:32:42.625032700Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	c603aac4-d6cc-4fba-a383-95abc870b840	4f54fba6-741f-45fb-9f43-d763d790b347	1	\N	2026-12-25 19:32:42.634056+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
d2ae7f79-3caa-4815-b679-5dcae4eac4bd	SIM-A	evt_c4083c161a494fec8f56661a42704548	2026-12-25 19:32:42.752515+00	t	{"eventId":"evt_c4083c161a494fec8f56661a42704548","operation":"AUTHORIZE","idempotencyKey":"pay_31685170-ef08-4a23-9886-f4791125fe80_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-25T19:32:42.744233600Z"}	NO_OP	2609beae-10ef-488c-8b35-1d8eae2fd417	31685170-ef08-4a23-9886-f4791125fe80	01ca9c34-ffdd-49f2-b467-5acc0b70b2b7	1	\N	2026-12-25 19:32:42.752515+00	agrees with the recorded outcome	4c1e7935-da35-4878-8b69-b8657da2ec15
\.


--
-- Data for Name: processor_integrations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at) FROM stdin;
4c1e7935-da35-4878-8b69-b8657da2ec15	SIM-A	http://localhost:62273	SIM-A	t	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:39.053312+00
ca01f97a-604f-451a-8f34-94ae8b2fbadd	SIM-B	http://localhost:62279	SIM-B	t	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:39.136745+00
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at, integration_id) FROM stdin;
2609beae-10ef-488c-8b35-1d8eae2fd417	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	SIM-A	USD	b38901d5-6130-4c2f-b6b2-60b938c65070	0	t	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:39.095165+00	4c1e7935-da35-4878-8b69-b8657da2ec15
d9adb22e-4144-4bef-a9e8-84cc47c54e86	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	SIM-B	USD	ee4912c4-0b9e-4a63-820d-3151d3a45879	1	t	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:39.161876+00	ca01f97a-604f-451a-8f34-94ae8b2fbadd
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
merchant-activity	1	\N	2026-12-25 19:32:28.212845+00
\.


--
-- Data for Name: schema_info; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.schema_info (id, baseline_version, created_at) FROM stdin;
1	1	2026-12-25 19:32:26.058435+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
563f3d2d-4795-46fb-9cec-7a815d954190	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	ON_DEMAND	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.938202+00	2026-12-25 19:32:45.017024+00	PASSED	repeatable read, read only	21	47	14	0	[]	[]
\.


--
-- Data for Name: webhook_deliveries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_deliveries (id, endpoint_id, event_id, event_type, payload, status, attempt_count, cycle_attempts, redeliveries, next_attempt_at, lease_id, lease_until, last_http_status, last_error_class, created_at, completed_at) FROM stdin;
77ebee78-da13-485a-8738-f7e8c30259ba	02183e9c-c605-444d-b281-0eb4c20c6a20	239ed92c-ca22-4055-84f5-d2cf8ac219a7	webhook.ping	{"id":"239ed92c-ca22-4055-84f5-d2cf8ac219a7","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-25T19:32:44.578958Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"02183e9c-c605-444d-b281-0eb4c20c6a20","merchant_id":"58bf499f-3903-4d44-9c82-a58e5eddd9b1"}}}	SUCCEEDED	1	1	0	\N	\N	\N	200	\N	2026-12-25 19:32:44.578487+00	2026-12-25 19:32:44.684628+00
5d90a572-acc0-43eb-ad77-9c9f70e73756	dcc1f28c-2eb1-4cfb-b12f-36a87b0a583f	7373aaf0-38c3-4232-9bf5-cfa9da8d0561	webhook.ping	{"id":"7373aaf0-38c3-4232-9bf5-cfa9da8d0561","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-25T19:32:44.597994Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"dcc1f28c-2eb1-4cfb-b12f-36a87b0a583f","merchant_id":"58bf499f-3903-4d44-9c82-a58e5eddd9b1"}}}	PENDING	1	1	0	2026-12-25 19:33:36.832628+00	\N	\N	500	\N	2026-12-25 19:32:44.598192+00	\N
\.


--
-- Data for Name: webhook_delivery_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id, signed_with, started_at, finished_at, http_status, latency_ms, error_class, response_excerpt) FROM stdin;
7769f549-c2da-41cc-b000-3132bdf63dff	77ebee78-da13-485a-8738-f7e8c30259ba	1	346d3a19-3db0-42ca-92ec-9c979ad118ed	{a49525a7-e47c-4f8f-9ae5-66abeb75a16e,1eb12562-100b-4f68-904c-3fe18db13967}	2026-12-25 19:32:44.605785+00	2026-12-25 19:32:44.684628+00	200	53	\N	{"received":true,"status":200}
3582587a-eaf1-4c52-bbc6-5773e7928d3c	5d90a572-acc0-43eb-ad77-9c9f70e73756	1	8e175750-7d70-4ddf-9ecb-751a32347386	{0384ef12-fe69-404b-9136-adf2dc3b76b3}	2026-12-25 19:32:44.605785+00	2026-12-25 19:32:44.684628+00	500	53	\N	{"received":true,"status":500}
\.


--
-- Data for Name: webhook_endpoints; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_endpoints (id, ledger_id, merchant_id, url, enabled_events, status, disabled_reason, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
02183e9c-c605-444d-b281-0eb4c20c6a20	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	http://127.0.0.1:62477/ok	{payment.captured,refund.succeeded}	ENABLED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.476906+00	2026-12-25 19:32:44.476906+00
dcc1f28c-2eb1-4cfb-b12f-36a87b0a583f	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	http://127.0.0.1:62477/retry	{payment.refunded}	ENABLED	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.536917+00	2026-12-25 19:32:44.536917+00
30109f71-3204-4870-bacf-77eebb7b367b	63f9dde1-d698-4e4a-9b87-36f32ee7fc3d	58bf499f-3903-4d44-9c82-a58e5eddd9b1	http://127.0.0.1:62477/off	{payment.canceled}	DISABLED	MANUAL	3e916d44-ca32-4b1c-88ee-158b8dba80f1	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.557936+00	2026-12-25 19:32:44.917224+00
\.


--
-- Data for Name: webhook_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_idempotency_keys (api_key_id, idempotency_key, operation, request_fingerprint, resource_id, response_status, response_body, response_location, created_at, completed_at) FROM stdin;
3e916d44-ca32-4b1c-88ee-158b8dba80f1	30f8886f-f36b-4a55-a11f-bd13435a2124	CREATE_ENDPOINT	\\xc6a863c4387c6ce4dc6bc13bee66a52dcb33ce2aaf230f9b18c241a5af4567f8	02183e9c-c605-444d-b281-0eb4c20c6a20	201	{"endpoint":{"id":"02183e9c-c605-444d-b281-0eb4c20c6a20","merchantId":"58bf499f-3903-4d44-9c82-a58e5eddd9b1","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","url":"http://127.0.0.1:62477/ok","enabledEvents":["payment.captured","refund.succeeded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"1eb12562-100b-4f68-904c-3fe18db13967","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:32:44.476906Z"}],"createdAt":"2026-12-25T19:32:44.476906Z","updatedAt":"2026-12-25T19:32:44.476906Z"},"secret":null}	/v1/webhook-endpoints/02183e9c-c605-444d-b281-0eb4c20c6a20	2026-12-25 19:32:44.476906+00	2026-12-25 19:32:44.476906+00
3e916d44-ca32-4b1c-88ee-158b8dba80f1	16920859-1180-4a2b-ac72-4999d68c5383	ROTATE_SECRET	\\xe4ab646a90734e1ddbca104ab651ea124261f4644e69bffe41cbdac6afc96062	a49525a7-e47c-4f8f-9ae5-66abeb75a16e	201	{"endpointId":"02183e9c-c605-444d-b281-0eb4c20c6a20","secretId":"a49525a7-e47c-4f8f-9ae5-66abeb75a16e","secrets":[{"id":"a49525a7-e47c-4f8f-9ae5-66abeb75a16e","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:32:44.513839Z"},{"id":"1eb12562-100b-4f68-904c-3fe18db13967","status":"RETIRING","retiresAt":"2026-12-26T19:32:44.513839Z","createdAt":"2026-12-25T19:32:44.476906Z"}],"secret":null}	/v1/webhook-endpoints/02183e9c-c605-444d-b281-0eb4c20c6a20	2026-12-25 19:32:44.513839+00	2026-12-25 19:32:44.513839+00
3e916d44-ca32-4b1c-88ee-158b8dba80f1	62b8e69b-f27b-4269-aac2-e71a25cf8601	CREATE_ENDPOINT	\\xc0fc1524425fba21a53314f361111a84c08820836ab60087a29471e2d812511e	dcc1f28c-2eb1-4cfb-b12f-36a87b0a583f	201	{"endpoint":{"id":"dcc1f28c-2eb1-4cfb-b12f-36a87b0a583f","merchantId":"58bf499f-3903-4d44-9c82-a58e5eddd9b1","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","url":"http://127.0.0.1:62477/retry","enabledEvents":["payment.refunded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"0384ef12-fe69-404b-9136-adf2dc3b76b3","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:32:44.536917Z"}],"createdAt":"2026-12-25T19:32:44.536917Z","updatedAt":"2026-12-25T19:32:44.536917Z"},"secret":null}	/v1/webhook-endpoints/dcc1f28c-2eb1-4cfb-b12f-36a87b0a583f	2026-12-25 19:32:44.536917+00	2026-12-25 19:32:44.536917+00
3e916d44-ca32-4b1c-88ee-158b8dba80f1	391a3583-3649-4bb6-adb4-6b7761cf70e6	CREATE_ENDPOINT	\\x20190afe8274cb4f8bceb4d28b5d26f5efdbf0592e586b6c9d8de973f7d7228f	30109f71-3204-4870-bacf-77eebb7b367b	201	{"endpoint":{"id":"30109f71-3204-4870-bacf-77eebb7b367b","merchantId":"58bf499f-3903-4d44-9c82-a58e5eddd9b1","ledgerId":"63f9dde1-d698-4e4a-9b87-36f32ee7fc3d","url":"http://127.0.0.1:62477/off","enabledEvents":["payment.canceled"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"abade6d4-e54e-4364-b4d5-7fb837e6dfd2","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:32:44.557936Z"}],"createdAt":"2026-12-25T19:32:44.557936Z","updatedAt":"2026-12-25T19:32:44.557936Z"},"secret":null}	/v1/webhook-endpoints/30109f71-3204-4870-bacf-77eebb7b367b	2026-12-25 19:32:44.557936+00	2026-12-25 19:32:44.557936+00
\.


--
-- Data for Name: webhook_secrets; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_secrets (id, endpoint_id, key_id, nonce, secret_ciphertext, status, retires_at, created_by_api_key_id, created_at) FROM stdin;
1eb12562-100b-4f68-904c-3fe18db13967	02183e9c-c605-444d-b281-0eb4c20c6a20	test	\\xebbfacb03d31a8d29a8c7f1f	\\x043a6cad208b6c8db19771ddc33248ada9df85df74dd92848f595fd0f8218eee1e1022802f61754f8705ef84c0f151c31e2b61f803e94c72815e5902bc2976c35a	RETIRING	2026-12-26 19:32:44.513839+00	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.476906+00
a49525a7-e47c-4f8f-9ae5-66abeb75a16e	02183e9c-c605-444d-b281-0eb4c20c6a20	test	\\x4fcbedaca1fe7add2ceb1f19	\\xeaa45d8a14a34d2c4ec90f98ee9ccee8d1926779db89a5c58a84f7621c5299c642a9104aad5edf6e42cc554d8f319784f8b1c002b87a6ac536640dc7690134fbde	ACTIVE	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.513839+00
0384ef12-fe69-404b-9136-adf2dc3b76b3	dcc1f28c-2eb1-4cfb-b12f-36a87b0a583f	test	\\x5214279a4f149c3a65be2b02	\\x5421d2d7f8667268159319b19821a5de937069e7923fa8df60ef50cd03ca165d2048f4894bf3dee5e4965ab45a6ed8a2aedccc7c21749c0bad436268045d839c23	ACTIVE	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.536917+00
abade6d4-e54e-4364-b4d5-7fb837e6dfd2	30109f71-3204-4870-bacf-77eebb7b367b	test	\\xd41661aa0daa5a4cfe0f078c	\\x33b192e7cf648995a1780e345c87ec1fb2783445de6662456451cb1b82b1bf638c1d4be767553144e69891fb35e48bf4ecd2fa4f6df0bcd1d871873a9103347576	ACTIVE	\N	3e916d44-ca32-4b1c-88ee-158b8dba80f1	2026-12-25 19:32:44.557936+00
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

\unrestrict cfhc3oH3JQDHeetv1eBUnqAct1i7r5C5MIvb2DbLXx778SzMHqeH8qwwiOYgKnu

