--
-- PostgreSQL database dump
--

\restrict mAiFezaBHvTFTLQiVYQmyaT55GgOeMxye5sG9m9UVW1FEN6Aclw4Nee5saxyJnN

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
-- Data for Name: account_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.account_balances (account_id, normal_balance, allow_negative, posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at) FROM stdin;
b7465f98-4e4a-49bc-9f26-0fe909fb54da	DEBIT	t	0	0	0	0	0	2026-12-25 19:44:44.331521+00
8edaf429-869f-452e-8b30-21bdee0fc4da	DEBIT	t	0	0	0	0	0	2026-12-25 19:44:44.331521+00
d2e2464c-4dcd-4265-a538-849ecc920d8c	DEBIT	t	0	0	0	0	0	2026-12-25 19:44:44.665482+00
a6e37031-500a-4a03-acf1-a7563c573320	CREDIT	t	0	10	0	0	1	2026-12-25 19:44:45.040478+00
d1ad36de-cb76-4def-8d81-93f5a67eb8d3	DEBIT	t	10	0	0	0	1	2026-12-25 19:44:45.040478+00
79f93187-4b45-45b2-ba08-1fab4d2977c9	CREDIT	t	0	900	0	300	6	2026-12-25 19:44:45.288493+00
6deb86a5-9fe5-40bd-9659-2a70edf20685	DEBIT	t	56500	4000	0	0	4	2026-12-25 19:44:45.362472+00
49f947a8-ec20-426c-94cf-c4f91e0dfc7d	CREDIT	f	0	1084	0	0	1	2026-12-25 19:44:45.518618+00
ea10db5a-026c-49b6-beb5-214ba8a6805b	DEBIT	t	1084	0	0	0	1	2026-12-25 19:44:45.518618+00
d409b0b8-e1d7-4988-b57f-07998282c0bd	DEBIT	t	0	1000	0	0	1	2026-12-25 19:44:45.518618+00
cfd754e0-f9ab-4a61-81db-4c8181ce3091	DEBIT	t	15500	5000	0	0	5	2026-12-25 19:44:46.357867+00
9d6b43a9-5ec1-49de-972c-a3199c10b77a	CREDIT	t	0	686	0	0	4	2026-12-25 19:44:46.775816+00
9f1c4986-7c68-4e2a-8a50-f179f32fb893	CREDIT	f	9900	57500	1100	0	18	2026-12-25 19:44:47.15378+00
48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	CREDIT	t	6146	18960	0	800	13	2026-12-25 19:44:47.15378+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
5c978769-48da-4a31-a80e-a222bf7c2797	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-25 19:44:44.331521+00	\N	\N
cb9d45eb-8e3e-4d1f-abc0-50e37e7f9d8d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-25 19:44:44.331521+00	\N	\N
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-25 19:44:45.3345+00	2026-12-25 19:44:45.410208+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
6deb86a5-9fe5-40bd-9659-2a70edf20685	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-25 19:44:44.331521+00	\N
b7465f98-4e4a-49bc-9f26-0fe909fb54da	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-25 19:44:44.331521+00	\N
8edaf429-869f-452e-8b30-21bdee0fc4da	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-25 19:44:44.331521+00	\N
79f93187-4b45-45b2-ba08-1fab4d2977c9	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-25 19:44:44.331521+00	\N
9f1c4986-7c68-4e2a-8a50-f179f32fb893	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-25 19:44:44.331521+00	\N
9d6b43a9-5ec1-49de-972c-a3199c10b77a	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-25 19:44:44.331521+00	FEE_REVENUE
d409b0b8-e1d7-4988-b57f-07998282c0bd	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-25 19:44:44.331521+00	FX_POSITION
a6e37031-500a-4a03-acf1-a7563c573320	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-25 19:44:44.331521+00	\N
d1ad36de-cb76-4def-8d81-93f5a67eb8d3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-25 19:44:44.331521+00	\N
48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-25 19:44:44.47821+00	\N
cfd754e0-f9ab-4a61-81db-4c8181ce3091	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-25 19:44:44.621808+00	\N
d2e2464c-4dcd-4265-a538-849ecc920d8c	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-25 19:44:44.665482+00	\N
49f947a8-ec20-426c-94cf-c4f91e0dfc7d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-25 19:44:45.47177+00	\N
ea10db5a-026c-49b6-beb5-214ba8a6805b	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-25 19:44:45.492428+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-25 19:44:38.055259+00	2026-12-25 19:44:38.055259+00
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	test-fbc7bbb9-dc88-4d86-ab38-faa5c86c190b	\\x8f3e286dba5bef4c205e8df09097360efd7024859e6ba01dfb3daeb2c6945a43	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-25 19:44:44.041891+00	\N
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
af020cf4-3682-483e-ad01-f886cb25c57c	17f5db9b-24f0-48a0-af5e-95d577bc4572	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	6deb86a5-9fe5-40bd-9659-2a70edf20685	USD	DEBIT	50000	POSTED	2026-12-25 19:44:44.782161+00	1	2026-12-25 19:44:44.770084+00
bb445d10-b1bf-4ad5-bfd7-6ea2534a4c4b	17f5db9b-24f0-48a0-af5e-95d577bc4572	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	CREDIT	50000	POSTED	2026-12-25 19:44:44.782161+00	1	2026-12-25 19:44:44.770084+00
7f96daa7-522c-4703-a0c4-fee55756f662	3592b0cf-adda-420f-8bff-0eb38437183e	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	6deb86a5-9fe5-40bd-9659-2a70edf20685	USD	DEBIT	4000	POSTED	2026-12-25 19:44:44.941626+00	2	2026-12-25 19:44:44.93789+00
be6bd716-dba4-431f-bfba-c7021f1f4081	3592b0cf-adda-420f-8bff-0eb38437183e	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	CREDIT	4000	POSTED	2026-12-25 19:44:44.941626+00	2	2026-12-25 19:44:44.93789+00
58a778b0-87d9-4de8-aed0-15d876ec13a5	808808e1-786e-422b-b156-3b17fb32a442	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	6deb86a5-9fe5-40bd-9659-2a70edf20685	USD	CREDIT	4000	POSTED	2026-12-25 19:44:44.990524+00	3	2026-12-25 19:44:44.979346+00
df6a1e1d-e225-4322-b23c-a25a8e27ed41	808808e1-786e-422b-b156-3b17fb32a442	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	4000	POSTED	2026-12-25 19:44:44.990524+00	3	2026-12-25 19:44:44.979346+00
e70edd78-cd3e-4587-b13e-9088a87515e5	95b0cafa-70d1-481c-ae9d-26d40e84ae5c	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	d1ad36de-cb76-4def-8d81-93f5a67eb8d3	USD	DEBIT	10	POSTED	2026-12-25 19:44:45.050456+00	1	2026-12-25 19:44:45.040478+00
233ba4b1-c761-4a2b-8c3f-077eb23e5366	95b0cafa-70d1-481c-ae9d-26d40e84ae5c	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	a6e37031-500a-4a03-acf1-a7563c573320	USD	CREDIT	10	POSTED	2026-12-25 19:44:45.050456+00	1	2026-12-25 19:44:45.040478+00
4612c5a9-97b8-426a-be74-97689bb59d0f	820712b2-285a-4411-b939-a151757a67ae	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	1200	DISCARDED	2026-12-25 19:44:45.104258+00	4	2026-12-25 19:44:45.098417+00
5e30f3ac-bbac-466a-a118-a0ca143ed998	820712b2-285a-4411-b939-a151757a67ae	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	CREDIT	1200	DISCARDED	2026-12-25 19:44:45.104258+00	1	2026-12-25 19:44:45.098417+00
91708c62-06e9-41cf-9641-bf8e4c314699	6243c162-7dd1-4878-a51b-0562a1567a31	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	900	POSTED	2026-12-25 19:44:45.155646+00	6	2026-12-25 19:44:45.151828+00
5e3b03d3-9bf2-46b3-86f1-2fb345cea17e	6243c162-7dd1-4878-a51b-0562a1567a31	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	CREDIT	900	POSTED	2026-12-25 19:44:45.155646+00	3	2026-12-25 19:44:45.151828+00
36db7b17-ea58-498c-8ec9-627483ba48e3	fe04806a-adbd-411c-8734-1d19bef9aebc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	700	DISCARDED	2026-12-25 19:44:45.221072+00	7	2026-12-25 19:44:45.2151+00
f3446808-19ec-4820-82e0-7b0bc4c12c19	fe04806a-adbd-411c-8734-1d19bef9aebc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	CREDIT	700	DISCARDED	2026-12-25 19:44:45.221072+00	4	2026-12-25 19:44:45.2151+00
c799b0ee-9413-4ebf-93bc-96cb18e808aa	cadda280-f8ce-4a33-9983-328d64f20d89	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	300	PENDING	2026-12-25 19:44:45.294128+00	9	2026-12-25 19:44:45.288493+00
9b09f4c5-23fc-42af-a3db-d44a5bee334d	cadda280-f8ce-4a33-9983-328d64f20d89	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	CREDIT	300	PENDING	2026-12-25 19:44:45.294128+00	6	2026-12-25 19:44:45.288493+00
d755279d-e0ea-4113-bd31-4436218f2946	dc155db6-c836-4a0c-be03-c62ad48cb159	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	6deb86a5-9fe5-40bd-9659-2a70edf20685	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-25 19:44:45.362472+00
0d94f22d-403d-4b8f-9e27-11dac5548f7c	dc155db6-c836-4a0c-be03-c62ad48cb159	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-25 19:44:45.362472+00
6b8e5b91-e7d5-409b-8de6-8b70f529195c	665834aa-57ed-446c-ab2f-04a040fe9563	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	1000	POSTED	2026-12-25 19:44:45.530979+00	11	2026-12-25 19:44:45.518618+00
09d3cd49-298a-4046-b942-59e09ac5a731	665834aa-57ed-446c-ab2f-04a040fe9563	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	d409b0b8-e1d7-4988-b57f-07998282c0bd	USD	CREDIT	1000	POSTED	2026-12-25 19:44:45.530979+00	1	2026-12-25 19:44:45.518618+00
9b5fa236-e419-4e97-99ae-8d9fe634b005	665834aa-57ed-446c-ab2f-04a040fe9563	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ea10db5a-026c-49b6-beb5-214ba8a6805b	EUR	DEBIT	1084	POSTED	2026-12-25 19:44:45.530979+00	1	2026-12-25 19:44:45.518618+00
f20dfb8e-3e7f-434c-9899-2c568b54343e	665834aa-57ed-446c-ab2f-04a040fe9563	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	49f947a8-ec20-426c-94cf-c4f91e0dfc7d	EUR	CREDIT	1084	POSTED	2026-12-25 19:44:45.530979+00	1	2026-12-25 19:44:45.518618+00
3bc3a983-d867-40f4-a6af-8e8c70f5b55d	03535823-d20c-4558-9168-ee6dfefc058d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	cfd754e0-f9ab-4a61-81db-4c8181ce3091	USD	DEBIT	10000	POSTED	2026-12-25 19:44:45.820394+00	1	2026-12-25 19:44:45.807443+00
8b4a1f42-835d-41a3-9bc9-9af7dfb4f277	03535823-d20c-4558-9168-ee6dfefc058d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	CREDIT	9680	POSTED	2026-12-25 19:44:45.820394+00	1	2026-12-25 19:44:45.807443+00
c19b69df-cfff-415a-8284-bed606152d16	03535823-d20c-4558-9168-ee6dfefc058d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9d6b43a9-5ec1-49de-972c-a3199c10b77a	USD	CREDIT	320	POSTED	2026-12-25 19:44:45.820394+00	1	2026-12-25 19:44:45.807443+00
d986d88e-cdb5-4241-9840-90e245f33d89	31a13313-91fb-467c-ab1b-00171a622583	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	DEBIT	3000	POSTED	2026-12-25 19:44:45.965645+00	2	2026-12-25 19:44:45.95423+00
71df6442-b4d7-4427-bf39-dc36da78fe21	31a13313-91fb-467c-ab1b-00171a622583	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	cfd754e0-f9ab-4a61-81db-4c8181ce3091	USD	CREDIT	3000	POSTED	2026-12-25 19:44:45.965645+00	2	2026-12-25 19:44:45.95423+00
543c1d2f-f87a-44f5-8c55-1d90ae919730	2dc40868-a514-41ba-bbed-abba5769f6ed	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	cfd754e0-f9ab-4a61-81db-4c8181ce3091	USD	DEBIT	2000	POSTED	2026-12-25 19:44:46.109751+00	3	2026-12-25 19:44:46.104507+00
837ee1c5-30ff-4407-8c63-a90ef67634a6	2dc40868-a514-41ba-bbed-abba5769f6ed	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	CREDIT	1912	POSTED	2026-12-25 19:44:46.109751+00	3	2026-12-25 19:44:46.104507+00
6cc4e52b-e3f9-4c62-9082-da3144223c04	2dc40868-a514-41ba-bbed-abba5769f6ed	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9d6b43a9-5ec1-49de-972c-a3199c10b77a	USD	CREDIT	88	POSTED	2026-12-25 19:44:46.109751+00	2	2026-12-25 19:44:46.104507+00
f27d7759-309e-4505-ac28-9a9ac62abf79	6d291ee1-008d-4826-9318-daa306a7b585	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	DEBIT	2000	POSTED	2026-12-25 19:44:46.205405+00	4	2026-12-25 19:44:46.198854+00
167b1c38-f745-4b7d-b014-307987a90636	6d291ee1-008d-4826-9318-daa306a7b585	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	cfd754e0-f9ab-4a61-81db-4c8181ce3091	USD	CREDIT	2000	POSTED	2026-12-25 19:44:46.205405+00	4	2026-12-25 19:44:46.198854+00
5deae58b-dc7e-4254-9c1c-031268fea8f0	0e8282fa-5271-49b6-bb5a-e17399052a0d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	cfd754e0-f9ab-4a61-81db-4c8181ce3091	USD	DEBIT	3500	POSTED	2026-12-25 19:44:46.364062+00	5	2026-12-25 19:44:46.357867+00
8a5e6801-470c-4e51-af30-04d2b3cddb0f	0e8282fa-5271-49b6-bb5a-e17399052a0d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	CREDIT	3368	POSTED	2026-12-25 19:44:46.364062+00	5	2026-12-25 19:44:46.357867+00
e9397cbd-3ba5-480e-aecc-58e3df81f14d	0e8282fa-5271-49b6-bb5a-e17399052a0d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9d6b43a9-5ec1-49de-972c-a3199c10b77a	USD	CREDIT	132	POSTED	2026-12-25 19:44:46.364062+00	3	2026-12-25 19:44:46.357867+00
89438aa8-2190-4daf-9a1b-ad706a8a0cef	aa204751-09f2-46b5-85bc-305c264a085a	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	4000	DISCARDED	2026-12-25 19:44:46.725867+00	12	2026-12-25 19:44:46.703617+00
39488929-e3b6-413e-bbc1-0b515faddb0f	aa204751-09f2-46b5-85bc-305c264a085a	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	CREDIT	4000	DISCARDED	2026-12-25 19:44:46.725867+00	6	2026-12-25 19:44:46.703617+00
13028c3f-4d71-4787-86e7-faecdf622105	0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	4000	POSTED	2026-12-25 19:44:46.792759+00	14	2026-12-25 19:44:46.775816+00
268632f3-6981-423d-95ad-cea90ee1e535	0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	CREDIT	4000	POSTED	2026-12-25 19:44:46.792759+00	8	2026-12-25 19:44:46.775816+00
eece021a-7679-4951-bede-30f1b7f3f44d	6f5c7118-ba7b-425e-8c99-28d5d38ff435	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	DEBIT	146	POSTED	2026-12-25 19:44:46.781315+00	9	2026-12-25 19:44:46.775816+00
f5fa4fdc-6b47-442e-9eb3-dfeb1d58543e	6f5c7118-ba7b-425e-8c99-28d5d38ff435	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9d6b43a9-5ec1-49de-972c-a3199c10b77a	USD	CREDIT	146	POSTED	2026-12-25 19:44:46.781315+00	4	2026-12-25 19:44:46.775816+00
e45fdfc9-b3e9-4f02-a4a7-64a0daa17163	5ea52d3f-8c8f-4997-966f-b788c65e68dc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	DEBIT	1000	POSTED	2026-12-25 19:44:46.943932+00	10	2026-12-25 19:44:46.932986+00
d35b548a-279f-44fc-825e-16e74239157f	5ea52d3f-8c8f-4997-966f-b788c65e68dc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	CREDIT	1000	POSTED	2026-12-25 19:44:46.943932+00	15	2026-12-25 19:44:46.932986+00
eee4d132-31f6-4563-beb4-1fcee5f99640	e6cda749-da87-460f-bb48-4a733333f11b	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	800	PENDING	2026-12-25 19:44:47.042258+00	16	2026-12-25 19:44:47.021893+00
749d4af3-8c12-4497-9ae1-ece21fd88ac6	e6cda749-da87-460f-bb48-4a733333f11b	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	CREDIT	800	PENDING	2026-12-25 19:44:47.042258+00	11	2026-12-25 19:44:47.021893+00
f1291193-279e-4cfd-8549-c0ea7a575576	51a25e37-8c6a-4e0c-be5b-2731c9db5851	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	DEBIT	600	DISCARDED	2026-12-25 19:44:47.106957+00	17	2026-12-25 19:44:47.096372+00
b5cea777-a5df-4aaa-8e96-a47f298adc57	51a25e37-8c6a-4e0c-be5b-2731c9db5851	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	CREDIT	600	DISCARDED	2026-12-25 19:44:47.106957+00	12	2026-12-25 19:44:47.096372+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-25 14:44:37.872822	12	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-25 14:44:37.920887	8	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-25 14:44:37.945134	31	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-25 14:44:37.995619	19	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-25 14:44:38.031947	4	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-25 14:44:38.048968	13	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-25 14:44:38.074384	17	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-25 14:44:38.104105	9	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-25 14:44:38.125373	15	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-25 14:44:38.156032	57	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-25 14:44:38.229206	43	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-25 14:44:38.294075	11	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-25 14:44:38.316977	3	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-25 14:44:38.328777	35	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-25 14:44:38.37672	66	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-25 14:44:38.461778	9	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-25 14:44:38.479863	9	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-25 14:44:38.499562	51	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-25 14:44:38.570398	20	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-25 14:44:38.603797	27	t
21	21	processor integrations	SQL	V21__processor_integrations.sql	1628882992	ledgerline_owner	2026-12-25 14:44:38.646032	22	t
22	22	transactional outbox	SQL	V22__transactional_outbox.sql	1325958976	ledgerline_owner	2026-12-25 14:44:38.67795	20	t
23	23	event consumers	SQL	V23__event_consumers.sql	-848130060	ledgerline_owner	2026-12-25 14:44:38.70812	45	t
24	24	merchant webhooks	SQL	V24__merchant_webhooks.sql	-1999924359	ledgerline_owner	2026-12-25 14:44:38.766319	48	t
25	25	webhook attempt cap	SQL	V25__webhook_attempt_cap.sql	-140314948	ledgerline_owner	2026-12-25 14:44:38.846912	10	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
82130213-91c8-4633-a27f-e1ec65375773	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	665834aa-57ed-446c-ab2f-04a040fe9563	9f1c4986-7c68-4e2a-8a50-f179f32fb893	49f947a8-ec20-426c-94cf-c4f91e0dfc7d	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.518618+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
58a5fc82-1b6b-4a6d-b258-17dcbde20a4d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	820712b2-285a-4411-b939-a151757a67ae	9f1c4986-7c68-4e2a-8a50-f179f32fb893	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	1200	CAPTURED	900	6243c162-7dd1-4878-a51b-0562a1567a31	2026-12-26 19:44:45.07617+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.098417+00	2026-12-25 19:44:45.151828+00	\N
2d3c5a96-d7d6-4462-8c96-6207f578b4a7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	fe04806a-adbd-411c-8734-1d19bef9aebc	9f1c4986-7c68-4e2a-8a50-f179f32fb893	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	700	RELEASED	\N	\N	2026-12-26 19:44:45.201592+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.2151+00	2026-12-25 19:44:45.25872+00	\N
304b33be-60bd-419c-846f-fc5a96907b6f	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	cadda280-f8ce-4a33-9983-328d64f20d89	9f1c4986-7c68-4e2a-8a50-f179f32fb893	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	300	AUTHORIZED	\N	\N	2026-12-26 19:44:45.276067+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	2026-12-25 19:44:45.288493+00	\N	\N
d1358a5a-ac48-4458-8192-11e8deceed08	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	aa204751-09f2-46b5-85bc-305c264a085a	9f1c4986-7c68-4e2a-8a50-f179f32fb893	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	4000	CAPTURED	4000	0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9	2027-01-01 19:44:46.722572+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.703617+00	2026-12-25 19:44:46.775816+00	PAYMENTS
135016c8-b9a4-4899-97f7-4580e12e9dcd	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	e6cda749-da87-460f-bb48-4a733333f11b	9f1c4986-7c68-4e2a-8a50-f179f32fb893	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	800	AUTHORIZED	\N	\N	2027-01-01 19:44:47.039679+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	2026-12-25 19:44:47.021893+00	\N	PAYMENTS
3086e267-af17-41c7-afc6-8d556dae8a13	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	51a25e37-8c6a-4e0c-be5b-2731c9db5851	9f1c4986-7c68-4e2a-8a50-f179f32fb893	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	600	RELEASED	\N	\N	2027-01-01 19:44:47.105256+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.096372+00	2026-12-25 19:44:47.15378+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	f33dca81-93d0-4a55-871f-123992732461	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x247d0c624bb2d26e84dd53debe650d9d47d71726f471a593dc84c2571df40ab4	17f5db9b-24f0-48a0-af5e-95d577bc4572	201	{"id":"17f5db9b-24f0-48a0-af5e-95d577bc4572","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:44:44.782161Z","createdAt":"2026-12-25T19:44:44.770084Z","bookingSeq":1,"createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"17f5db9b-24f0-48a0-af5e-95d577bc4572","accountId":"6deb86a5-9fe5-40bd-9659-2a70edf20685","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:44:44.782161Z"},{"transactionId":"17f5db9b-24f0-48a0-af5e-95d577bc4572","accountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:44:44.782161Z"}]}	2026-12-25 19:44:44.770084+00	2026-12-25 19:44:44.770084+00	POST_TRANSACTION	TRANSACTION	17f5db9b-24f0-48a0-af5e-95d577bc4572	/v1/transactions/17f5db9b-24f0-48a0-af5e-95d577bc4572
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	8aaa06ac-5bb2-4690-b159-64c6fbf408f4	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\xc4d0e46b8eaae20a128a0b591167e0bd51a08154a159e793a918b3dea0a6629e	3592b0cf-adda-420f-8bff-0eb38437183e	201	{"id":"3592b0cf-adda-420f-8bff-0eb38437183e","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:44:44.941626Z","createdAt":"2026-12-25T19:44:44.937890Z","bookingSeq":2,"createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"3592b0cf-adda-420f-8bff-0eb38437183e","accountId":"6deb86a5-9fe5-40bd-9659-2a70edf20685","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-25T19:44:44.941626Z"},{"transactionId":"3592b0cf-adda-420f-8bff-0eb38437183e","accountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-25T19:44:44.941626Z"}]}	2026-12-25 19:44:44.93789+00	2026-12-25 19:44:44.93789+00	POST_TRANSACTION	TRANSACTION	3592b0cf-adda-420f-8bff-0eb38437183e	/v1/transactions/3592b0cf-adda-420f-8bff-0eb38437183e
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	1b3482ab-50ff-405e-80e4-3fee3d7c2d8d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x6f97d61f6e72aea3195e40c66a98f740dfa2eea0fcd908cfb10548b35bc54ffa	808808e1-786e-422b-b156-3b17fb32a442	201	{"id":"808808e1-786e-422b-b156-3b17fb32a442","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","status":"POSTED","kind":"REVERSAL","description":"Reversal of 3592b0cf-adda-420f-8bff-0eb38437183e","externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:44:44.990524Z","createdAt":"2026-12-25T19:44:44.979346Z","bookingSeq":3,"createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","reversesTransactionId":"3592b0cf-adda-420f-8bff-0eb38437183e","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"808808e1-786e-422b-b156-3b17fb32a442","accountId":"6deb86a5-9fe5-40bd-9659-2a70edf20685","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-25T19:44:44.990524Z"},{"transactionId":"808808e1-786e-422b-b156-3b17fb32a442","accountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-25T19:44:44.990524Z"}]}	2026-12-25 19:44:44.979346+00	2026-12-25 19:44:44.979346+00	REVERSE_TRANSACTION	TRANSACTION	808808e1-786e-422b-b156-3b17fb32a442	/v1/transactions/808808e1-786e-422b-b156-3b17fb32a442
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	169c79ae-65fe-49a3-bc50-093f357a8813	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x46564be8924a15a642caca089012a87388a7c7a26a2949b4df47807ad9dac0b6	95b0cafa-70d1-481c-ae9d-26d40e84ae5c	201	{"id":"95b0cafa-70d1-481c-ae9d-26d40e84ae5c","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-25T19:44:45.050456Z","createdAt":"2026-12-25T19:44:45.040478Z","bookingSeq":4,"createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","reversesTransactionId":null,"adjustsTransactionId":"3592b0cf-adda-420f-8bff-0eb38437183e","reason":"bank fee correction","entries":[{"transactionId":"95b0cafa-70d1-481c-ae9d-26d40e84ae5c","accountId":"a6e37031-500a-4a03-acf1-a7563c573320","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:44:45.050456Z"},{"transactionId":"95b0cafa-70d1-481c-ae9d-26d40e84ae5c","accountId":"d1ad36de-cb76-4def-8d81-93f5a67eb8d3","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-25T19:44:45.050456Z"}]}	2026-12-25 19:44:45.040478+00	2026-12-25 19:44:45.040478+00	POST_TRANSACTION	TRANSACTION	95b0cafa-70d1-481c-ae9d-26d40e84ae5c	/v1/transactions/95b0cafa-70d1-481c-ae9d-26d40e84ae5c
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	fddfe6ca-aea2-42b4-b7ef-7749e3cd7fce	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x216c2e3eb476fbe3f8035c9d3062e3a26b49085ad4635e39b7efecb476fb14f5	820712b2-285a-4411-b939-a151757a67ae	201	{"id":"58a5fc82-1b6b-4a6d-b258-17dcbde20a4d","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","state":"AUTHORIZED","sourceAccountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","destinationAccountId":"79f93187-4b45-45b2-ba08-1fab4d2977c9","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"820712b2-285a-4411-b939-a151757a67ae","captureTransactionId":null,"expiresAt":"2026-12-26T19:44:45.076170Z","createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","closedBy":null,"createdAt":"2026-12-25T19:44:45.098417Z","closedAt":null}	2026-12-25 19:44:45.098417+00	2026-12-25 19:44:45.098417+00	AUTHORIZE_HOLD	HOLD	58a5fc82-1b6b-4a6d-b258-17dcbde20a4d	/v1/holds/58a5fc82-1b6b-4a6d-b258-17dcbde20a4d
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2d2c2d71-834c-4694-8f00-df085abea6f5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x3fdefec37282bf869eabcb47dec533be3d69e35f60c1887f153e8dddc7e47595	6243c162-7dd1-4878-a51b-0562a1567a31	200	{"id":"58a5fc82-1b6b-4a6d-b258-17dcbde20a4d","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","state":"CAPTURED","sourceAccountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","destinationAccountId":"79f93187-4b45-45b2-ba08-1fab4d2977c9","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"820712b2-285a-4411-b939-a151757a67ae","captureTransactionId":"6243c162-7dd1-4878-a51b-0562a1567a31","expiresAt":"2026-12-26T19:44:45.076170Z","createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","closedBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","createdAt":"2026-12-25T19:44:45.098417Z","closedAt":"2026-12-25T19:44:45.151828Z"}	2026-12-25 19:44:45.151828+00	2026-12-25 19:44:45.151828+00	CAPTURE_HOLD	HOLD	58a5fc82-1b6b-4a6d-b258-17dcbde20a4d	/v1/holds/58a5fc82-1b6b-4a6d-b258-17dcbde20a4d
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	e63fe63a-a458-4c4a-9089-dcf2ec202181	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x09561ad0d9cf7f036f391978c16cc29e10e529058ab28ec5e41f01c8f7558721	fe04806a-adbd-411c-8734-1d19bef9aebc	201	{"id":"2d3c5a96-d7d6-4462-8c96-6207f578b4a7","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","state":"AUTHORIZED","sourceAccountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","destinationAccountId":"79f93187-4b45-45b2-ba08-1fab4d2977c9","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"fe04806a-adbd-411c-8734-1d19bef9aebc","captureTransactionId":null,"expiresAt":"2026-12-26T19:44:45.201592Z","createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","closedBy":null,"createdAt":"2026-12-25T19:44:45.215100Z","closedAt":null}	2026-12-25 19:44:45.2151+00	2026-12-25 19:44:45.2151+00	AUTHORIZE_HOLD	HOLD	2d3c5a96-d7d6-4462-8c96-6207f578b4a7	/v1/holds/2d3c5a96-d7d6-4462-8c96-6207f578b4a7
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	9d38f762-b972-4040-a424-4011abf831fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\xcd2a97d280c80b54b4569a33136edc69e08940175398ccde6319e4306e79bc6c	\N	200	{"id":"2d3c5a96-d7d6-4462-8c96-6207f578b4a7","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","state":"RELEASED","sourceAccountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","destinationAccountId":"79f93187-4b45-45b2-ba08-1fab4d2977c9","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"fe04806a-adbd-411c-8734-1d19bef9aebc","captureTransactionId":null,"expiresAt":"2026-12-26T19:44:45.201592Z","createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","closedBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","createdAt":"2026-12-25T19:44:45.215100Z","closedAt":"2026-12-25T19:44:45.258720Z"}	2026-12-25 19:44:45.25872+00	2026-12-25 19:44:45.25872+00	RELEASE_HOLD	HOLD	2d3c5a96-d7d6-4462-8c96-6207f578b4a7	/v1/holds/2d3c5a96-d7d6-4462-8c96-6207f578b4a7
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	8094370a-821a-431a-9901-4b914d6f4079	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x8dff2dbdde3481c69b95e617c00a930dfc5f2e3305d1f48ee7e16b22768c0b2d	cadda280-f8ce-4a33-9983-328d64f20d89	201	{"id":"304b33be-60bd-419c-846f-fc5a96907b6f","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","state":"AUTHORIZED","sourceAccountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","destinationAccountId":"79f93187-4b45-45b2-ba08-1fab4d2977c9","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"cadda280-f8ce-4a33-9983-328d64f20d89","captureTransactionId":null,"expiresAt":"2026-12-26T19:44:45.276067Z","createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","closedBy":null,"createdAt":"2026-12-25T19:44:45.288493Z","closedAt":null}	2026-12-25 19:44:45.288493+00	2026-12-25 19:44:45.288493+00	AUTHORIZE_HOLD	HOLD	304b33be-60bd-419c-846f-fc5a96907b6f	/v1/holds/304b33be-60bd-419c-846f-fc5a96907b6f
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	389147e5-8c63-443b-b577-5b4e8b9b1fa7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\x3f0c81f1eead003ab2507640db4061f5a8c90e38d07b9deb83e75fb8b5d9d988	dc155db6-c836-4a0c-be03-c62ad48cb159	201	{"id":"dc155db6-c836-4a0c-be03-c62ad48cb159","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-25T19:44:45.362472Z","bookingSeq":9,"createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"dc155db6-c836-4a0c-be03-c62ad48cb159","accountId":"6deb86a5-9fe5-40bd-9659-2a70edf20685","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"dc155db6-c836-4a0c-be03-c62ad48cb159","accountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-25 19:44:45.362472+00	2026-12-25 19:44:45.362472+00	POST_TRANSACTION	TRANSACTION	dc155db6-c836-4a0c-be03-c62ad48cb159	/v1/transactions/dc155db6-c836-4a0c-be03-c62ad48cb159
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	5819bfed-8c1c-4735-a034-42d5fb934279	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	\\xf128f903649a1b492c9b13801a9ff022c1d34402b6968304582d8419a551d03f	665834aa-57ed-446c-ab2f-04a040fe9563	201	{"id":"82130213-91c8-4633-a27f-e1ec65375773","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","transactionId":"665834aa-57ed-446c-ab2f-04a040fe9563","sourceAccountId":"9f1c4986-7c68-4e2a-8a50-f179f32fb893","targetAccountId":"49f947a8-ec20-426c-94cf-c4f91e0dfc7d","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"66b5d34b-23a2-419d-b7cb-49fc9ad918a6","createdAt":"2026-12-25T19:44:45.518618Z"}	2026-12-25 19:44:45.518618+00	2026-12-25 19:44:45.518618+00	CONVERT_FX	FX_CONVERSION	82130213-91c8-4633-a27f-e1ec65375773	/v1/fx-conversions/82130213-91c8-4633-a27f-e1ec65375773
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason) FROM stdin;
17f5db9b-24f0-48a0-af5e-95d577bc4572	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	transfer	2026-12-25 19:44:44.782161+00	2026-12-25 19:44:44.770084+00	1	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	STANDARD	\N	\N	\N
3592b0cf-adda-420f-8bff-0eb38437183e	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	transfer	2026-12-25 19:44:44.941626+00	2026-12-25 19:44:44.93789+00	2	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	STANDARD	\N	\N	\N
808808e1-786e-422b-b156-3b17fb32a442	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Reversal of 3592b0cf-adda-420f-8bff-0eb38437183e	2026-12-25 19:44:44.990524+00	2026-12-25 19:44:44.979346+00	3	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	REVERSAL	3592b0cf-adda-420f-8bff-0eb38437183e	\N	\N
95b0cafa-70d1-481c-ae9d-26d40e84ae5c	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	\N	2026-12-25 19:44:45.050456+00	2026-12-25 19:44:45.040478+00	4	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	ADJUSTMENT	\N	3592b0cf-adda-420f-8bff-0eb38437183e	bank fee correction
820712b2-285a-4411-b939-a151757a67ae	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ARCHIVED	\N	2026-12-25 19:44:45.104258+00	2026-12-25 19:44:45.098417+00	5	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
6243c162-7dd1-4878-a51b-0562a1567a31	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Capture of hold 58a5fc82-1b6b-4a6d-b258-17dcbde20a4d	2026-12-25 19:44:45.155646+00	2026-12-25 19:44:45.151828+00	6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_CAPTURE	\N	\N	\N
fe04806a-adbd-411c-8734-1d19bef9aebc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ARCHIVED	\N	2026-12-25 19:44:45.221072+00	2026-12-25 19:44:45.2151+00	7	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
cadda280-f8ce-4a33-9983-328d64f20d89	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	PENDING	\N	2026-12-25 19:44:45.294128+00	2026-12-25 19:44:45.288493+00	8	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
dc155db6-c836-4a0c-be03-c62ad48cb159	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-25 19:44:45.362472+00	9	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	STANDARD	\N	\N	\N
665834aa-57ed-446c-ab2f-04a040fe9563	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	\N	2026-12-25 19:44:45.530979+00	2026-12-25 19:44:45.518618+00	10	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N
03535823-d20c-4558-9168-ee6dfefc058d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Capture of payment 2a9178cc-d840-4655-a56f-37c1c3c2b7fc	2026-12-25 19:44:45.820394+00	2026-12-25 19:44:45.807443+00	11	00000000-0000-0000-0000-000000000000	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
31a13313-91fb-467c-ab1b-00171a622583	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Refund 026a7ed3-6731-4e8b-b30e-e2dc95637757 of payment 2a9178cc-d840-4655-a56f-37c1c3c2b7fc	2026-12-25 19:44:45.965645+00	2026-12-25 19:44:45.95423+00	12	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	REFUND	\N	\N	\N
2dc40868-a514-41ba-bbed-abba5769f6ed	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Capture of payment e6fadf75-4c27-41a2-a841-44dc76a94334	2026-12-25 19:44:46.109751+00	2026-12-25 19:44:46.104507+00	13	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
6d291ee1-008d-4826-9318-daa306a7b585	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Refund 513ef51b-09ec-41b7-bc7f-03f66b2cd624 of payment e6fadf75-4c27-41a2-a841-44dc76a94334	2026-12-25 19:44:46.205405+00	2026-12-25 19:44:46.198854+00	14	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	REFUND	\N	\N	\N
0e8282fa-5271-49b6-bb5a-e17399052a0d	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Capture of payment f7bffb1c-f10d-468a-b48c-ac9d7a69af78	2026-12-25 19:44:46.364062+00	2026-12-25 19:44:46.357867+00	15	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
aa204751-09f2-46b5-85bc-305c264a085a	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ARCHIVED	Payment 3fb2dc57-b953-4e03-9f30-907279b9a6b8	2026-12-25 19:44:46.725867+00	2026-12-25 19:44:46.703617+00	16	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Capture of hold d1358a5a-ac48-4458-8192-11e8deceed08	2026-12-25 19:44:46.792759+00	2026-12-25 19:44:46.775816+00	17	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_CAPTURE	\N	\N	\N
6f5c7118-ba7b-425e-8c99-28d5d38ff435	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Fee of hold capture d1358a5a-ac48-4458-8192-11e8deceed08	2026-12-25 19:44:46.781315+00	2026-12-25 19:44:46.775816+00	18	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	PAYMENT_FEE	\N	\N	\N
5ea52d3f-8c8f-4997-966f-b788c65e68dc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	POSTED	Refund 79d39c90-5748-4316-859f-8b598573cedc of payment 3fb2dc57-b953-4e03-9f30-907279b9a6b8	2026-12-25 19:44:46.943932+00	2026-12-25 19:44:46.932986+00	19	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	REFUND	\N	\N	\N
e6cda749-da87-460f-bb48-4a733333f11b	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	PENDING	Payment 53b964cf-0daf-4592-b9b4-bfe500861d95	2026-12-25 19:44:47.042258+00	2026-12-25 19:44:47.021893+00	20	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
51a25e37-8c6a-4e0c-be5b-2731c9db5851	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ARCHIVED	Payment ee252f2b-4d46-49fc-9010-655fda85d4f7	2026-12-25 19:44:47.106957+00	2026-12-25 19:44:47.096372+00	21	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger-fb8c3524-12d1-4270-b530-213269733c0d	USD	2026-12-25 19:44:44.331521+00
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
9966abaa-465e-4138-bf9a-dfcf75b90494	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	M1	Merchant one	USD	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	290	30	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:44.47821+00
\.


--
-- Data for Name: outbox_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.outbox_events (id, seq, aggregate_type, aggregate_id, aggregate_version, ledger_id, source_table, source_id, topic, partition_key, event_type, schema_subject, payload_json, created_at, published_at, publish_attempts, last_error) FROM stdin;
79c03e85-ff1b-4475-8f78-f27c920803c2	1	LEDGER_TRANSACTION	17f5db9b-24f0-48a0-af5e-95d577bc4572	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	17f5db9b-24f0-48a0-af5e-95d577bc4572	ledgerline.ledger.transactions	17f5db9b-24f0-48a0-af5e-95d577bc4572	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "af020cf4-3682-483e-ad01-f886cb25c57c", "direction": "DEBIT", "account_id": "6deb86a5-9fe5-40bd-9659-2a70edf20685", "amount_minor": 50000, "account_version": 1}, {"currency": "USD", "entry_id": "bb445d10-b1bf-4ad5-bfd7-6ea2534a4c4b", "direction": "CREDIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 50000, "account_version": 1}], "envelope": {"event_id": "79c03e85-ff1b-4475-8f78-f27c920803c2", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227884782161, "recorded_at": 1798227884880357, "aggregate_id": "17f5db9b-24f0-48a0-af5e-95d577bc4572", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "6ed56020-5661-41d0-8845-aad391c7c5db", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 1, "description": {"string": "transfer"}, "effective_at": 1798227884782161, "transaction_id": "17f5db9b-24f0-48a0-af5e-95d577bc4572", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:44.770084+00	\N	0	\N
39bf47ad-d859-45ba-9bb4-b07f46cfff39	2	LEDGER_TRANSACTION	3592b0cf-adda-420f-8bff-0eb38437183e	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	3592b0cf-adda-420f-8bff-0eb38437183e	ledgerline.ledger.transactions	3592b0cf-adda-420f-8bff-0eb38437183e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "7f96daa7-522c-4703-a0c4-fee55756f662", "direction": "DEBIT", "account_id": "6deb86a5-9fe5-40bd-9659-2a70edf20685", "amount_minor": 4000, "account_version": 2}, {"currency": "USD", "entry_id": "be6bd716-dba4-431f-bfba-c7021f1f4081", "direction": "CREDIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 4000, "account_version": 2}], "envelope": {"event_id": "39bf47ad-d859-45ba-9bb4-b07f46cfff39", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227884941626, "recorded_at": 1798227884950449, "aggregate_id": "3592b0cf-adda-420f-8bff-0eb38437183e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "6056d67f-0131-4a3e-badf-19e7bf25560d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 2, "description": {"string": "transfer"}, "effective_at": 1798227884941626, "transaction_id": "3592b0cf-adda-420f-8bff-0eb38437183e", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:44.93789+00	\N	0	\N
12bf7953-bd65-4555-bc6e-c747dc604aa8	3	LEDGER_TRANSACTION	808808e1-786e-422b-b156-3b17fb32a442	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	808808e1-786e-422b-b156-3b17fb32a442	ledgerline.ledger.transactions	808808e1-786e-422b-b156-3b17fb32a442	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "58a778b0-87d9-4de8-aed0-15d876ec13a5", "direction": "CREDIT", "account_id": "6deb86a5-9fe5-40bd-9659-2a70edf20685", "amount_minor": 4000, "account_version": 3}, {"currency": "USD", "entry_id": "df6a1e1d-e225-4322-b23c-a25a8e27ed41", "direction": "DEBIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 4000, "account_version": 3}], "envelope": {"event_id": "12bf7953-bd65-4555-bc6e-c747dc604aa8", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227884990524, "recorded_at": 1798227885006293, "aggregate_id": "808808e1-786e-422b-b156-3b17fb32a442", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "14fa022f-5070-4624-97fb-8d6ce0105a3b", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 3, "description": {"string": "Reversal of 3592b0cf-adda-420f-8bff-0eb38437183e"}, "effective_at": 1798227884990524, "transaction_id": "808808e1-786e-422b-b156-3b17fb32a442", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": {"string": "3592b0cf-adda-420f-8bff-0eb38437183e"}}	2026-12-25 19:44:44.979346+00	\N	0	\N
2be57578-eb72-4754-b0d3-3a28acb2c7e0	4	LEDGER_TRANSACTION	95b0cafa-70d1-481c-ae9d-26d40e84ae5c	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	95b0cafa-70d1-481c-ae9d-26d40e84ae5c	ledgerline.ledger.transactions	95b0cafa-70d1-481c-ae9d-26d40e84ae5c	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "bank fee correction"}, "entries": [{"currency": "USD", "entry_id": "e70edd78-cd3e-4587-b13e-9088a87515e5", "direction": "DEBIT", "account_id": "d1ad36de-cb76-4def-8d81-93f5a67eb8d3", "amount_minor": 10, "account_version": 1}, {"currency": "USD", "entry_id": "233ba4b1-c761-4a2b-8c3f-077eb23e5366", "direction": "CREDIT", "account_id": "a6e37031-500a-4a03-acf1-a7563c573320", "amount_minor": 10, "account_version": 1}], "envelope": {"event_id": "2be57578-eb72-4754-b0d3-3a28acb2c7e0", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227885050456, "recorded_at": 1798227885064705, "aggregate_id": "95b0cafa-70d1-481c-ae9d-26d40e84ae5c", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "287cd7cd-23e8-4d25-9d77-0a741bef6f47", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 4, "description": null, "effective_at": 1798227885050456, "transaction_id": "95b0cafa-70d1-481c-ae9d-26d40e84ae5c", "external_reference": null, "adjusts_transaction_id": {"string": "3592b0cf-adda-420f-8bff-0eb38437183e"}, "reverses_transaction_id": null}	2026-12-25 19:44:45.040478+00	\N	0	\N
886ed9a3-0ec7-430d-9c64-6163be91f773	5	LEDGER_TRANSACTION	6243c162-7dd1-4878-a51b-0562a1567a31	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	6243c162-7dd1-4878-a51b-0562a1567a31	ledgerline.ledger.transactions	6243c162-7dd1-4878-a51b-0562a1567a31	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "91708c62-06e9-41cf-9641-bf8e4c314699", "direction": "DEBIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 900, "account_version": 6}, {"currency": "USD", "entry_id": "5e3b03d3-9bf2-46b3-86f1-2fb345cea17e", "direction": "CREDIT", "account_id": "79f93187-4b45-45b2-ba08-1fab4d2977c9", "amount_minor": 900, "account_version": 3}], "envelope": {"event_id": "886ed9a3-0ec7-430d-9c64-6163be91f773", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227885155646, "recorded_at": 1798227885182169, "aggregate_id": "6243c162-7dd1-4878-a51b-0562a1567a31", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "32cd7fcb-251f-4e6f-acf7-6241b81478ac", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 6, "description": {"string": "Capture of hold 58a5fc82-1b6b-4a6d-b258-17dcbde20a4d"}, "effective_at": 1798227885155646, "transaction_id": "6243c162-7dd1-4878-a51b-0562a1567a31", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:45.151828+00	\N	0	\N
1caeef43-0171-495f-9253-8090eb6f178a	6	LEDGER_TRANSACTION	dc155db6-c836-4a0c-be03-c62ad48cb159	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	dc155db6-c836-4a0c-be03-c62ad48cb159	ledgerline.ledger.transactions	dc155db6-c836-4a0c-be03-c62ad48cb159	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "d755279d-e0ea-4113-bd31-4436218f2946", "direction": "DEBIT", "account_id": "6deb86a5-9fe5-40bd-9659-2a70edf20685", "amount_minor": 2500, "account_version": 4}, {"currency": "USD", "entry_id": "0d94f22d-403d-4b8f-9e27-11dac5548f7c", "direction": "CREDIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 2500, "account_version": 10}], "envelope": {"event_id": "1caeef43-0171-495f-9253-8090eb6f178a", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1794355200000000, "recorded_at": 1798227885377743, "aggregate_id": "dc155db6-c836-4a0c-be03-c62ad48cb159", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "9d235d69-cf35-4a57-95c0-47e1e5f9b3db", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 9, "description": {"string": "transfer"}, "effective_at": 1794355200000000, "transaction_id": "dc155db6-c836-4a0c-be03-c62ad48cb159", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:45.362472+00	\N	0	\N
a12f2265-5150-4819-acf4-f8e9890a23bc	7	ACCOUNTING_PERIOD	f075f548-ce99-44fe-9dcc-8d8090a7cfd8	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	accounting_periods	f075f548-ce99-44fe-9dcc-8d8090a7cfd8	ledgerline.periods	f075f548-ce99-44fe-9dcc-8d8090a7cfd8	AccountingPeriodClosed	com.ledgerline.events.v1.AccountingPeriodClosed	{"ends_at": 1796083200000000, "envelope": {"event_id": "a12f2265-5150-4819-acf4-f8e9890a23bc", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "AccountingPeriodClosed", "occurred_at": 1798227885410208, "recorded_at": 1798227885421640, "aggregate_id": "f075f548-ce99-44fe-9dcc-8d8090a7cfd8", "aggregate_type": "ACCOUNTING_PERIOD", "correlation_id": "bb13be46-e9e8-4893-ba23-b344728b348b", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798227885410208, "closed_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "period_id": "f075f548-ce99-44fe-9dcc-8d8090a7cfd8", "starts_at": 1793491200000000, "closing_balances": [{"currency": "USD", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "6deb86a5-9fe5-40bd-9659-2a70edf20685", "posted_debits_minor": 2500, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "79f93187-4b45-45b2-ba08-1fab4d2977c9", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "8edaf429-869f-452e-8b30-21bdee0fc4da", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "9d6b43a9-5ec1-49de-972c-a3199c10b77a", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "posted_debits_minor": 0, "posted_credits_minor": 2500}, {"currency": "USD", "account_id": "a6e37031-500a-4a03-acf1-a7563c573320", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "b7465f98-4e4a-49bc-9f26-0fe909fb54da", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "cfd754e0-f9ab-4a61-81db-4c8181ce3091", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "d1ad36de-cb76-4def-8d81-93f5a67eb8d3", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "d2e2464c-4dcd-4265-a538-849ecc920d8c", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "d409b0b8-e1d7-4988-b57f-07998282c0bd", "posted_debits_minor": 0, "posted_credits_minor": 0}]}	2026-12-25 19:44:45.402972+00	\N	0	\N
ef8454b9-3090-414f-8716-149ef0a8379d	8	LEDGER_TRANSACTION	665834aa-57ed-446c-ab2f-04a040fe9563	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	665834aa-57ed-446c-ab2f-04a040fe9563	ledgerline.ledger.transactions	665834aa-57ed-446c-ab2f-04a040fe9563	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "FX_CONVERSION", "reason": null, "entries": [{"currency": "USD", "entry_id": "6b8e5b91-e7d5-409b-8de6-8b70f529195c", "direction": "DEBIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 1000, "account_version": 11}, {"currency": "USD", "entry_id": "09d3cd49-298a-4046-b942-59e09ac5a731", "direction": "CREDIT", "account_id": "d409b0b8-e1d7-4988-b57f-07998282c0bd", "amount_minor": 1000, "account_version": 1}, {"currency": "EUR", "entry_id": "9b5fa236-e419-4e97-99ae-8d9fe634b005", "direction": "DEBIT", "account_id": "ea10db5a-026c-49b6-beb5-214ba8a6805b", "amount_minor": 1084, "account_version": 1}, {"currency": "EUR", "entry_id": "f20dfb8e-3e7f-434c-9899-2c568b54343e", "direction": "CREDIT", "account_id": "49f947a8-ec20-426c-94cf-c4f91e0dfc7d", "amount_minor": 1084, "account_version": 1}], "envelope": {"event_id": "ef8454b9-3090-414f-8716-149ef0a8379d", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227885530979, "recorded_at": 1798227885539391, "aggregate_id": "665834aa-57ed-446c-ab2f-04a040fe9563", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "6f756475-535c-47fa-90bc-f798cf7562c8", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 10, "description": null, "effective_at": 1798227885530979, "transaction_id": "665834aa-57ed-446c-ab2f-04a040fe9563", "external_reference": {"string": "fx-upgrade"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:45.518618+00	\N	0	\N
febbd969-6f1b-448d-8eaf-9c4f67714298	9	FX_CONVERSION	82130213-91c8-4633-a27f-e1ec65375773	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	fx_conversions	82130213-91c8-4633-a27f-e1ec65375773	ledgerline.fx	82130213-91c8-4633-a27f-e1ec65375773	FxConversionExecuted	com.ledgerline.events.v1.FxConversionExecuted	{"rate": "1.0845", "envelope": {"event_id": "febbd969-6f1b-448d-8eaf-9c4f67714298", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "FxConversionExecuted", "occurred_at": 1798227885530979, "recorded_at": 1798227885548592, "aggregate_id": "82130213-91c8-4633-a27f-e1ec65375773", "aggregate_type": "FX_CONVERSION", "correlation_id": "6f756475-535c-47fa-90bc-f798cf7562c8", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "rate_source": "treasury-desk", "effective_at": 1798227885530979, "conversion_id": "82130213-91c8-4633-a27f-e1ec65375773", "rounding_mode": "HALF_EVEN", "residual_minor": "0.5", "transaction_id": "665834aa-57ed-446c-ab2f-04a040fe9563", "quote_reference": "quote-upgrade", "source_currency": "USD", "target_currency": "EUR", "source_account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "target_account_id": "49f947a8-ec20-426c-94cf-c4f91e0dfc7d", "source_amount_minor": 1000, "target_amount_minor": 1084, "unrounded_target_minor": "1084.5"}	2026-12-25 19:44:45.518618+00	\N	0	\N
29471708-4a3e-4d9a-b47a-cb700763361a	10	PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	9703c182-8f75-4690-a13e-023e2d098cf4	ledgerline.payments	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "29471708-4a3e-4d9a-b47a-cb700763361a", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227885593604, "recorded_at": 1798227885617050, "aggregate_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "aggregate_type": "PAYMENT", "correlation_id": "6fc134ce-2ccc-4dae-96d5-566a5257c47b", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227885593604}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:45.593604+00	\N	0	\N
541b85c1-0e7b-431a-979b-31914a81bea3	11	PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	c35a2400-39ee-486c-8d49-fd0f31063a27	ledgerline.payments	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "541b85c1-0e7b-431a-979b-31914a81bea3", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227885593604, "recorded_at": 1798227885666995, "aggregate_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "aggregate_type": "PAYMENT", "correlation_id": "6fc134ce-2ccc-4dae-96d5-566a5257c47b", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZING", "attempt_id": {"string": "b058945a-a518-485a-912c-7c0e00c9d387"}, "payment_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227885593604}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:45.593604+00	\N	0	\N
5ae158fe-2ef6-495f-97aa-a5fc6815f3e7	12	PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	4db2ce85-c31e-48ed-8197-5f345276632c	ledgerline.payments	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CALLBACK_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5ae158fe-2ef6-495f-97aa-a5fc6815f3e7", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227885722255, "recorded_at": 1798227885755250, "aggregate_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "aggregate_type": "PAYMENT", "correlation_id": "acc149a9-8a55-4cf7-a6ab-1cb8225d1dd2", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "AUTHORIZED", "attempt_id": {"string": "b058945a-a518-485a-912c-7c0e00c9d387"}, "payment_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227885593604}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:45.722255+00	\N	0	\N
3fd16298-0a8c-4d86-9473-93bed64d55f3	13	PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	4	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	b1ca48e3-f29a-4cd9-9ffc-dc80116790de	ledgerline.payments	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "3fd16298-0a8c-4d86-9473-93bed64d55f3", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227885776575, "recorded_at": 1798227885791587, "aggregate_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "aggregate_type": "PAYMENT", "correlation_id": "acc149a9-8a55-4cf7-a6ab-1cb8225d1dd2", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "CAPTURING", "attempt_id": {"string": "5cc92c39-5b97-44ee-b023-f8c8b9f235a4"}, "payment_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227885593604}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:45.776575+00	\N	0	\N
75d1379d-eff5-4458-b941-4f33e945a1dd	14	LEDGER_TRANSACTION	03535823-d20c-4558-9168-ee6dfefc058d	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	03535823-d20c-4558-9168-ee6dfefc058d	ledgerline.ledger.transactions	03535823-d20c-4558-9168-ee6dfefc058d	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "3bc3a983-d867-40f4-a6af-8e8c70f5b55d", "direction": "DEBIT", "account_id": "cfd754e0-f9ab-4a61-81db-4c8181ce3091", "amount_minor": 10000, "account_version": 1}, {"currency": "USD", "entry_id": "8b4a1f42-835d-41a3-9bc9-9af7dfb4f277", "direction": "CREDIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 9680, "account_version": 1}, {"currency": "USD", "entry_id": "c19b69df-cfff-415a-8284-bed606152d16", "direction": "CREDIT", "account_id": "9d6b43a9-5ec1-49de-972c-a3199c10b77a", "amount_minor": 320, "account_version": 1}], "envelope": {"event_id": "75d1379d-eff5-4458-b941-4f33e945a1dd", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227885820394, "recorded_at": 1798227885836850, "aggregate_id": "03535823-d20c-4558-9168-ee6dfefc058d", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "acc149a9-8a55-4cf7-a6ab-1cb8225d1dd2", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 11, "description": {"string": "Capture of payment 2a9178cc-d840-4655-a56f-37c1c3c2b7fc"}, "effective_at": 1798227885820394, "transaction_id": "03535823-d20c-4558-9168-ee6dfefc058d", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:45.807443+00	\N	0	\N
57ae9244-e6cd-4cba-8dca-cb8b2d242f83	15	PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	ca55374d-e88c-4bf1-967a-75456f96ad74	ledgerline.payments	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "57ae9244-e6cd-4cba-8dca-cb8b2d242f83", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227885807443, "recorded_at": 1798227885846862, "aggregate_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "aggregate_type": "PAYMENT", "correlation_id": "acc149a9-8a55-4cf7-a6ab-1cb8225d1dd2", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 320}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "CAPTURED", "attempt_id": {"string": "5cc92c39-5b97-44ee-b023-f8c8b9f235a4"}, "payment_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "from_status": {"string": "CAPTURING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798227885593604}, "captured_amount_minor": {"long": 10000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:45.807443+00	\N	0	\N
a2cf3bc0-5210-421b-8324-683cc16e7151	16	PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	99020430-00eb-4f97-aaa4-fdbb800ab559	ledgerline.payments	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 3000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a2cf3bc0-5210-421b-8324-683cc16e7151", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "RefundStatusChanged", "occurred_at": 1798227885916814, "recorded_at": 1798227885935616, "aggregate_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "aggregate_type": "PAYMENT", "correlation_id": "4730d3ed-b198-4a7a-ab8a-bdc3b17900f0", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 320}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "refund_id": "026a7ed3-6731-4e8b-b30e-e2dc95637757", "attempt_id": {"string": "256d77b3-69a7-48ff-b7f7-babc006cde59"}, "payment_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 3000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798227885923214}, "external_reference": null, "payment_created_at": {"long": 1798227885593604}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:45.916814+00	\N	0	\N
b205550f-cfcd-4bd6-ba8b-843e3d6c0097	17	LEDGER_TRANSACTION	31a13313-91fb-467c-ab1b-00171a622583	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	31a13313-91fb-467c-ab1b-00171a622583	ledgerline.ledger.transactions	31a13313-91fb-467c-ab1b-00171a622583	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "d986d88e-cdb5-4241-9840-90e245f33d89", "direction": "DEBIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 3000, "account_version": 2}, {"currency": "USD", "entry_id": "71df6442-b4d7-4427-bf39-dc36da78fe21", "direction": "CREDIT", "account_id": "cfd754e0-f9ab-4a61-81db-4c8181ce3091", "amount_minor": 3000, "account_version": 2}], "envelope": {"event_id": "b205550f-cfcd-4bd6-ba8b-843e3d6c0097", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227885965645, "recorded_at": 1798227885985455, "aggregate_id": "31a13313-91fb-467c-ab1b-00171a622583", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "4730d3ed-b198-4a7a-ab8a-bdc3b17900f0", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 12, "description": {"string": "Refund 026a7ed3-6731-4e8b-b30e-e2dc95637757 of payment 2a9178cc-d840-4655-a56f-37c1c3c2b7fc"}, "effective_at": 1798227885965645, "transaction_id": "31a13313-91fb-467c-ab1b-00171a622583", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:45.95423+00	\N	0	\N
36298e6d-781c-457d-9018-6a847176244d	18	PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	b6da00d3-2f18-47ce-827c-3fcac4183c8c	ledgerline.payments	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 3000}, "currency": "USD", "envelope": {"event_id": "36298e6d-781c-457d-9018-6a847176244d", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "RefundStatusChanged", "occurred_at": 1798227885954230, "recorded_at": 1798227885996206, "aggregate_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "aggregate_type": "PAYMENT", "correlation_id": "4730d3ed-b198-4a7a-ab8a-bdc3b17900f0", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 320}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "refund_id": "026a7ed3-6731-4e8b-b30e-e2dc95637757", "attempt_id": {"string": "256d77b3-69a7-48ff-b7f7-babc006cde59"}, "payment_id": "2a9178cc-d840-4655-a56f-37c1c3c2b7fc", "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 3000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798227885923214}, "external_reference": null, "payment_created_at": {"long": 1798227885593604}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": {"string": "31a13313-91fb-467c-ab1b-00171a622583"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:45.95423+00	\N	0	\N
fad3fd43-6044-4620-a44d-465948f2abca	19	PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	bf9418fa-0566-4900-83b5-1d3acaf8e8db	ledgerline.payments	e6fadf75-4c27-41a2-a841-44dc76a94334	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "fad3fd43-6044-4620-a44d-465948f2abca", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886048119, "recorded_at": 1798227886056128, "aggregate_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "aggregate_type": "PAYMENT", "correlation_id": "b6c02aca-4aef-4054-abe4-9632755c92d2", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886048119}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:46.048119+00	\N	0	\N
99940fe7-a076-4f05-aa0f-62f8f4320778	20	PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	4d17b555-40d3-4094-a9b4-1b80c5af9573	ledgerline.payments	e6fadf75-4c27-41a2-a841-44dc76a94334	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "99940fe7-a076-4f05-aa0f-62f8f4320778", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886048119, "recorded_at": 1798227886067227, "aggregate_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "aggregate_type": "PAYMENT", "correlation_id": "b6c02aca-4aef-4054-abe4-9632755c92d2", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZING", "attempt_id": {"string": "8a809efa-0fd0-428b-ad4f-9c72924f0164"}, "payment_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886048119}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.048119+00	\N	0	\N
476bc5d9-1379-4ede-b656-a8b74319a3bb	21	PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	0b00d675-5c77-4bd7-aa66-099fd3bd0f40	ledgerline.payments	e6fadf75-4c27-41a2-a841-44dc76a94334	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "476bc5d9-1379-4ede-b656-a8b74319a3bb", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886076464, "recorded_at": 1798227886084017, "aggregate_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "aggregate_type": "PAYMENT", "correlation_id": "b6c02aca-4aef-4054-abe4-9632755c92d2", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZED", "attempt_id": {"string": "8a809efa-0fd0-428b-ad4f-9c72924f0164"}, "payment_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886048119}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.076464+00	\N	0	\N
320dcf61-2650-4b22-b601-c8197f4c6d71	22	PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	4	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	c05908d5-18b7-4b59-a3c5-7f0d7f52d454	ledgerline.payments	e6fadf75-4c27-41a2-a841-44dc76a94334	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "320dcf61-2650-4b22-b601-c8197f4c6d71", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886088880, "recorded_at": 1798227886097108, "aggregate_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "aggregate_type": "PAYMENT", "correlation_id": "b6c02aca-4aef-4054-abe4-9632755c92d2", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CAPTURING", "attempt_id": {"string": "97f14e9a-99d1-432b-ac83-0dbf4b091539"}, "payment_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886048119}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.08888+00	\N	0	\N
f5879034-c37d-442f-a67d-42468b39f127	23	LEDGER_TRANSACTION	2dc40868-a514-41ba-bbed-abba5769f6ed	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	2dc40868-a514-41ba-bbed-abba5769f6ed	ledgerline.ledger.transactions	2dc40868-a514-41ba-bbed-abba5769f6ed	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "543c1d2f-f87a-44f5-8c55-1d90ae919730", "direction": "DEBIT", "account_id": "cfd754e0-f9ab-4a61-81db-4c8181ce3091", "amount_minor": 2000, "account_version": 3}, {"currency": "USD", "entry_id": "837ee1c5-30ff-4407-8c63-a90ef67634a6", "direction": "CREDIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 1912, "account_version": 3}, {"currency": "USD", "entry_id": "6cc4e52b-e3f9-4c62-9082-da3144223c04", "direction": "CREDIT", "account_id": "9d6b43a9-5ec1-49de-972c-a3199c10b77a", "amount_minor": 88, "account_version": 2}], "envelope": {"event_id": "f5879034-c37d-442f-a67d-42468b39f127", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227886109751, "recorded_at": 1798227886116828, "aggregate_id": "2dc40868-a514-41ba-bbed-abba5769f6ed", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "b6c02aca-4aef-4054-abe4-9632755c92d2", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 13, "description": {"string": "Capture of payment e6fadf75-4c27-41a2-a841-44dc76a94334"}, "effective_at": 1798227886109751, "transaction_id": "2dc40868-a514-41ba-bbed-abba5769f6ed", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:46.104507+00	\N	0	\N
ff95bfc3-15da-4f03-906b-8c1ef464adbe	24	PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	6e3cef69-040d-4cc0-8362-dfca1591dc8d	ledgerline.payments	e6fadf75-4c27-41a2-a841-44dc76a94334	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ff95bfc3-15da-4f03-906b-8c1ef464adbe", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886104507, "recorded_at": 1798227886122845, "aggregate_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "aggregate_type": "PAYMENT", "correlation_id": "b6c02aca-4aef-4054-abe4-9632755c92d2", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 88}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CAPTURED", "attempt_id": {"string": "97f14e9a-99d1-432b-ac83-0dbf4b091539"}, "payment_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "from_status": {"string": "CAPTURING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886048119}, "captured_amount_minor": {"long": 2000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.104507+00	\N	0	\N
84febddc-1877-4484-ae71-e4aab6ab97fe	25	PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	8d9cf84f-bfb7-4773-96e5-4272bd6a9c73	ledgerline.payments	e6fadf75-4c27-41a2-a841-44dc76a94334	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 2000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "84febddc-1877-4484-ae71-e4aab6ab97fe", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "RefundStatusChanged", "occurred_at": 1798227886179325, "recorded_at": 1798227886189901, "aggregate_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "aggregate_type": "PAYMENT", "correlation_id": "275094db-77c6-4057-bd1e-2a13566d506a", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 88}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "refund_id": "513ef51b-09ec-41b7-bc7f-03f66b2cd624", "attempt_id": {"string": "d00622e4-71d8-46e1-bf40-4a3a814a6c72"}, "payment_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798227886181974}, "external_reference": null, "payment_created_at": {"long": 1798227886048119}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.179325+00	\N	0	\N
2abfb063-646f-4112-9a06-37759f30e817	26	LEDGER_TRANSACTION	6d291ee1-008d-4826-9318-daa306a7b585	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	6d291ee1-008d-4826-9318-daa306a7b585	ledgerline.ledger.transactions	6d291ee1-008d-4826-9318-daa306a7b585	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "f27d7759-309e-4505-ac28-9a9ac62abf79", "direction": "DEBIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 2000, "account_version": 4}, {"currency": "USD", "entry_id": "167b1c38-f745-4b7d-b014-307987a90636", "direction": "CREDIT", "account_id": "cfd754e0-f9ab-4a61-81db-4c8181ce3091", "amount_minor": 2000, "account_version": 4}], "envelope": {"event_id": "2abfb063-646f-4112-9a06-37759f30e817", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227886205405, "recorded_at": 1798227886213232, "aggregate_id": "6d291ee1-008d-4826-9318-daa306a7b585", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "275094db-77c6-4057-bd1e-2a13566d506a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 14, "description": {"string": "Refund 513ef51b-09ec-41b7-bc7f-03f66b2cd624 of payment e6fadf75-4c27-41a2-a841-44dc76a94334"}, "effective_at": 1798227886205405, "transaction_id": "6d291ee1-008d-4826-9318-daa306a7b585", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:46.198854+00	\N	0	\N
87ea03a4-2d3e-4340-a894-de3d396e4621	27	PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	b3407b42-e6b4-46e3-bce0-bb01dd8b2c2e	ledgerline.payments	e6fadf75-4c27-41a2-a841-44dc76a94334	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 2000}, "currency": "USD", "envelope": {"event_id": "87ea03a4-2d3e-4340-a894-de3d396e4621", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "RefundStatusChanged", "occurred_at": 1798227886198854, "recorded_at": 1798227886221752, "aggregate_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "aggregate_type": "PAYMENT", "correlation_id": "275094db-77c6-4057-bd1e-2a13566d506a", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 88}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "refund_id": "513ef51b-09ec-41b7-bc7f-03f66b2cd624", "attempt_id": {"string": "d00622e4-71d8-46e1-bf40-4a3a814a6c72"}, "payment_id": "e6fadf75-4c27-41a2-a841-44dc76a94334", "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "refund_status": "SUCCEEDED", "payment_status": "REFUNDED", "refund_created_at": {"long": 1798227886181974}, "external_reference": null, "payment_created_at": {"long": 1798227886048119}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": {"string": "6d291ee1-008d-4826-9318-daa306a7b585"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.198854+00	\N	0	\N
4e231c09-9c29-4c90-9454-f24f50197474	28	PAYMENT	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	51ad623c-c6cf-4454-a8e9-cd81e2023a6d	ledgerline.payments	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4e231c09-9c29-4c90-9454-f24f50197474", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886255462, "recorded_at": 1798227886261504, "aggregate_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "aggregate_type": "PAYMENT", "correlation_id": "d15403bd-ecad-403f-aaba-e332a51aace4", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227886255462}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:46.255462+00	\N	0	\N
a22b0b36-5623-4759-8993-7efb7c7f4607	29	PAYMENT	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	2c123dfc-88fa-46e8-9693-b92dc70c5244	ledgerline.payments	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a22b0b36-5623-4759-8993-7efb7c7f4607", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886255462, "recorded_at": 1798227886271136, "aggregate_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "aggregate_type": "PAYMENT", "correlation_id": "d15403bd-ecad-403f-aaba-e332a51aace4", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZING", "attempt_id": {"string": "b1d12250-bb2a-473c-af8b-fd2aeee88944"}, "payment_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227886255462}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.255462+00	\N	0	\N
e418b2dc-b2f7-4fc6-bd3d-9b202cd141a6	30	PAYMENT	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	3ee29736-b066-4998-ba36-dca4fb9c07ca	ledgerline.payments	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e418b2dc-b2f7-4fc6-bd3d-9b202cd141a6", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886280448, "recorded_at": 1798227886288470, "aggregate_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "aggregate_type": "PAYMENT", "correlation_id": "d15403bd-ecad-403f-aaba-e332a51aace4", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZED", "attempt_id": {"string": "b1d12250-bb2a-473c-af8b-fd2aeee88944"}, "payment_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227886255462}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.280448+00	\N	0	\N
92c3b1f8-7d00-4cde-b32e-b81e909fe287	31	PAYMENT	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	4	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	334d071b-c60d-47eb-ac47-030b48d87aaf	ledgerline.payments	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "92c3b1f8-7d00-4cde-b32e-b81e909fe287", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886335963, "recorded_at": 1798227886348003, "aggregate_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "aggregate_type": "PAYMENT", "correlation_id": "2424ab28-9b5a-4d28-9418-b23fb6115ad1", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CAPTURING", "attempt_id": {"string": "a7eb0abb-8c52-4de1-b2bb-effd07add3ba"}, "payment_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227886255462}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.335963+00	\N	0	\N
bef30225-4728-48ee-a09d-65c7907aef82	32	LEDGER_TRANSACTION	0e8282fa-5271-49b6-bb5a-e17399052a0d	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	0e8282fa-5271-49b6-bb5a-e17399052a0d	ledgerline.ledger.transactions	0e8282fa-5271-49b6-bb5a-e17399052a0d	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "5deae58b-dc7e-4254-9c1c-031268fea8f0", "direction": "DEBIT", "account_id": "cfd754e0-f9ab-4a61-81db-4c8181ce3091", "amount_minor": 3500, "account_version": 5}, {"currency": "USD", "entry_id": "8a5e6801-470c-4e51-af30-04d2b3cddb0f", "direction": "CREDIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 3368, "account_version": 5}, {"currency": "USD", "entry_id": "e9397cbd-3ba5-480e-aecc-58e3df81f14d", "direction": "CREDIT", "account_id": "9d6b43a9-5ec1-49de-972c-a3199c10b77a", "amount_minor": 132, "account_version": 3}], "envelope": {"event_id": "bef30225-4728-48ee-a09d-65c7907aef82", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227886364062, "recorded_at": 1798227886376533, "aggregate_id": "0e8282fa-5271-49b6-bb5a-e17399052a0d", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "2424ab28-9b5a-4d28-9418-b23fb6115ad1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 15, "description": {"string": "Capture of payment f7bffb1c-f10d-468a-b48c-ac9d7a69af78"}, "effective_at": 1798227886364062, "transaction_id": "0e8282fa-5271-49b6-bb5a-e17399052a0d", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:46.357867+00	\N	0	\N
76272674-a93c-4849-8faf-9d4af38ee972	33	PAYMENT	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	e02faa3a-f770-4434-8711-d2cce6480e06	ledgerline.payments	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "76272674-a93c-4849-8faf-9d4af38ee972", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886357867, "recorded_at": 1798227886384101, "aggregate_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "aggregate_type": "PAYMENT", "correlation_id": "2424ab28-9b5a-4d28-9418-b23fb6115ad1", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 132}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CAPTURED", "attempt_id": {"string": "a7eb0abb-8c52-4de1-b2bb-effd07add3ba"}, "payment_id": "f7bffb1c-f10d-468a-b48c-ac9d7a69af78", "from_status": {"string": "CAPTURING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798227886255462}, "captured_amount_minor": {"long": 3500}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.357867+00	\N	0	\N
cd0685d5-9387-4430-930c-273343bc275b	34	PAYMENT	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	25335787-1de9-4d6d-97d0-d1c612f7dfe8	ledgerline.payments	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "cd0685d5-9387-4430-930c-273343bc275b", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886428885, "recorded_at": 1798227886439459, "aggregate_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "aggregate_type": "PAYMENT", "correlation_id": "0749a3c6-58a2-4cf3-bc83-ce9ea7e6473b", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227886428885}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:46.428885+00	\N	0	\N
1d41c50c-0fab-4bf7-8f0c-b3b21720e5f5	35	PAYMENT	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	ebb9291b-53f9-4797-96a1-146064310637	ledgerline.payments	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "1d41c50c-0fab-4bf7-8f0c-b3b21720e5f5", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886428885, "recorded_at": 1798227886450089, "aggregate_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "aggregate_type": "PAYMENT", "correlation_id": "0749a3c6-58a2-4cf3-bc83-ce9ea7e6473b", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZING", "attempt_id": {"string": "ab0d2629-ee5d-40c7-95e1-fd499594491b"}, "payment_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227886428885}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.428885+00	\N	0	\N
cbc511d4-2d92-45ec-ba60-e39f02293aeb	36	PAYMENT	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	74acc431-b9c2-4519-a58d-d1655e179a06	ledgerline.payments	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "cbc511d4-2d92-45ec-ba60-e39f02293aeb", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886460873, "recorded_at": 1798227886469617, "aggregate_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "aggregate_type": "PAYMENT", "correlation_id": "0749a3c6-58a2-4cf3-bc83-ce9ea7e6473b", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZED", "attempt_id": {"string": "ab0d2629-ee5d-40c7-95e1-fd499594491b"}, "payment_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227886428885}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.460873+00	\N	0	\N
827fb3b7-23a4-4f83-88b9-89a2602e4baa	45	PAYMENT	3fb2dc57-b953-4e03-9f30-907279b9a6b8	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	7f2bd85f-f697-4a3d-8286-a125702e7e02	ledgerline.payments	3fb2dc57-b953-4e03-9f30-907279b9a6b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "827fb3b7-23a4-4f83-88b9-89a2602e4baa", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886703617, "recorded_at": 1798227886717315, "aggregate_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "aggregate_type": "PAYMENT", "correlation_id": "b59c9e86-b5bf-4a11-95f6-2a367b8571c7", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798227886703617}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:46.703617+00	\N	0	\N
f12229f0-b302-48d6-a4b5-ebc91292eeec	37	PAYMENT	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	4	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	420a65b8-91d8-4287-acd8-b90199113386	ledgerline.payments	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f12229f0-b302-48d6-a4b5-ebc91292eeec", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886513092, "recorded_at": 1798227886520692, "aggregate_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "aggregate_type": "PAYMENT", "correlation_id": "95a6303d-60ff-4f83-b520-9fb9e61eddb0", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CANCELING", "attempt_id": {"string": "92861717-6fc1-401a-966a-c27a96a2cf4a"}, "payment_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227886428885}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.513092+00	\N	0	\N
9c64a65e-13b9-4994-b48e-b24db163c0f9	38	PAYMENT	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	833a791c-69ed-4bfb-8eeb-14ae5d1e7167	ledgerline.payments	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "9c64a65e-13b9-4994-b48e-b24db163c0f9", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886529127, "recorded_at": 1798227886535171, "aggregate_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "aggregate_type": "PAYMENT", "correlation_id": "95a6303d-60ff-4f83-b520-9fb9e61eddb0", "schema_version": 1, "aggregate_version": 5}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CANCELED", "attempt_id": {"string": "92861717-6fc1-401a-966a-c27a96a2cf4a"}, "payment_id": "98983df5-c692-4ba5-b3bd-2fff3bbdc8f6", "from_status": {"string": "CANCELING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798227886428885}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.529127+00	\N	0	\N
2b7836bf-56dd-4fef-aeb3-fa9df54142ca	39	PAYMENT	236aba3f-972f-4042-bcee-533f34ca40a5	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	3241d062-8734-4a45-8034-2de4a2dc7c32	ledgerline.payments	236aba3f-972f-4042-bcee-533f34ca40a5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "2b7836bf-56dd-4fef-aeb3-fa9df54142ca", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886568002, "recorded_at": 1798227886574237, "aggregate_id": "236aba3f-972f-4042-bcee-533f34ca40a5", "aggregate_type": "PAYMENT", "correlation_id": "332cbae2-ddb5-406e-a1cb-c194c080a136", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "236aba3f-972f-4042-bcee-533f34ca40a5", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798227886568002}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:46.568002+00	\N	0	\N
b3e5c583-68ce-4be8-a3a1-ecd2437f519a	40	PAYMENT	236aba3f-972f-4042-bcee-533f34ca40a5	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	ceea6249-f9fd-438f-9cc4-156814eda968	ledgerline.payments	236aba3f-972f-4042-bcee-533f34ca40a5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b3e5c583-68ce-4be8-a3a1-ecd2437f519a", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886568002, "recorded_at": 1798227886582148, "aggregate_id": "236aba3f-972f-4042-bcee-533f34ca40a5", "aggregate_type": "PAYMENT", "correlation_id": "332cbae2-ddb5-406e-a1cb-c194c080a136", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZING", "attempt_id": {"string": "7dc0702b-f82d-4c8a-93ac-bb69293aeba7"}, "payment_id": "236aba3f-972f-4042-bcee-533f34ca40a5", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798227886568002}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.568002+00	\N	0	\N
3961c5d0-ea31-4014-99cc-358b24eb6609	41	PAYMENT	236aba3f-972f-4042-bcee-533f34ca40a5	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	de583fb0-4807-44e0-aa51-282f235a2b80	ledgerline.payments	236aba3f-972f-4042-bcee-533f34ca40a5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "3961c5d0-ea31-4014-99cc-358b24eb6609", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886589228, "recorded_at": 1798227886595285, "aggregate_id": "236aba3f-972f-4042-bcee-533f34ca40a5", "aggregate_type": "PAYMENT", "correlation_id": "332cbae2-ddb5-406e-a1cb-c194c080a136", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZED", "attempt_id": {"string": "7dc0702b-f82d-4c8a-93ac-bb69293aeba7"}, "payment_id": "236aba3f-972f-4042-bcee-533f34ca40a5", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798227886568002}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.589228+00	\N	0	\N
20f55f41-61b1-4022-b003-0b14087a1de1	42	PAYMENT	87c179fb-82b9-4b65-859f-d1f7130bfff5	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	4f3ea1f4-2e35-4612-950b-99d403045e3a	ledgerline.payments	87c179fb-82b9-4b65-859f-d1f7130bfff5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "20f55f41-61b1-4022-b003-0b14087a1de1", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886628086, "recorded_at": 1798227886633345, "aggregate_id": "87c179fb-82b9-4b65-859f-d1f7130bfff5", "aggregate_type": "PAYMENT", "correlation_id": "be5fce5a-a328-4a94-9cd9-072e0ddcd7ed", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "87c179fb-82b9-4b65-859f-d1f7130bfff5", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886628086}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:46.628086+00	\N	0	\N
c8bc5639-988f-44fd-b63d-7f9c25a1f349	43	PAYMENT	87c179fb-82b9-4b65-859f-d1f7130bfff5	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	4bc82529-1018-4401-a1c0-1018dc3cbccc	ledgerline.payments	87c179fb-82b9-4b65-859f-d1f7130bfff5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c8bc5639-988f-44fd-b63d-7f9c25a1f349", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886628086, "recorded_at": 1798227886642278, "aggregate_id": "87c179fb-82b9-4b65-859f-d1f7130bfff5", "aggregate_type": "PAYMENT", "correlation_id": "be5fce5a-a328-4a94-9cd9-072e0ddcd7ed", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZING", "attempt_id": {"string": "9eeb3a3a-ac11-46a5-bb89-bf4ed2b59993"}, "payment_id": "87c179fb-82b9-4b65-859f-d1f7130bfff5", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886628086}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.628086+00	\N	0	\N
bdf66e18-ef33-4e25-bb6d-eb96e9626855	44	PAYMENT	87c179fb-82b9-4b65-859f-d1f7130bfff5	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	c86844b0-9f55-4f7e-944a-ca7407f1e58a	ledgerline.payments	87c179fb-82b9-4b65-859f-d1f7130bfff5	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_DECLINED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "bdf66e18-ef33-4e25-bb6d-eb96e9626855", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886649999, "recorded_at": 1798227886655929, "aggregate_id": "87c179fb-82b9-4b65-859f-d1f7130bfff5", "aggregate_type": "PAYMENT", "correlation_id": "be5fce5a-a328-4a94-9cd9-072e0ddcd7ed", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "DECLINED", "attempt_id": {"string": "9eeb3a3a-ac11-46a5-bb89-bf4ed2b59993"}, "payment_id": "87c179fb-82b9-4b65-859f-d1f7130bfff5", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798227886628086}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-25 19:44:46.649999+00	\N	0	\N
452b6e66-abb8-4ea0-8e52-f9a9ae7e6eab	50	LEDGER_TRANSACTION	5ea52d3f-8c8f-4997-966f-b788c65e68dc	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	5ea52d3f-8c8f-4997-966f-b788c65e68dc	ledgerline.ledger.transactions	5ea52d3f-8c8f-4997-966f-b788c65e68dc	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "e45fdfc9-b3e9-4f02-a4a7-64a0daa17163", "direction": "DEBIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 1000, "account_version": 10}, {"currency": "USD", "entry_id": "d35b548a-279f-44fc-825e-16e74239157f", "direction": "CREDIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 1000, "account_version": 15}], "envelope": {"event_id": "452b6e66-abb8-4ea0-8e52-f9a9ae7e6eab", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227886943932, "recorded_at": 1798227886957054, "aggregate_id": "5ea52d3f-8c8f-4997-966f-b788c65e68dc", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "98638759-ee6d-42ab-966d-7b1328149ac2", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 19, "description": {"string": "Refund 79d39c90-5748-4316-859f-8b598573cedc of payment 3fb2dc57-b953-4e03-9f30-907279b9a6b8"}, "effective_at": 1798227886943932, "transaction_id": "5ea52d3f-8c8f-4997-966f-b788c65e68dc", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:46.932986+00	\N	0	\N
cf187061-6523-4121-b8d9-b564770889dd	51	PAYMENT	3fb2dc57-b953-4e03-9f30-907279b9a6b8	4	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	f7648454-1d1c-45dd-83f5-d9a998da9265	ledgerline.payments	3fb2dc57-b953-4e03-9f30-907279b9a6b8	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "WALLET_REFUND_SUCCEEDED", "method": "WALLET", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 1000}, "currency": "USD", "envelope": {"event_id": "cf187061-6523-4121-b8d9-b564770889dd", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "RefundStatusChanged", "occurred_at": 1798227886932986, "recorded_at": 1798227886969361, "aggregate_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "aggregate_type": "PAYMENT", "correlation_id": "98638759-ee6d-42ab-966d-7b1328149ac2", "schema_version": 1, "aggregate_version": 4}, "fee_minor": {"long": 146}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "refund_id": "79d39c90-5748-4316-859f-8b598573cedc", "attempt_id": null, "payment_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 1000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798227886936365}, "external_reference": null, "payment_created_at": {"long": 1798227886703617}, "from_payment_status": "CAPTURED", "payment_amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "refund_transaction_id": {"string": "5ea52d3f-8c8f-4997-966f-b788c65e68dc"}, "processor_integration_code": null}	2026-12-25 19:44:46.932986+00	\N	0	\N
52e933f2-d43d-4cb9-8211-8707ac7d7ebe	46	PAYMENT	3fb2dc57-b953-4e03-9f30-907279b9a6b8	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	de1e157d-2c4b-4b11-a587-bee6d64c7187	ledgerline.payments	3fb2dc57-b953-4e03-9f30-907279b9a6b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "52e933f2-d43d-4cb9-8211-8707ac7d7ebe", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886703617, "recorded_at": 1798227886764986, "aggregate_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "aggregate_type": "PAYMENT", "correlation_id": "b59c9e86-b5bf-4a11-95f6-2a367b8571c7", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798227886703617}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:46.703617+00	\N	0	\N
ea88ec17-3469-4fc9-9a87-e18675694854	47	LEDGER_TRANSACTION	0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9	ledgerline.ledger.transactions	0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "13028c3f-4d71-4787-86e7-faecdf622105", "direction": "DEBIT", "account_id": "9f1c4986-7c68-4e2a-8a50-f179f32fb893", "amount_minor": 4000, "account_version": 14}, {"currency": "USD", "entry_id": "268632f3-6981-423d-95ad-cea90ee1e535", "direction": "CREDIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 4000, "account_version": 8}], "envelope": {"event_id": "ea88ec17-3469-4fc9-9a87-e18675694854", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227886792759, "recorded_at": 1798227886821059, "aggregate_id": "0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "b59c9e86-b5bf-4a11-95f6-2a367b8571c7", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 17, "description": {"string": "Capture of hold d1358a5a-ac48-4458-8192-11e8deceed08"}, "effective_at": 1798227886792759, "transaction_id": "0b1ddb1e-d1ab-4243-bc59-17fc6c169dc9", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:46.775816+00	\N	0	\N
161537ed-132a-4a1c-833b-7d9adff9c916	48	LEDGER_TRANSACTION	6f5c7118-ba7b-425e-8c99-28d5d38ff435	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ledger_transactions	6f5c7118-ba7b-425e-8c99-28d5d38ff435	ledgerline.ledger.transactions	6f5c7118-ba7b-425e-8c99-28d5d38ff435	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "eece021a-7679-4951-bede-30f1b7f3f44d", "direction": "DEBIT", "account_id": "48d6ef11-76e0-4ea2-aec6-7c3964ff1c80", "amount_minor": 146, "account_version": 9}, {"currency": "USD", "entry_id": "f5fa4fdc-6b47-442e-9eb3-dfeb1d58543e", "direction": "CREDIT", "account_id": "9d6b43a9-5ec1-49de-972c-a3199c10b77a", "amount_minor": 146, "account_version": 4}], "envelope": {"event_id": "161537ed-132a-4a1c-833b-7d9adff9c916", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "LedgerTransactionPosted", "occurred_at": 1798227886781315, "recorded_at": 1798227886854051, "aggregate_id": "6f5c7118-ba7b-425e-8c99-28d5d38ff435", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "b59c9e86-b5bf-4a11-95f6-2a367b8571c7", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "created_by": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "booking_seq": 18, "description": {"string": "Fee of hold capture d1358a5a-ac48-4458-8192-11e8deceed08"}, "effective_at": 1798227886781315, "transaction_id": "6f5c7118-ba7b-425e-8c99-28d5d38ff435", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-25 19:44:46.775816+00	\N	0	\N
5a32143b-cbb8-4eb0-bee6-2e7fef3adae7	49	PAYMENT	3fb2dc57-b953-4e03-9f30-907279b9a6b8	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	773721b3-068a-406e-b539-3b9cf204c797	ledgerline.payments	3fb2dc57-b953-4e03-9f30-907279b9a6b8	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_CAPTURED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5a32143b-cbb8-4eb0-bee6-2e7fef3adae7", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227886775816, "recorded_at": 1798227886864937, "aggregate_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "aggregate_type": "PAYMENT", "correlation_id": "b59c9e86-b5bf-4a11-95f6-2a367b8571c7", "schema_version": 1, "aggregate_version": 3}, "fee_minor": {"long": 146}, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CAPTURED", "attempt_id": null, "payment_id": "3fb2dc57-b953-4e03-9f30-907279b9a6b8", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798227886703617}, "captured_amount_minor": {"long": 4000}, "processor_integration_code": null}	2026-12-25 19:44:46.775816+00	\N	0	\N
b859e63a-95f3-4de5-bd9a-df234f99078c	52	PAYMENT	53b964cf-0daf-4592-b9b4-bfe500861d95	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	37b51193-c109-4398-b2db-dbd4914bf904	ledgerline.payments	53b964cf-0daf-4592-b9b4-bfe500861d95	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b859e63a-95f3-4de5-bd9a-df234f99078c", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227887021893, "recorded_at": 1798227887034372, "aggregate_id": "53b964cf-0daf-4592-b9b4-bfe500861d95", "aggregate_type": "PAYMENT", "correlation_id": "c142e709-a717-40f7-be43-46d3ecc745ab", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "53b964cf-0daf-4592-b9b4-bfe500861d95", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798227887021893}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:47.021893+00	\N	0	\N
a83bc60b-395d-40b5-bd0a-e6c1ac31a283	53	PAYMENT	53b964cf-0daf-4592-b9b4-bfe500861d95	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	794379da-d2de-4d08-935f-b51c8de80868	ledgerline.payments	53b964cf-0daf-4592-b9b4-bfe500861d95	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a83bc60b-395d-40b5-bd0a-e6c1ac31a283", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227887021893, "recorded_at": 1798227887061732, "aggregate_id": "53b964cf-0daf-4592-b9b4-bfe500861d95", "aggregate_type": "PAYMENT", "correlation_id": "c142e709-a717-40f7-be43-46d3ecc745ab", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "53b964cf-0daf-4592-b9b4-bfe500861d95", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798227887021893}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:47.021893+00	\N	0	\N
4fd1f0f9-0372-488c-9f33-4f75962921fb	54	PAYMENT	ee252f2b-4d46-49fc-9010-655fda85d4f7	1	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	20567a74-5af0-4cb8-9295-51d9f27047de	ledgerline.payments	ee252f2b-4d46-49fc-9010-655fda85d4f7	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4fd1f0f9-0372-488c-9f33-4f75962921fb", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227887096372, "recorded_at": 1798227887103221, "aggregate_id": "ee252f2b-4d46-49fc-9010-655fda85d4f7", "aggregate_type": "PAYMENT", "correlation_id": "59fb20be-0044-4f15-a04b-cdd65cd7ac59", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CREATED", "attempt_id": null, "payment_id": "ee252f2b-4d46-49fc-9010-655fda85d4f7", "from_status": null, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798227887096372}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:47.096372+00	\N	0	\N
a3fe4d72-24b2-4a44-b397-211fe00eab3a	55	PAYMENT	ee252f2b-4d46-49fc-9010-655fda85d4f7	2	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	d968c0f1-e5c5-45db-8b85-7511fecc0bb0	ledgerline.payments	ee252f2b-4d46-49fc-9010-655fda85d4f7	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a3fe4d72-24b2-4a44-b397-211fe00eab3a", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227887096372, "recorded_at": 1798227887120668, "aggregate_id": "ee252f2b-4d46-49fc-9010-655fda85d4f7", "aggregate_type": "PAYMENT", "correlation_id": "59fb20be-0044-4f15-a04b-cdd65cd7ac59", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "ee252f2b-4d46-49fc-9010-655fda85d4f7", "from_status": {"string": "CREATED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798227887096372}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:47.096372+00	\N	0	\N
a9ad05a7-7768-4e97-93f2-27b20d1d39c9	56	PAYMENT	ee252f2b-4d46-49fc-9010-655fda85d4f7	3	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	payment_events	e2fcc8ee-9732-47a3-bcb0-f6c0b484822b	ledgerline.payments	ee252f2b-4d46-49fc-9010-655fda85d4f7	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_RELEASED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a9ad05a7-7768-4e97-93f2-27b20d1d39c9", "producer": "ledger-service", "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "event_type": "PaymentStatusChanged", "occurred_at": 1798227887153780, "recorded_at": 1798227887165018, "aggregate_id": "ee252f2b-4d46-49fc-9010-655fda85d4f7", "aggregate_type": "PAYMENT", "correlation_id": "4a900366-e9aa-4005-b2df-cd3af03e87fb", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2", "principal": "66b5d34b-23a2-419d-b7cb-49fc9ad918a6", "to_status": "CANCELED", "attempt_id": null, "payment_id": "ee252f2b-4d46-49fc-9010-655fda85d4f7", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "9966abaa-465e-4138-bf9a-dfcf75b90494", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798227887096372}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-25 19:44:47.15378+00	\N	0	\N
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
b058945a-a518-485a-912c-7c0e00c9d387	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	126bb2c3-d5e6-4600-966c-3a343a3c335a	AUTHORIZE	SEND	pay_2a9178cc-d840-4655-a56f-37c1c3c2b7fc_authorize_1	1	10000	2026-12-25 19:44:45.660111+00	2026-12-25 19:44:45.740631+00	SUCCEEDED	\N	CALLBACK	0	2026-12-25 19:44:45.593604+00	\N
5cc92c39-5b97-44ee-b023-f8c8b9f235a4	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	126bb2c3-d5e6-4600-966c-3a343a3c335a	CAPTURE	SEND	pay_2a9178cc-d840-4655-a56f-37c1c3c2b7fc_capture_1	2	10000	2026-12-25 19:44:45.786043+00	2026-12-25 19:44:45.811121+00	SUCCEEDED	200	\N	3	2026-12-25 19:44:45.776575+00	\N
256d77b3-69a7-48ff-b7f7-babc006cde59	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	126bb2c3-d5e6-4600-966c-3a343a3c335a	REFUND	SEND	pay_2a9178cc-d840-4655-a56f-37c1c3c2b7fc_refund_026a7ed3-6731-4e8b-b30e-e2dc95637757_1	3	3000	2026-12-25 19:44:45.923214+00	2026-12-25 19:44:45.959567+00	SUCCEEDED	200	\N	2	2026-12-25 19:44:45.916814+00	026a7ed3-6731-4e8b-b30e-e2dc95637757
8a809efa-0fd0-428b-ad4f-9c72924f0164	e6fadf75-4c27-41a2-a841-44dc76a94334	126bb2c3-d5e6-4600-966c-3a343a3c335a	AUTHORIZE	SEND	pay_e6fadf75-4c27-41a2-a841-44dc76a94334_authorize_1	1	2000	2026-12-25 19:44:46.063483+00	2026-12-25 19:44:46.07865+00	SUCCEEDED	200	\N	2	2026-12-25 19:44:46.048119+00	\N
97f14e9a-99d1-432b-ac83-0dbf4b091539	e6fadf75-4c27-41a2-a841-44dc76a94334	126bb2c3-d5e6-4600-966c-3a343a3c335a	CAPTURE	SEND	pay_e6fadf75-4c27-41a2-a841-44dc76a94334_capture_1	2	2000	2026-12-25 19:44:46.094478+00	2026-12-25 19:44:46.105961+00	SUCCEEDED	200	\N	1	2026-12-25 19:44:46.08888+00	\N
d00622e4-71d8-46e1-bf40-4a3a814a6c72	e6fadf75-4c27-41a2-a841-44dc76a94334	126bb2c3-d5e6-4600-966c-3a343a3c335a	REFUND	SEND	pay_e6fadf75-4c27-41a2-a841-44dc76a94334_refund_513ef51b-09ec-41b7-bc7f-03f66b2cd624_1	3	2000	2026-12-25 19:44:46.181974+00	2026-12-25 19:44:46.201995+00	SUCCEEDED	200	\N	2	2026-12-25 19:44:46.179325+00	513ef51b-09ec-41b7-bc7f-03f66b2cd624
b1d12250-bb2a-473c-af8b-fd2aeee88944	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	126bb2c3-d5e6-4600-966c-3a343a3c335a	AUTHORIZE	SEND	pay_f7bffb1c-f10d-468a-b48c-ac9d7a69af78_authorize_1	1	5000	2026-12-25 19:44:46.267948+00	2026-12-25 19:44:46.282133+00	SUCCEEDED	200	\N	2	2026-12-25 19:44:46.255462+00	\N
a7eb0abb-8c52-4de1-b2bb-effd07add3ba	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	126bb2c3-d5e6-4600-966c-3a343a3c335a	CAPTURE	SEND	pay_f7bffb1c-f10d-468a-b48c-ac9d7a69af78_capture_1	2	3500	2026-12-25 19:44:46.344286+00	2026-12-25 19:44:46.359346+00	SUCCEEDED	200	\N	1	2026-12-25 19:44:46.335963+00	\N
ab0d2629-ee5d-40c7-95e1-fd499594491b	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	126bb2c3-d5e6-4600-966c-3a343a3c335a	AUTHORIZE	SEND	pay_98983df5-c692-4ba5-b3bd-2fff3bbdc8f6_authorize_1	1	1500	2026-12-25 19:44:46.446857+00	2026-12-25 19:44:46.463173+00	SUCCEEDED	200	\N	2	2026-12-25 19:44:46.428885+00	\N
92861717-6fc1-401a-966a-c27a96a2cf4a	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	126bb2c3-d5e6-4600-966c-3a343a3c335a	CANCEL	SEND	pay_98983df5-c692-4ba5-b3bd-2fff3bbdc8f6_cancel_1	2	\N	2026-12-25 19:44:46.51796+00	2026-12-25 19:44:46.530248+00	SUCCEEDED	200	\N	1	2026-12-25 19:44:46.513092+00	\N
7dc0702b-f82d-4c8a-93ac-bb69293aeba7	236aba3f-972f-4042-bcee-533f34ca40a5	126bb2c3-d5e6-4600-966c-3a343a3c335a	AUTHORIZE	SEND	pay_236aba3f-972f-4042-bcee-533f34ca40a5_authorize_1	1	6000	2026-12-25 19:44:46.579492+00	2026-12-25 19:44:46.590589+00	SUCCEEDED	200	\N	1	2026-12-25 19:44:46.568002+00	\N
9eeb3a3a-ac11-46a5-bb89-bf4ed2b59993	87c179fb-82b9-4b65-859f-d1f7130bfff5	126bb2c3-d5e6-4600-966c-3a343a3c335a	AUTHORIZE	SEND	pay_87c179fb-82b9-4b65-859f-d1f7130bfff5_authorize_1	1	2000	2026-12-25 19:44:46.639617+00	2026-12-25 19:44:46.651259+00	DECLINED	200	\N	2	2026-12-25 19:44:46.628086+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
9703c182-8f75-4690-a13e-023e2d098cf4	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.593604+00
c35a2400-39ee-486c-8d49-fd0f31063a27	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	b058945a-a518-485a-912c-7c0e00c9d387	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.593604+00
4db2ce85-c31e-48ed-8197-5f345276632c	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	b058945a-a518-485a-912c-7c0e00c9d387	00000000-0000-0000-0000-000000000000	2026-12-25 19:44:45.722255+00
b1ca48e3-f29a-4cd9-9ffc-dc80116790de	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	5cc92c39-5b97-44ee-b023-f8c8b9f235a4	00000000-0000-0000-0000-000000000000	2026-12-25 19:44:45.776575+00
ca55374d-e88c-4bf1-967a-75456f96ad74	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	5cc92c39-5b97-44ee-b023-f8c8b9f235a4	00000000-0000-0000-0000-000000000000	2026-12-25 19:44:45.807443+00
99020430-00eb-4f97-aaa4-fdbb800ab559	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	6	CAPTURED	CAPTURED	REFUND_SENT	256d77b3-69a7-48ff-b7f7-babc006cde59	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.916814+00
b6da00d3-2f18-47ce-827c-3fcac4183c8c	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	256d77b3-69a7-48ff-b7f7-babc006cde59	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.95423+00
bf9418fa-0566-4900-83b5-1d3acaf8e8db	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.048119+00
4d17b555-40d3-4094-a9b4-1b80c5af9573	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	8a809efa-0fd0-428b-ad4f-9c72924f0164	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.048119+00
0b00d675-5c77-4bd7-aa66-099fd3bd0f40	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	8a809efa-0fd0-428b-ad4f-9c72924f0164	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.076464+00
c05908d5-18b7-4b59-a3c5-7f0d7f52d454	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	97f14e9a-99d1-432b-ac83-0dbf4b091539	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.08888+00
6e3cef69-040d-4cc0-8362-dfca1591dc8d	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	97f14e9a-99d1-432b-ac83-0dbf4b091539	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.104507+00
8d9cf84f-bfb7-4773-96e5-4272bd6a9c73	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	6	CAPTURED	CAPTURED	REFUND_SENT	d00622e4-71d8-46e1-bf40-4a3a814a6c72	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.179325+00
b3407b42-e6b4-46e3-bce0-bb01dd8b2c2e	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	d00622e4-71d8-46e1-bf40-4a3a814a6c72	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.198854+00
51ad623c-c6cf-4454-a8e9-cd81e2023a6d	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.255462+00
2c123dfc-88fa-46e8-9693-b92dc70c5244	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	b1d12250-bb2a-473c-af8b-fd2aeee88944	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.255462+00
3ee29736-b066-4998-ba36-dca4fb9c07ca	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	b1d12250-bb2a-473c-af8b-fd2aeee88944	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.280448+00
334d071b-c60d-47eb-ac47-030b48d87aaf	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	a7eb0abb-8c52-4de1-b2bb-effd07add3ba	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.335963+00
e02faa3a-f770-4434-8711-d2cce6480e06	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	a7eb0abb-8c52-4de1-b2bb-effd07add3ba	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.357867+00
25335787-1de9-4d6d-97d0-d1c612f7dfe8	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.428885+00
ebb9291b-53f9-4797-96a1-146064310637	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	ab0d2629-ee5d-40c7-95e1-fd499594491b	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.428885+00
74acc431-b9c2-4519-a58d-d1655e179a06	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	ab0d2629-ee5d-40c7-95e1-fd499594491b	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.460873+00
420a65b8-91d8-4287-acd8-b90199113386	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	4	AUTHORIZED	CANCELING	CANCEL_SENT	92861717-6fc1-401a-966a-c27a96a2cf4a	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.513092+00
833a791c-69ed-4bfb-8eeb-14ae5d1e7167	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	92861717-6fc1-401a-966a-c27a96a2cf4a	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.529127+00
3241d062-8734-4a45-8034-2de4a2dc7c32	236aba3f-972f-4042-bcee-533f34ca40a5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.568002+00
ceea6249-f9fd-438f-9cc4-156814eda968	236aba3f-972f-4042-bcee-533f34ca40a5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	7dc0702b-f82d-4c8a-93ac-bb69293aeba7	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.568002+00
de583fb0-4807-44e0-aa51-282f235a2b80	236aba3f-972f-4042-bcee-533f34ca40a5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	7dc0702b-f82d-4c8a-93ac-bb69293aeba7	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.589228+00
4f3ea1f4-2e35-4612-950b-99d403045e3a	87c179fb-82b9-4b65-859f-d1f7130bfff5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.628086+00
4bc82529-1018-4401-a1c0-1018dc3cbccc	87c179fb-82b9-4b65-859f-d1f7130bfff5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	9eeb3a3a-ac11-46a5-bb89-bf4ed2b59993	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.628086+00
c86844b0-9f55-4f7e-944a-ca7407f1e58a	87c179fb-82b9-4b65-859f-d1f7130bfff5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	9eeb3a3a-ac11-46a5-bb89-bf4ed2b59993	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.649999+00
7f2bd85f-f697-4a3d-8286-a125702e7e02	3fb2dc57-b953-4e03-9f30-907279b9a6b8	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.703617+00
de1e157d-2c4b-4b11-a587-bee6d64c7187	3fb2dc57-b953-4e03-9f30-907279b9a6b8	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.703617+00
773721b3-068a-406e-b539-3b9cf204c797	3fb2dc57-b953-4e03-9f30-907279b9a6b8	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.775816+00
f7648454-1d1c-45dd-83f5-d9a998da9265	3fb2dc57-b953-4e03-9f30-907279b9a6b8	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.932986+00
37b51193-c109-4398-b2db-dbd4914bf904	53b964cf-0daf-4592-b9b4-bfe500861d95	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.021893+00
794379da-d2de-4d08-935f-b51c8de80868	53b964cf-0daf-4592-b9b4-bfe500861d95	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.021893+00
20567a74-5af0-4cb8-9295-51d9f27047de	ee252f2b-4d46-49fc-9010-655fda85d4f7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1	\N	CREATED	CREATED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.096372+00
d968c0f1-e5c5-45db-8b85-7511fecc0bb0	ee252f2b-4d46-49fc-9010-655fda85d4f7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.096372+00
e2fcc8ee-9732-47a3-bcb0-f6c0b484822b	ee252f2b-4d46-49fc-9010-655fda85d4f7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.15378+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	e0400f51-512a-4bf0-8ea9-211b73cdf073	CREATE_PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	\\x8d10266b811d573e244cbed23ee278f5a5c20eac9c02aeba858fd9801a9f1f77	2026-12-25 19:44:45.593604+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	d02dc5fd-7213-423a-996b-5672215d60b8	REFUND_PAYMENT	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	\\x20ba6f9ac3c1fe9fbee3cadf027d9fd013c4228274523c2879396443811faa8e	2026-12-25 19:44:45.916814+00	026a7ed3-6731-4e8b-b30e-e2dc95637757
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	f8c8c4dc-69c6-40b6-81c6-26c72de6b499	CREATE_PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	\\x6bce189c6d817cadfcc4ddb5bba94ee207e7967ad8cf3725b738ecbeccfb0382	2026-12-25 19:44:46.048119+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	225635c8-d9b5-465b-a8e8-2dd37b18c828	REFUND_PAYMENT	e6fadf75-4c27-41a2-a841-44dc76a94334	\\x86dc54698c303f03aafbcbc18bd0aa5c4d4ff46a1e81f71d888733549d862117	2026-12-25 19:44:46.179325+00	513ef51b-09ec-41b7-bc7f-03f66b2cd624
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	a238c4c4-fb8a-4ec2-a3e7-4025918e2b58	CREATE_PAYMENT	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	\\xd41f990901935abdc5b4fb41844a0f670906d0556ffa272f69177a227d129ef6	2026-12-25 19:44:46.255462+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	188ee693-669d-498a-bcb1-cd153d27c5b1	CAPTURE_PAYMENT	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	\\x30330ee5ddebba548d3fcf10322d3fbd98169fd1d5fa5707ec7ec311d3beb372	2026-12-25 19:44:46.335963+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	94084c21-2067-48f7-a8c7-56f699803088	CREATE_PAYMENT	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	\\x1ade3780aa07879ee6eafcae3cda886c4750d64769332f3eaa389405af75411a	2026-12-25 19:44:46.428885+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	3846b035-a4b5-4006-964b-0e8a59828b5c	CANCEL_PAYMENT	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	\\x5bd1daaab36889a8a0bad83e0504b218ede38d2b56aa66d314e02157ecdcb6e0	2026-12-25 19:44:46.513092+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	c5e75e2a-f71f-41dc-aef9-5da98b0f4874	CREATE_PAYMENT	236aba3f-972f-4042-bcee-533f34ca40a5	\\x99cb7ada7d485227a70eb285fea0ca268b958d1c79c4f81b646e593372edef4d	2026-12-25 19:44:46.568002+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	16274970-2907-4fd9-b631-19c8dbb5e6d5	CREATE_PAYMENT	87c179fb-82b9-4b65-859f-d1f7130bfff5	\\xecf93e464d29322e014dbc0d0016bad5b4984f5c2e9b63e4a388fd7c4e4c930b	2026-12-25 19:44:46.628086+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	7cc0be8f-c939-4dea-9eaf-41390d0bef3f	CREATE_PAYMENT	3fb2dc57-b953-4e03-9f30-907279b9a6b8	\\x326c5112ccce52d5a1928b1b24f0212f8edb428ecbc852f45e7f040e7c78fb99	2026-12-25 19:44:46.703617+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	1f59a04f-985e-4238-9ec5-70f656906c4c	REFUND_PAYMENT	3fb2dc57-b953-4e03-9f30-907279b9a6b8	\\x812221a5f5a1e03e46edc78ec86a80003f4198ea4644aa95018c4a7e84dec442	2026-12-25 19:44:46.932986+00	79d39c90-5748-4316-859f-8b598573cedc
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	9ba51537-08fb-40b0-858a-30cba6f3f989	CREATE_PAYMENT	53b964cf-0daf-4592-b9b4-bfe500861d95	\\xa91f44d5511e71b20fc0959b0f3fbedc733443423ecad5bb4d6d8da6038ed0b7	2026-12-25 19:44:47.021893+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	ed34bbb6-7071-406c-b47f-5da3bc4eea65	CREATE_PAYMENT	ee252f2b-4d46-49fc-9010-655fda85d4f7	\\xb0ebf68d08b30e2a7ff8e90f03874a3b3009e1dd3235687de15192c31509a434	2026-12-25 19:44:47.096372+00	\N
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	e4972214-e77a-4287-ad14-a261899dc70d	CANCEL_PAYMENT	ee252f2b-4d46-49fc-9010-655fda85d4f7	\\x18bec838f319024d30e4f25b278cf8d00d406c3b4ac66673eecabfa23af7e079	2026-12-25 19:44:47.15378+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	126bb2c3-d5e6-4600-966c-3a343a3c335a	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	9d6b43a9-5ec1-49de-972c-a3199c10b77a	03535823-d20c-4558-9168-ee6dfefc058d	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.593604+00	2026-12-25 19:44:45.95423+00	5	\N	2027-01-01 19:44:45.660111+00
e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	126bb2c3-d5e6-4600-966c-3a343a3c335a	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	9d6b43a9-5ec1-49de-972c-a3199c10b77a	2dc40868-a514-41ba-bbed-abba5769f6ed	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.048119+00	2026-12-25 19:44:46.198854+00	5	\N	2027-01-01 19:44:46.063483+00
f7bffb1c-f10d-468a-b48c-ac9d7a69af78	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	126bb2c3-d5e6-4600-966c-3a343a3c335a	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	9d6b43a9-5ec1-49de-972c-a3199c10b77a	0e8282fa-5271-49b6-bb5a-e17399052a0d	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.255462+00	2026-12-25 19:44:46.357867+00	4	\N	2027-01-01 19:44:46.267948+00
98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	126bb2c3-d5e6-4600-966c-3a343a3c335a	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.428885+00	2026-12-25 19:44:46.529127+00	4	\N	2027-01-01 19:44:46.446857+00
236aba3f-972f-4042-bcee-533f34ca40a5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	126bb2c3-d5e6-4600-966c-3a343a3c335a	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.568002+00	2026-12-25 19:44:46.589228+00	2	\N	2027-01-01 19:44:46.579492+00
87c179fb-82b9-4b65-859f-d1f7130bfff5	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	126bb2c3-d5e6-4600-966c-3a343a3c335a	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.628086+00	2026-12-25 19:44:46.649999+00	2	\N	\N
3fb2dc57-b953-4e03-9f30-907279b9a6b8	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	WALLET	4000	USD	AUTOMATIC	\N	9f1c4986-7c68-4e2a-8a50-f179f32fb893	d1358a5a-ac48-4458-8192-11e8deceed08	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	9d6b43a9-5ec1-49de-972c-a3199c10b77a	\N	6f5c7118-ba7b-425e-8c99-28d5d38ff435	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.703617+00	2026-12-25 19:44:46.932986+00	3	\N	2027-01-01 19:44:46.722572+00
53b964cf-0daf-4592-b9b4-bfe500861d95	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	WALLET	800	USD	MANUAL	\N	9f1c4986-7c68-4e2a-8a50-f179f32fb893	135016c8-b9a4-4899-97f7-4580e12e9dcd	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.021893+00	2026-12-25 19:44:47.021893+00	1	\N	2027-01-01 19:44:47.039679+00
ee252f2b-4d46-49fc-9010-655fda85d4f7	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	WALLET	600	USD	MANUAL	\N	9f1c4986-7c68-4e2a-8a50-f179f32fb893	3086e267-af17-41c7-afc6-8d556dae8a13	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:47.096372+00	2026-12-25 19:44:47.15378+00	2	\N	2027-01-01 19:44:47.105256+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
026a7ed3-6731-4e8b-b30e-e2dc95637757	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	3000	customer request	SUCCEEDED	31a13313-91fb-467c-ab1b-00171a622583	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:45.923214+00	2026-12-25 19:44:45.987614+00	2026-12-25 19:44:45.95423+00
513ef51b-09ec-41b7-bc7f-03f66b2cd624	e6fadf75-4c27-41a2-a841-44dc76a94334	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	2000	customer request	SUCCEEDED	6d291ee1-008d-4826-9318-daa306a7b585	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.181974+00	2026-12-25 19:44:46.215833+00	2026-12-25 19:44:46.198854+00
79d39c90-5748-4316-859f-8b598573cedc	3fb2dc57-b953-4e03-9f30-907279b9a6b8	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	1000	customer request	SUCCEEDED	5ea52d3f-8c8f-4997-966f-b788c65e68dc	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:46.936365+00	2026-12-25 19:44:46.960286+00	2026-12-25 19:44:46.932986+00
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	48d6ef11-76e0-4ea2-aec6-7c3964ff1c80	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	6deb86a5-9fe5-40bd-9659-2a70edf20685	USD	2500	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	79f93187-4b45-45b2-ba08-1fab4d2977c9	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	8edaf429-869f-452e-8b30-21bdee0fc4da	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	9d6b43a9-5ec1-49de-972c-a3199c10b77a	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	9f1c4986-7c68-4e2a-8a50-f179f32fb893	USD	0	2500
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	a6e37031-500a-4a03-acf1-a7563c573320	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	b7465f98-4e4a-49bc-9f26-0fe909fb54da	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	cfd754e0-f9ab-4a61-81db-4c8181ce3091	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	d1ad36de-cb76-4def-8d81-93f5a67eb8d3	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	d2e2464c-4dcd-4265-a538-849ecc920d8c	USD	0	0
f075f548-ce99-44fe-9dcc-8d8090a7cfd8	d409b0b8-e1d7-4988-b57f-07998282c0bd	USD	0	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note, integration_id) FROM stdin;
44b0aa1e-6c2d-494c-8f6c-977a77bca755	SIM-A	evt_9888dfdbee754a5f953ba5b5d06da35f	2026-12-25 19:44:45.722255+00	t	{"eventId":"evt_9888dfdbee754a5f953ba5b5d06da35f","operation":"AUTHORIZE","idempotencyKey":"pay_2a9178cc-d840-4655-a56f-37c1c3c2b7fc_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-25T19:44:45.702568900Z"}	APPLIED	126bb2c3-d5e6-4600-966c-3a343a3c335a	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	b058945a-a518-485a-912c-7c0e00c9d387	1	\N	2026-12-25 19:44:45.722255+00	applied as the outcome of AUTHORIZE	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
1ab7711c-4113-46ba-9bf7-44141de883c7	SIM-A	evt_289f5a14c7fa4c8cb9916bf7d3c56fd9	2026-12-25 19:44:45.815581+00	t	{"eventId":"evt_289f5a14c7fa4c8cb9916bf7d3c56fd9","operation":"CAPTURE","idempotencyKey":"pay_2a9178cc-d840-4655-a56f-37c1c3c2b7fc_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-25T19:44:45.801238800Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	5cc92c39-5b97-44ee-b023-f8c8b9f235a4	1	\N	2026-12-25 19:44:45.815581+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
99bf4c14-45b1-4b98-9cb0-49e660413b15	SIM-A	evt_ac0686df666f440bacaa1bac300ed47d	2026-12-25 19:44:45.957165+00	t	{"eventId":"evt_ac0686df666f440bacaa1bac300ed47d","operation":"REFUND","idempotencyKey":"pay_2a9178cc-d840-4655-a56f-37c1c3c2b7fc_refund_026a7ed3-6731-4e8b-b30e-e2dc95637757_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-25T19:44:45.949876700Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	2a9178cc-d840-4655-a56f-37c1c3c2b7fc	256d77b3-69a7-48ff-b7f7-babc006cde59	1	\N	2026-12-25 19:44:45.957165+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
2d04d198-800a-4c86-a61a-54b2e5b9677f	SIM-A	evt_0ffb0344cfeb47b4999db570ffe7eed8	2026-12-25 19:44:46.078701+00	t	{"eventId":"evt_0ffb0344cfeb47b4999db570ffe7eed8","operation":"AUTHORIZE","idempotencyKey":"pay_e6fadf75-4c27-41a2-a841-44dc76a94334_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T19:44:46.073496800Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	e6fadf75-4c27-41a2-a841-44dc76a94334	8a809efa-0fd0-428b-ad4f-9c72924f0164	1	\N	2026-12-25 19:44:46.078701+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
162430b3-e8e2-4abd-945f-14c85c8ca8b6	SIM-A	evt_f44654fff4f6422f919876fea88021b1	2026-12-25 19:44:46.106451+00	t	{"eventId":"evt_f44654fff4f6422f919876fea88021b1","operation":"CAPTURE","idempotencyKey":"pay_e6fadf75-4c27-41a2-a841-44dc76a94334_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T19:44:46.101811Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	e6fadf75-4c27-41a2-a841-44dc76a94334	97f14e9a-99d1-432b-ac83-0dbf4b091539	1	\N	2026-12-25 19:44:46.106451+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
a99ec320-9b20-4fa8-a253-fc0a1aace263	SIM-A	evt_124b71f07c464d1cb6cff897fdfc7761	2026-12-25 19:44:46.201587+00	t	{"eventId":"evt_124b71f07c464d1cb6cff897fdfc7761","operation":"REFUND","idempotencyKey":"pay_e6fadf75-4c27-41a2-a841-44dc76a94334_refund_513ef51b-09ec-41b7-bc7f-03f66b2cd624_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-25T19:44:46.195658800Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	e6fadf75-4c27-41a2-a841-44dc76a94334	d00622e4-71d8-46e1-bf40-4a3a814a6c72	1	\N	2026-12-25 19:44:46.201587+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
092bcb45-0fb3-4a7e-8e51-c7fbd2dc8852	SIM-A	evt_a5cadb2871774eb1932ca94d60c059de	2026-12-25 19:44:46.283204+00	t	{"eventId":"evt_a5cadb2871774eb1932ca94d60c059de","operation":"AUTHORIZE","idempotencyKey":"pay_f7bffb1c-f10d-468a-b48c-ac9d7a69af78_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-25T19:44:46.276955500Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	b1d12250-bb2a-473c-af8b-fd2aeee88944	1	\N	2026-12-25 19:44:46.283204+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
16abf469-d019-4e8c-a54a-8292fd799ed4	SIM-A	evt_e78c415c055443fc87e991ffc40dc892	2026-12-25 19:44:46.359917+00	t	{"eventId":"evt_e78c415c055443fc87e991ffc40dc892","operation":"CAPTURE","idempotencyKey":"pay_f7bffb1c-f10d-468a-b48c-ac9d7a69af78_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-25T19:44:46.355070Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	f7bffb1c-f10d-468a-b48c-ac9d7a69af78	a7eb0abb-8c52-4de1-b2bb-effd07add3ba	1	\N	2026-12-25 19:44:46.359917+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
9d3a803e-0aea-42f4-a48f-a38c2fa2c4af	SIM-A	evt_6dfe9289b82a42f79cac3fa6ca5a4a7f	2026-12-25 19:44:46.462693+00	t	{"eventId":"evt_6dfe9289b82a42f79cac3fa6ca5a4a7f","operation":"AUTHORIZE","idempotencyKey":"pay_98983df5-c692-4ba5-b3bd-2fff3bbdc8f6_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-25T19:44:46.457954400Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	ab0d2629-ee5d-40c7-95e1-fd499594491b	1	\N	2026-12-25 19:44:46.462693+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
8004fc04-982b-47be-8d03-2212dc368e86	SIM-A	evt_0975c5bb8301462dac38de4ad23a778d	2026-12-25 19:44:46.531442+00	t	{"eventId":"evt_0975c5bb8301462dac38de4ad23a778d","operation":"CANCEL","idempotencyKey":"pay_98983df5-c692-4ba5-b3bd-2fff3bbdc8f6_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-25T19:44:46.526062700Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	98983df5-c692-4ba5-b3bd-2fff3bbdc8f6	92861717-6fc1-401a-966a-c27a96a2cf4a	1	\N	2026-12-25 19:44:46.531442+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
be4b4850-56f7-474c-8fbb-5884304cfd44	SIM-A	evt_eecb96d1172b46eba42808306e0890a8	2026-12-25 19:44:46.591665+00	t	{"eventId":"evt_eecb96d1172b46eba42808306e0890a8","operation":"AUTHORIZE","idempotencyKey":"pay_236aba3f-972f-4042-bcee-533f34ca40a5_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-25T19:44:46.586461300Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	236aba3f-972f-4042-bcee-533f34ca40a5	7dc0702b-f82d-4c8a-93ac-bb69293aeba7	1	\N	2026-12-25 19:44:46.591665+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
d6747fd4-ecf7-4bd5-8264-6857e197f304	SIM-A	evt_3f7e8cbfc3e1450c99f0a5fa5e219481	2026-12-25 19:44:46.652063+00	t	{"eventId":"evt_3f7e8cbfc3e1450c99f0a5fa5e219481","operation":"AUTHORIZE","idempotencyKey":"pay_87c179fb-82b9-4b65-859f-d1f7130bfff5_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-25T19:44:46.647519800Z"}	NO_OP	126bb2c3-d5e6-4600-966c-3a343a3c335a	87c179fb-82b9-4b65-859f-d1f7130bfff5	9eeb3a3a-ac11-46a5-bb89-bf4ed2b59993	1	\N	2026-12-25 19:44:46.652063+00	agrees with the recorded outcome	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
\.


--
-- Data for Name: processor_integrations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at) FROM stdin;
bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e	SIM-A	http://localhost:56749	SIM-A	t	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:44.587822+00
921df64e-21a5-4268-a21a-5a2adbb7f43f	SIM-B	http://localhost:56752	SIM-B	t	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:44.648068+00
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at, integration_id) FROM stdin;
126bb2c3-d5e6-4600-966c-3a343a3c335a	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	SIM-A	USD	cfd754e0-f9ab-4a61-81db-4c8181ce3091	0	t	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:44.621808+00	bf1b552e-eaaf-4ec5-bf42-85ace5e59b3e
f59db683-9018-49e6-96f8-2d3052dc6ccc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	SIM-B	USD	d2e2464c-4dcd-4265-a538-849ecc920d8c	1	t	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:44.665482+00	921df64e-21a5-4268-a21a-5a2adbb7f43f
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
merchant-activity	1	\N	2026-12-25 19:44:38.715173+00
\.


--
-- Data for Name: schema_info; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.schema_info (id, baseline_version, created_at) FROM stdin;
1	1	2026-12-25 19:44:37.897457+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
ca39f21e-df73-4c87-8462-e546c9db3ddc	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	ON_DEMAND	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.698007+00	2026-12-25 19:44:48.763178+00	PASSED	repeatable read, read only	21	47	14	0	[]	[]
\.


--
-- Data for Name: webhook_deliveries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_deliveries (id, endpoint_id, event_id, event_type, payload, status, attempt_count, cycle_attempts, redeliveries, next_attempt_at, lease_id, lease_until, last_http_status, last_error_class, created_at, completed_at, max_attempts) FROM stdin;
441b8dcb-1520-4027-a2ec-a2704ab26863	4edcfb09-10ac-4842-995d-43c63e4c21be	2a9b8c52-f9b5-4b37-8c8a-8da57f063957	webhook.ping	{"id":"2a9b8c52-f9b5-4b37-8c8a-8da57f063957","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-25T19:44:48.356766Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"4edcfb09-10ac-4842-995d-43c63e4c21be","merchant_id":"9966abaa-465e-4138-bf9a-dfcf75b90494"}}}	SUCCEEDED	1	1	0	\N	\N	\N	200	\N	2026-12-25 19:44:48.35656+00	2026-12-25 19:44:48.44775+00	9
cdea79c7-6469-4e8a-b1bc-9da622f3ce38	9048e32e-f026-4739-9fb1-b951b1f0fd7f	6830debf-ee22-4115-989b-50ff0339ed97	webhook.ping	{"id":"6830debf-ee22-4115-989b-50ff0339ed97","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-25T19:44:48.374955Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"9048e32e-f026-4739-9fb1-b951b1f0fd7f","merchant_id":"9966abaa-465e-4138-bf9a-dfcf75b90494"}}}	PENDING	1	1	0	2026-12-25 19:45:41.87075+00	\N	\N	500	\N	2026-12-25 19:44:48.374412+00	\N	9
\.


--
-- Data for Name: webhook_delivery_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id, signed_with, started_at, finished_at, http_status, latency_ms, error_class, response_excerpt) FROM stdin;
13c50129-a73b-4262-b7b5-e6d924037330	441b8dcb-1520-4027-a2ec-a2704ab26863	1	59310f00-d856-4570-8201-5b4af5c477e0	{6f66424e-1d67-4532-92c1-a6adee65d3cf,7c35d9be-1d26-4433-9238-68d0144652ed}	2026-12-25 19:44:48.381332+00	2026-12-25 19:44:48.44775+00	200	43	\N	{"received":true,"status":200}
3d970a44-d83c-48e6-8d01-50dc7a37f85f	cdea79c7-6469-4e8a-b1bc-9da622f3ce38	1	985e9523-28a1-4cf6-852b-060e04e4c378	{b45abad2-4b2f-4365-a37a-961ff81fcbad}	2026-12-25 19:44:48.381332+00	2026-12-25 19:44:48.44775+00	500	43	\N	{"received":true,"status":500}
\.


--
-- Data for Name: webhook_endpoints; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_endpoints (id, ledger_id, merchant_id, url, enabled_events, status, disabled_reason, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
4edcfb09-10ac-4842-995d-43c63e4c21be	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	http://127.0.0.1:56884/ok	{payment.captured,refund.succeeded}	ENABLED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.270461+00	2026-12-25 19:44:48.270461+00
9048e32e-f026-4739-9fb1-b951b1f0fd7f	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	http://127.0.0.1:56884/retry	{payment.refunded}	ENABLED	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.326465+00	2026-12-25 19:44:48.326465+00
176a4bd0-b00a-4d1a-b47e-1bf5bf8f7f76	837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2	9966abaa-465e-4138-bf9a-dfcf75b90494	http://127.0.0.1:56884/off	{payment.canceled}	DISABLED	MANUAL	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.342709+00	2026-12-25 19:44:48.678519+00
\.


--
-- Data for Name: webhook_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_idempotency_keys (api_key_id, idempotency_key, operation, request_fingerprint, resource_id, response_status, response_body, response_location, created_at, completed_at) FROM stdin;
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	a887061c-a13f-4661-b322-4664ce59560e	CREATE_ENDPOINT	\\x413584cf96d5b0e4dbdf69e32b07caba18175eda0828c71325083682f9a1c82a	4edcfb09-10ac-4842-995d-43c63e4c21be	201	{"endpoint":{"id":"4edcfb09-10ac-4842-995d-43c63e4c21be","merchantId":"9966abaa-465e-4138-bf9a-dfcf75b90494","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","url":"http://127.0.0.1:56884/ok","enabledEvents":["payment.captured","refund.succeeded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"7c35d9be-1d26-4433-9238-68d0144652ed","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:44:48.270461Z"}],"createdAt":"2026-12-25T19:44:48.270461Z","updatedAt":"2026-12-25T19:44:48.270461Z"},"secret":null}	/v1/webhook-endpoints/4edcfb09-10ac-4842-995d-43c63e4c21be	2026-12-25 19:44:48.270461+00	2026-12-25 19:44:48.270461+00
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	0716a248-2dfb-490a-998b-37ae5ce03813	ROTATE_SECRET	\\x754b3133089c981d7a885778cc428873b1f61a8171eef6bd9fbf287c6bd0cb0d	6f66424e-1d67-4532-92c1-a6adee65d3cf	201	{"endpointId":"4edcfb09-10ac-4842-995d-43c63e4c21be","secretId":"6f66424e-1d67-4532-92c1-a6adee65d3cf","secrets":[{"id":"6f66424e-1d67-4532-92c1-a6adee65d3cf","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:44:48.305376Z"},{"id":"7c35d9be-1d26-4433-9238-68d0144652ed","status":"RETIRING","retiresAt":"2026-12-26T19:44:48.305376Z","createdAt":"2026-12-25T19:44:48.270461Z"}],"secret":null}	/v1/webhook-endpoints/4edcfb09-10ac-4842-995d-43c63e4c21be	2026-12-25 19:44:48.305376+00	2026-12-25 19:44:48.305376+00
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	b5b9fc46-6b16-47a4-b2cf-e71929280ae4	CREATE_ENDPOINT	\\x13656775eb0023ce6791777ec0a4b07f2638ac0d75d70d7565d343b08c85dae5	9048e32e-f026-4739-9fb1-b951b1f0fd7f	201	{"endpoint":{"id":"9048e32e-f026-4739-9fb1-b951b1f0fd7f","merchantId":"9966abaa-465e-4138-bf9a-dfcf75b90494","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","url":"http://127.0.0.1:56884/retry","enabledEvents":["payment.refunded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"b45abad2-4b2f-4365-a37a-961ff81fcbad","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:44:48.326465Z"}],"createdAt":"2026-12-25T19:44:48.326465Z","updatedAt":"2026-12-25T19:44:48.326465Z"},"secret":null}	/v1/webhook-endpoints/9048e32e-f026-4739-9fb1-b951b1f0fd7f	2026-12-25 19:44:48.326465+00	2026-12-25 19:44:48.326465+00
66b5d34b-23a2-419d-b7cb-49fc9ad918a6	a2c36b67-1cce-45f6-9ae5-559a7ce58386	CREATE_ENDPOINT	\\xc6318ada45e284995493dbd220165a95b57a8b12d284d7bf0765bf0cdae2ba30	176a4bd0-b00a-4d1a-b47e-1bf5bf8f7f76	201	{"endpoint":{"id":"176a4bd0-b00a-4d1a-b47e-1bf5bf8f7f76","merchantId":"9966abaa-465e-4138-bf9a-dfcf75b90494","ledgerId":"837bb5a8-7d19-4a95-b6a3-a9e3f93a8ca2","url":"http://127.0.0.1:56884/off","enabledEvents":["payment.canceled"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"be41f527-5c6e-43c8-adc0-49593b235dc2","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-25T19:44:48.342709Z"}],"createdAt":"2026-12-25T19:44:48.342709Z","updatedAt":"2026-12-25T19:44:48.342709Z"},"secret":null}	/v1/webhook-endpoints/176a4bd0-b00a-4d1a-b47e-1bf5bf8f7f76	2026-12-25 19:44:48.342709+00	2026-12-25 19:44:48.342709+00
\.


--
-- Data for Name: webhook_secrets; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_secrets (id, endpoint_id, key_id, nonce, secret_ciphertext, status, retires_at, created_by_api_key_id, created_at) FROM stdin;
7c35d9be-1d26-4433-9238-68d0144652ed	4edcfb09-10ac-4842-995d-43c63e4c21be	test	\\x61e0a76016dbb352802efee7	\\x107ccec15e250f5a9a2cd5a68bb25a9a71b6cd057d23fd9adc0e93c6625324b6f7e8cabdabe2eef4d7d4d3e0b1a1396b59a36cb83c266a33498c7f29ab4cb47454	RETIRING	2026-12-26 19:44:48.305376+00	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.270461+00
6f66424e-1d67-4532-92c1-a6adee65d3cf	4edcfb09-10ac-4842-995d-43c63e4c21be	test	\\x7efddbc2b6f585485b64e571	\\x7a5876556d51e66063b1b2f009163e2a23d0ab6e3d5644622cd3d951b5d523e68bb7614de89c793e5317cc8b723665c72053d98b612c6d87cc884948ff6483ab0a	ACTIVE	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.305376+00
b45abad2-4b2f-4365-a37a-961ff81fcbad	9048e32e-f026-4739-9fb1-b951b1f0fd7f	test	\\xaa518ca6a8d3c58bd80e0344	\\x1b6d523b9d65dae04d66d75872c7801adb5ee9b230b0893d3bbec18df1b4d3729fc0c806f1ec2d8c6ec204223b5f0204992c249d0d215cfb28c29e81fcf8d1308c	ACTIVE	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.326465+00
be41f527-5c6e-43c8-adc0-49593b235dc2	176a4bd0-b00a-4d1a-b47e-1bf5bf8f7f76	test	\\xad5da13f20c49c0ec3b4b8ba	\\x86d63f17c57c564a227ef381ad6078854f0657f6a40d2a38a789dec7d8461d478d81965b584fdd91d0032b675a6bea12170972518c7adec57abf48de41cbf122e0	ACTIVE	\N	66b5d34b-23a2-419d-b7cb-49fc9ad918a6	2026-12-25 19:44:48.342709+00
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

\unrestrict mAiFezaBHvTFTLQiVYQmyaT55GgOeMxye5sG9m9UVW1FEN6Aclw4Nee5saxyJnN

