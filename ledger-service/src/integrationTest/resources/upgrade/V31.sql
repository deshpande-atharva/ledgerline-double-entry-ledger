--
-- PostgreSQL database dump
--

\restrict EOpVvE7GbLQsC7aBc3e6TnShWB7sCJR25KV97IaGbCqHZY2IyJITI4qv7KUl2Mq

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
-- Name: check_bank_transaction(uuid); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_bank_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql
    AS $$
DECLARE
    txn      record;
    line     record;
    lines    bigint;
    cash     uuid;
    other    uuid;
    expected text;
    amount   bigint;
    diffs    bigint;
BEGIN
    SELECT DISTINCT transaction_id, ledger_id, kind, transaction_status INTO txn
    FROM ledger.transaction_entries_view WHERE transaction_id = p_transaction_id;
    SELECT count(*) INTO lines FROM ledger.bank_statement_lines WHERE transaction_id = p_transaction_id;
    IF lines <> 1 THEN
        RAISE EXCEPTION 'transaction % belongs to % statement lines', p_transaction_id, lines
            USING ERRCODE = 'LL161';
    END IF;
    SELECT l.*, f.ledger_id, f.currency INTO line
    FROM ledger.bank_statement_lines l JOIN ledger.inbound_files f ON f.id = l.file_id
    WHERE l.transaction_id = p_transaction_id;
    expected := CASE line.classification
        WHEN 'DEPOSIT_MATCHED' THEN 'BANK_DEPOSIT'
        WHEN 'PAYOUT_MATCHED' THEN 'PAYOUT_CLEARED'
        WHEN 'FEE_MATCHED' THEN 'BANK_FEE' END;
    IF txn.kind IS DISTINCT FROM expected OR txn.transaction_status IS DISTINCT FROM 'POSTED'
       OR txn.ledger_id IS DISTINCT FROM line.ledger_id THEN
        RAISE EXCEPTION 'transaction % is not the POSTED % of statement line % in its ledger',
            p_transaction_id, expected, line.id USING ERRCODE = 'LL161';
    END IF;
    IF line.classification = 'DEPOSIT_MATCHED' AND NOT EXISTS (
        SELECT 1 FROM ledger.settlement_batches_view b
        WHERE b.id = line.matched_batch_id AND b.status = 'CLOSED' AND b.ledger_id = line.ledger_id
          AND b.currency = line.currency AND b.net_minor = line.amount_minor) THEN
        RAISE EXCEPTION 'statement line % does not deposit the net of closed batch %', line.id,
            line.matched_batch_id USING ERRCODE = 'LL161';
    END IF;
    IF line.classification = 'PAYOUT_MATCHED' AND NOT EXISTS (
        SELECT 1 FROM ledger.payouts_view p
        WHERE p.id = line.matched_payout_id AND p.status = 'PAID' AND p.ledger_id = line.ledger_id
          AND p.currency = line.currency AND p.amount_minor = -line.amount_minor) THEN
        RAISE EXCEPTION 'statement line % does not debit PAID payout %', line.id,
            line.matched_payout_id USING ERRCODE = 'LL161';
    END IF;
    IF line.classification = 'FEE_MATCHED' AND line.amount_minor >= 0 THEN
        RAISE EXCEPTION 'statement line % is a fee and must be a debit', line.id
            USING ERRCODE = 'LL161';
    END IF;

    SELECT account_id INTO cash FROM ledger.account_balances_view
    WHERE ledger_id = line.ledger_id AND currency = line.currency AND system_role = 'BANK_CASH';
    SELECT account_id INTO other FROM ledger.account_balances_view
    WHERE ledger_id = line.ledger_id AND currency = line.currency
      AND system_role = CASE line.classification
          WHEN 'DEPOSIT_MATCHED' THEN 'SETTLEMENT_CLEARING'
          WHEN 'PAYOUT_MATCHED' THEN 'PAYOUTS_IN_TRANSIT'
          ELSE 'BANK_FEE_EXPENSE' END;
    amount := abs(line.amount_minor);
    WITH expected_entries AS (
        SELECT cash AS account_id,
               CASE WHEN line.amount_minor > 0 THEN 'DEBIT' ELSE 'CREDIT' END AS direction,
               amount AS amount_minor, line.currency::text AS currency
        UNION ALL
        SELECT other, CASE WHEN line.amount_minor > 0 THEN 'CREDIT' ELSE 'DEBIT' END, amount,
               line.currency::text),
    actual AS (
        SELECT account_id, direction, amount_minor, currency::text
        FROM ledger.transaction_entries_view
        WHERE transaction_id = p_transaction_id AND entry_status = 'POSTED')
    SELECT count(*) INTO diffs
    FROM ((SELECT * FROM expected_entries EXCEPT ALL SELECT * FROM actual)
          UNION ALL
          (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected_entries)) d;
    IF cash IS NULL OR other IS NULL OR diffs > 0 THEN
        RAISE EXCEPTION 'transaction % does not move % between bank cash and its counter account',
            p_transaction_id, amount USING ERRCODE = 'LL161';
    END IF;
END;
$$;


ALTER FUNCTION ledger.check_bank_transaction(p_transaction_id uuid) OWNER TO ledgerline_owner;

--
-- Name: check_bank_transaction_row(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_bank_transaction_row() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_TABLE_NAME = 'ledger_transactions' THEN
        PERFORM ledger.check_bank_transaction(NEW.id);
    ELSIF NEW.transaction_id IS NOT NULL THEN
        PERFORM ledger.check_bank_transaction(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_bank_transaction_row() OWNER TO ledgerline_owner;

--
-- Name: check_break_write_off(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_break_write_off() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.adjustment_transaction_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM ledger.transaction_entries_view v
        JOIN ledger.account_balances_view a ON a.account_id = v.account_id
        WHERE v.transaction_id = NEW.adjustment_transaction_id AND v.ledger_id = NEW.ledger_id
          AND v.kind = 'ADJUSTMENT' AND v.transaction_status = 'POSTED'
          AND a.system_role = 'BANK_CASH' AND a.currency = NEW.currency) THEN
        RAISE EXCEPTION 'break %: transaction % is not a posted adjustment of bank cash in %',
            NEW.id, NEW.adjustment_transaction_id, NEW.currency USING ERRCODE = 'LL160';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_break_write_off() OWNER TO ledgerline_owner;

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
    IF available IS NULL OR available < 0 THEN
        RAISE EXCEPTION 'payout % would leave the payable of merchant % at %', NEW.id,
            NEW.merchant_id, coalesce(available::text, 'no balance') USING ERRCODE = 'LL155';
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
-- Name: check_reconciliation_event(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_reconciliation_event() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    wanted text;
BEGIN
    IF TG_TABLE_NAME = 'inbound_files' THEN
        IF NEW.status IN ('RECONCILED', 'REJECTED') AND NOT EXISTS (
            SELECT 1 FROM ledger.reconciliation_events e
            WHERE e.file_id = NEW.id AND e.kind = 'FILE_INGESTED') THEN
            RAISE EXCEPTION 'inbound file % reached % without its event', NEW.id, NEW.status
                USING ERRCODE = 'LL162';
        END IF;
        RETURN NULL;
    END IF;
    wanted := CASE NEW.status WHEN 'OPEN' THEN 'BREAK_OPENED' ELSE 'BREAK_RESOLVED' END;
    IF NOT EXISTS (SELECT 1 FROM ledger.reconciliation_events e
                   WHERE e.break_id = NEW.id AND e.kind = wanted) THEN
        RAISE EXCEPTION 'break % is % without its event', NEW.id, NEW.status
            USING ERRCODE = 'LL162';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_reconciliation_event() OWNER TO ledgerline_owner;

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
       OR target.kind IN ('REVERSAL', 'SETTLEMENT', 'PAYOUT', 'PAYOUT_REVERSAL', 'BANK_DEPOSIT',
                          'PAYOUT_CLEARED', 'BANK_FEE')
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
-- Name: guard_inbound_file(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_inbound_file() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'inbound files are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'RECEIVED' THEN
            RAISE EXCEPTION 'an inbound file is registered RECEIVED' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF (NEW.id, NEW.kind, NEW.source, NEW.ledger_id, NEW.sha256, NEW.file_name, NEW.size_bytes,
        NEW.content, NEW.received_at, NEW.received_by_api_key_id)
       IS DISTINCT FROM (OLD.id, OLD.kind, OLD.source, OLD.ledger_id, OLD.sha256, OLD.file_name,
                         OLD.size_bytes, OLD.content, OLD.received_at, OLD.received_by_api_key_id) THEN
        RAISE EXCEPTION 'inbound file %: identity and content are immutable', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF NEW.status = OLD.status THEN
        IF to_jsonb(NEW) IS DISTINCT FROM to_jsonb(OLD) THEN
            RAISE EXCEPTION 'inbound file % changes only with its status', OLD.id
                USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF NOT ((OLD.status = 'RECEIVED' AND NEW.status IN ('PARSED', 'REJECTED'))
            OR (OLD.status = 'PARSED' AND NEW.status = 'RECONCILED')) THEN
        RAISE EXCEPTION 'inbound file %: % to % is not allowed', OLD.id, OLD.status, NEW.status
            USING ERRCODE = 'LL160';
    END IF;
    IF OLD.status = 'PARSED'
       AND (to_jsonb(NEW) - ARRAY['status', 'reconciled_at'])
           IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'reconciled_at']) THEN
        RAISE EXCEPTION 'inbound file %: parsed fields are immutable', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_inbound_file() OWNER TO ledgerline_owner;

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
    IF OLD.destination_status = 'INVALID' AND NEW.destination_status = 'VALID'
       AND NEW.destination_token = OLD.destination_token THEN
        RAISE EXCEPTION 'payout settings of merchant %: only a new destination token makes an'
            ' invalid destination valid', OLD.merchant_id USING ERRCODE = 'LL150';
    END IF;
    IF NEW.destination_status = 'INVALID' AND NEW.destination_token <> OLD.destination_token THEN
        RAISE EXCEPTION 'payout settings of merchant %: a new destination token starts valid',
            OLD.merchant_id USING ERRCODE = 'LL150';
    END IF;
    IF NEW.destination_status = 'INVALID' AND OLD.destination_status = 'INVALID'
       AND NEW.destination_invalidated_by_payout_id
           IS DISTINCT FROM OLD.destination_invalidated_by_payout_id THEN
        RAISE EXCEPTION 'payout settings of merchant %: the invalidating payout is fixed',
            OLD.merchant_id USING ERRCODE = 'LL150';
    END IF;
    IF NEW.destination_status = 'INVALID' AND OLD.destination_status = 'VALID' THEN
        IF NOT EXISTS (SELECT 1 FROM ledger.payouts p
                       WHERE p.id = NEW.destination_invalidated_by_payout_id
                         AND p.merchant_id = NEW.merchant_id
                         AND p.status = 'RETURNED'
                         AND p.return_reason IN ('ACCOUNT_CLOSED', 'INVALID_DESTINATION',
                                                 'DESTINATION_FROZEN')
                         AND p.destination_token = NEW.destination_token) THEN
            RAISE EXCEPTION 'payout settings of merchant %: a destination is invalidated only by'
                ' a payout to it returned as closed, invalid or frozen', OLD.merchant_id
                USING ERRCODE = 'LL150';
        END IF;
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
-- Name: guard_payout_integrity_incident(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_payout_integrity_incident() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'payout integrity incidents are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    IF OLD.resolved_at IS NOT NULL THEN
        RAISE EXCEPTION 'payout integrity incident % is resolved and final', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    IF (NEW.id, NEW.ledger_id, NEW.payout_id, NEW.operation, NEW.sql_state, NEW.detail,
        NEW.occurred_at)
        IS DISTINCT FROM (OLD.id, OLD.ledger_id, OLD.payout_id, OLD.operation, OLD.sql_state,
                          OLD.detail, OLD.occurred_at) THEN
        RAISE EXCEPTION 'payout integrity incident %: recorded columns are immutable', OLD.id
            USING ERRCODE = 'LL150';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_payout_integrity_incident() OWNER TO ledgerline_owner;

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
        IF EXISTS (SELECT 1 FROM ledger.reconciliation_settings_view r
                   WHERE r.ledger_id = p.ledger_id AND r.require_reconciled_settlement)
           AND NOT EXISTS (SELECT 1 FROM ledger.settled_items_view s
                           JOIN ledger.settlement_deposits_view d ON d.batch_id = s.batch_id
                           WHERE s.source_transaction_id = NEW.source_transaction_id) THEN
            RAISE EXCEPTION 'payout item %: the deposit of the batch settling card transaction % is not matched',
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
-- Name: guard_reconciliation_break(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_reconciliation_break() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'reconciliation breaks are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'OPEN' THEN
            RAISE EXCEPTION 'a break is opened OPEN' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'OPEN' OR NEW.status <> 'RESOLVED'
       OR (to_jsonb(NEW) - ARRAY['status', 'resolution', 'resolution_note',
                                 'adjustment_transaction_id', 'resolved_at',
                                 'resolved_by_api_key_id'])
          IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'resolution', 'resolution_note',
                                                   'adjustment_transaction_id', 'resolved_at',
                                                   'resolved_by_api_key_id']) THEN
        RAISE EXCEPTION 'break %: only an OPEN break is resolved, once', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_reconciliation_break() OWNER TO ledgerline_owner;

--
-- Name: guard_reconciliation_expectation(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_reconciliation_expectation() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'expectations are retained; delete rejected' USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PENDING' THEN
            RAISE EXCEPTION 'an expectation is recorded PENDING' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'PENDING' OR NEW.status NOT IN ('BREAK', 'CLEARED')
       OR (to_jsonb(NEW) - ARRAY['status', 'break_id', 'updated_at'])
          IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status', 'break_id', 'updated_at']) THEN
        RAISE EXCEPTION 'expectation %/%: only PENDING becomes BREAK or CLEARED, once',
            OLD.subject_type, OLD.subject_id USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_reconciliation_expectation() OWNER TO ledgerline_owner;

--
-- Name: guard_reconciliation_record(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_reconciliation_record() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF TG_TABLE_NAME = 'reconciliation_settings' AND TG_OP = 'UPDATE'
       AND NEW.ledger_id = OLD.ledger_id THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION '% rows are retained unchanged; % rejected', TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'LL160';
END;
$$;


ALTER FUNCTION ledger.guard_reconciliation_record() OWNER TO ledgerline_owner;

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
-- Name: guard_staged_line(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_staged_line() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    file_status text;
    mutable     text[] := TG_ARGV::text[];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'staged lines are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    SELECT status INTO file_status FROM ledger.inbound_files WHERE id = NEW.file_id;
    IF TG_OP = 'INSERT' THEN
        IF file_status IS DISTINCT FROM 'RECEIVED' OR NEW.classification IS NOT NULL THEN
            RAISE EXCEPTION 'line %: lines are staged unclassified while their file is RECEIVED',
                NEW.id USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.classification IS NOT NULL OR NEW.classification IS NULL
       OR file_status IS DISTINCT FROM 'PARSED'
       OR (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'line %: a staged line is classified once, while its file is PARSED',
            OLD.id USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_staged_line() OWNER TO ledgerline_owner;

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
    ELSIF source = 'reconciliation_events' THEN
        aggregate := coalesce(NEW.break_id, NEW.file_id);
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
        WHEN 'reconciliation_events' THEN EXISTS (
            SELECT 1 FROM ledger.reconciliation_events e
            WHERE e.id = NEW.source_id AND coalesce(e.break_id, e.file_id) = NEW.aggregate_id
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
    CONSTRAINT accounts_bank_cash_kind CHECK (((system_role IS DISTINCT FROM 'BANK_CASH'::text) OR ((type = 'ASSET'::text) AND (normal_balance = 'DEBIT'::text) AND allow_negative))),
    CONSTRAINT accounts_bank_fee_expense_kind CHECK (((system_role IS DISTINCT FROM 'BANK_FEE_EXPENSE'::text) OR ((type = 'EXPENSE'::text) AND (normal_balance = 'DEBIT'::text) AND allow_negative))),
    CONSTRAINT accounts_code_format CHECK ((code ~ '^[A-Z0-9][A-Z0-9_.-]{0,63}$'::text)),
    CONSTRAINT accounts_fee_revenue_kind CHECK (((system_role IS DISTINCT FROM 'FEE_REVENUE'::text) OR ((type = 'REVENUE'::text) AND (normal_balance = 'CREDIT'::text)))),
    CONSTRAINT accounts_fx_position_allows_negative CHECK (((system_role IS DISTINCT FROM 'FX_POSITION'::text) OR allow_negative)),
    CONSTRAINT accounts_name_not_blank CHECK ((length(btrim(name)) > 0)),
    CONSTRAINT accounts_normal_balance_valid CHECK ((normal_balance = ANY (ARRAY['DEBIT'::text, 'CREDIT'::text]))),
    CONSTRAINT accounts_payouts_in_transit_kind CHECK (((system_role IS DISTINCT FROM 'PAYOUTS_IN_TRANSIT'::text) OR ((type = 'LIABILITY'::text) AND (normal_balance = 'CREDIT'::text) AND (NOT allow_negative)))),
    CONSTRAINT accounts_processor_fee_expense_kind CHECK (((system_role IS DISTINCT FROM 'PROCESSOR_FEE_EXPENSE'::text) OR ((type = 'EXPENSE'::text) AND (normal_balance = 'DEBIT'::text)))),
    CONSTRAINT accounts_settlement_clearing_kind CHECK (((system_role IS DISTINCT FROM 'SETTLEMENT_CLEARING'::text) OR ((type = 'ASSET'::text) AND (normal_balance = 'DEBIT'::text) AND allow_negative))),
    CONSTRAINT accounts_system_role_valid CHECK ((system_role = ANY (ARRAY['FX_POSITION'::text, 'FEE_REVENUE'::text, 'SETTLEMENT_CLEARING'::text, 'PROCESSOR_FEE_EXPENSE'::text, 'PAYOUTS_IN_TRANSIT'::text, 'BANK_CASH'::text, 'BANK_FEE_EXPENSE'::text]))),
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
-- Name: accounts_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.accounts_view AS
 SELECT id,
    ledger_id,
    code,
    type,
    normal_balance,
    currency,
    system_role
   FROM ledger.accounts a;


ALTER VIEW ledger.accounts_view OWNER TO ledgerline_owner;

--
-- Name: VIEW accounts_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.accounts_view IS 'Published by the ledger module: account identity, type, currency and system role.';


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
-- Name: bank_statement_lines; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.bank_statement_lines (
    id uuid NOT NULL,
    file_id uuid NOT NULL,
    line_no integer NOT NULL,
    value_date date NOT NULL,
    bank_reference text NOT NULL,
    description text NOT NULL,
    amount_minor bigint NOT NULL,
    counterparty_reference text NOT NULL,
    classification text,
    matched_batch_id uuid,
    matched_payout_id uuid,
    transaction_id uuid,
    late boolean DEFAULT false NOT NULL,
    classified_at timestamp with time zone,
    CONSTRAINT bank_statement_lines_amount CHECK ((amount_minor <> 0)),
    CONSTRAINT bank_statement_lines_classification CHECK (((classification IS NULL) OR (classification = ANY (ARRAY['DEPOSIT_MATCHED'::text, 'PAYOUT_MATCHED'::text, 'FEE_MATCHED'::text, 'DEPOSIT_AMOUNT_MISMATCH'::text, 'DEPOSIT_SPLIT'::text, 'PAYOUT_AMOUNT_MISMATCH'::text, 'PAYOUT_NOT_PAID'::text, 'UNEXPECTED_CREDIT'::text, 'UNEXPECTED_DEBIT'::text, 'UNEXPLAINED_FEE'::text, 'DUPLICATE_LINE'::text])))),
    CONSTRAINT bank_statement_lines_classified CHECK (((classification IS NULL) = (classified_at IS NULL))),
    CONSTRAINT bank_statement_lines_deposit CHECK (((matched_batch_id IS NOT NULL) = COALESCE((classification = 'DEPOSIT_MATCHED'::text), false))),
    CONSTRAINT bank_statement_lines_late CHECK (((NOT late) OR (classification = 'DEPOSIT_MATCHED'::text))),
    CONSTRAINT bank_statement_lines_line_no CHECK ((line_no > 0)),
    CONSTRAINT bank_statement_lines_payout CHECK (((matched_payout_id IS NOT NULL) = COALESCE((classification = 'PAYOUT_MATCHED'::text), false))),
    CONSTRAINT bank_statement_lines_posted CHECK (((transaction_id IS NOT NULL) = COALESCE((classification = ANY (ARRAY['DEPOSIT_MATCHED'::text, 'PAYOUT_MATCHED'::text, 'FEE_MATCHED'::text])), false))),
    CONSTRAINT bank_statement_lines_texts CHECK ((((length(bank_reference) >= 1) AND (length(bank_reference) <= 64)) AND (length(description) <= 140) AND (length(counterparty_reference) <= 64)))
);


ALTER TABLE ledger.bank_statement_lines OWNER TO ledgerline_owner;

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
-- Name: cleared_payouts_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.cleared_payouts_view AS
 SELECT matched_payout_id AS payout_id,
    id AS line_id,
    transaction_id,
    classified_at AS cleared_at,
    (- amount_minor) AS amount_minor
   FROM ledger.bank_statement_lines l
  WHERE (matched_payout_id IS NOT NULL);


ALTER VIEW ledger.cleared_payouts_view OWNER TO ledgerline_owner;

--
-- Name: VIEW cleared_payouts_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.cleared_payouts_view IS 'Published by the reconciliation module: payouts whose bank debit is matched.';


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
-- Name: entries_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.entries_view AS
 SELECT id,
    transaction_id,
    account_id,
    currency,
    direction,
    amount_minor,
    status
   FROM ledger.entries e;


ALTER VIEW ledger.entries_view OWNER TO ledgerline_owner;

--
-- Name: VIEW entries_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.entries_view IS 'Published by the ledger module: entries with their account, side, amount and status.';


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
-- Name: holds_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.holds_view AS
 SELECT id,
    ledger_id,
    state,
    currency,
    source_account_id,
    destination_account_id,
    authorized_amount_minor,
    captured_amount_minor,
    managed_by
   FROM ledger.holds h;


ALTER VIEW ledger.holds_view OWNER TO ledgerline_owner;

--
-- Name: VIEW holds_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.holds_view IS 'Published by the ledger module: holds with their state, accounts, amounts and manager.';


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
-- Name: inbound_files; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.inbound_files (
    id uuid NOT NULL,
    kind text NOT NULL,
    source text NOT NULL,
    ledger_id uuid NOT NULL,
    currency character(3),
    business_date date,
    format_version text,
    sha256 text NOT NULL,
    file_name text,
    size_bytes integer NOT NULL,
    content bytea NOT NULL,
    line_count integer,
    total_minor bigint,
    reference text,
    payout_file_id uuid,
    opening_balance_minor bigint,
    closing_balance_minor bigint,
    status text DEFAULT 'RECEIVED'::text NOT NULL,
    reject_reason text,
    reject_detail text,
    received_at timestamp with time zone DEFAULT now() NOT NULL,
    received_by_api_key_id uuid NOT NULL,
    parsed_at timestamp with time zone,
    reconciled_at timestamp with time zone,
    rejected_at timestamp with time zone,
    CONSTRAINT inbound_files_file_name CHECK (((file_name IS NULL) OR ((length(file_name) >= 1) AND (length(file_name) <= 255)))),
    CONSTRAINT inbound_files_kind_valid CHECK ((kind = ANY (ARRAY['SETTLEMENT_REPORT'::text, 'PAYOUT_STATUS'::text, 'BANK_STATEMENT'::text]))),
    CONSTRAINT inbound_files_parsed_fields CHECK (((status <> ALL (ARRAY['PARSED'::text, 'RECONCILED'::text])) OR ((currency IS NOT NULL) AND (business_date IS NOT NULL) AND (format_version IS NOT NULL) AND (line_count IS NOT NULL) AND (line_count >= 0) AND (total_minor IS NOT NULL) AND (reference IS NOT NULL) AND (parsed_at IS NOT NULL)))),
    CONSTRAINT inbound_files_payout_status_fields CHECK (((kind <> 'PAYOUT_STATUS'::text) OR (status <> ALL (ARRAY['PARSED'::text, 'RECONCILED'::text])) OR (payout_file_id IS NOT NULL))),
    CONSTRAINT inbound_files_reconciled CHECK (((status = 'RECONCILED'::text) = (reconciled_at IS NOT NULL))),
    CONSTRAINT inbound_files_reference CHECK (((reference IS NULL) OR (length(reference) <= 64))),
    CONSTRAINT inbound_files_reject_detail CHECK (((reject_detail IS NULL) OR (length(reject_detail) <= 500))),
    CONSTRAINT inbound_files_reject_reason CHECK (((reject_reason IS NULL) OR (reject_reason ~ '^[A-Z_]{1,64}$'::text))),
    CONSTRAINT inbound_files_rejected CHECK (((status = 'REJECTED'::text) = ((reject_reason IS NOT NULL) AND (rejected_at IS NOT NULL)))),
    CONSTRAINT inbound_files_sha256_format CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT inbound_files_size CHECK (((size_bytes = octet_length(content)) AND ((size_bytes >= 1) AND (size_bytes <= 10485760)))),
    CONSTRAINT inbound_files_source_valid CHECK ((source ~ '^[A-Za-z0-9._-]{1,64}$'::text)),
    CONSTRAINT inbound_files_statement_fields CHECK (((kind <> 'BANK_STATEMENT'::text) OR (status <> ALL (ARRAY['PARSED'::text, 'RECONCILED'::text])) OR ((opening_balance_minor IS NOT NULL) AND (closing_balance_minor IS NOT NULL)))),
    CONSTRAINT inbound_files_status_valid CHECK ((status = ANY (ARRAY['RECEIVED'::text, 'PARSED'::text, 'RECONCILED'::text, 'REJECTED'::text])))
);


ALTER TABLE ledger.inbound_files OWNER TO ledgerline_owner;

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
    CONSTRAINT ledger_transactions_kind_valid CHECK ((kind = ANY (ARRAY['STANDARD'::text, 'HOLD_AUTHORIZATION'::text, 'HOLD_CAPTURE'::text, 'REVERSAL'::text, 'ADJUSTMENT'::text, 'FX_CONVERSION'::text, 'PAYMENT_CAPTURE'::text, 'PAYMENT_FEE'::text, 'REFUND'::text, 'SETTLEMENT'::text, 'PAYOUT'::text, 'PAYOUT_REVERSAL'::text, 'BANK_DEPOSIT'::text, 'PAYOUT_CLEARED'::text, 'BANK_FEE'::text]))),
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
-- Name: ledger_transactions_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.ledger_transactions_view AS
 SELECT id,
    ledger_id,
    kind,
    status,
    effective_at
   FROM ledger.ledger_transactions t;


ALTER VIEW ledger.ledger_transactions_view OWNER TO ledgerline_owner;

--
-- Name: VIEW ledger_transactions_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.ledger_transactions_view IS 'Published by the ledger module: transaction identity, kind, status and effective time.';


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
    destination_status text DEFAULT 'VALID'::text NOT NULL,
    destination_invalidated_by_payout_id uuid,
    destination_invalidated_at timestamp with time zone,
    CONSTRAINT merchant_payout_settings_destination_invalidation CHECK (((destination_status = 'INVALID'::text) = ((destination_invalidated_by_payout_id IS NOT NULL) AND (destination_invalidated_at IS NOT NULL)))),
    CONSTRAINT merchant_payout_settings_destination_status_valid CHECK ((destination_status = ANY (ARRAY['VALID'::text, 'INVALID'::text]))),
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
-- Name: COLUMN merchant_payout_settings.destination_status; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.merchant_payout_settings.destination_status IS 'INVALID after a payout to this destination was returned as closed, invalid or frozen; only a new destination token makes it VALID again.';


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
    CONSTRAINT outbox_events_kind CHECK ((((((((((((((((aggregate_type = 'LEDGER_TRANSACTION'::text) AND (source_table = 'ledger_transactions'::text) AND (topic = 'ledgerline.ledger.transactions'::text) AND (event_type = 'LedgerTransactionPosted'::text)) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'PaymentStatusChanged'::text))) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'RefundStatusChanged'::text))) OR ((aggregate_type = 'FX_CONVERSION'::text) AND (source_table = 'fx_conversions'::text) AND (topic = 'ledgerline.fx'::text) AND (event_type = 'FxConversionExecuted'::text))) OR ((aggregate_type = 'ACCOUNTING_PERIOD'::text) AND (source_table = 'accounting_periods'::text) AND (topic = 'ledgerline.periods'::text) AND (event_type = 'AccountingPeriodClosed'::text))) OR ((aggregate_type = 'SETTLEMENT_BATCH'::text) AND (source_table = 'settlement_batches'::text) AND (topic = 'ledgerline.settlement'::text) AND (event_type = 'SettlementBatchClosed'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutCreated'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutSubmitted'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutPaid'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutReturned'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutCanceled'::text))) OR ((aggregate_type = 'INBOUND_FILE'::text) AND (source_table = 'reconciliation_events'::text) AND (topic = 'ledgerline.reconciliation'::text) AND (event_type = 'InboundFileIngested'::text))) OR ((aggregate_type = 'RECONCILIATION_BREAK'::text) AND (source_table = 'reconciliation_events'::text) AND (topic = 'ledgerline.reconciliation'::text) AND (event_type = 'ReconciliationBreakOpened'::text))) OR ((aggregate_type = 'RECONCILIATION_BREAK'::text) AND (source_table = 'reconciliation_events'::text) AND (topic = 'ledgerline.reconciliation'::text) AND (event_type = 'ReconciliationBreakResolved'::text)))),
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
-- Name: payment_intents_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.payment_intents_view AS
 SELECT id,
    ledger_id,
    processor_id,
    method,
    captured_amount_minor,
    capture_transaction_id
   FROM ledger.payment_intents p;


ALTER VIEW ledger.payment_intents_view OWNER TO ledgerline_owner;

--
-- Name: VIEW payment_intents_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.payment_intents_view IS 'Published by the payments module: payment method, processor and capture.';


--
-- Name: payment_refunds_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.payment_refunds_view AS
 SELECT id,
    payment_id,
    amount_minor,
    status,
    refund_transaction_id
   FROM ledger.payment_refunds r;


ALTER VIEW ledger.payment_refunds_view OWNER TO ledgerline_owner;

--
-- Name: VIEW payment_refunds_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.payment_refunds_view IS 'Published by the payments module: refunds with their status and refund transaction.';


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
-- Name: payout_files_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.payout_files_view AS
 SELECT id,
    ledger_id,
    currency,
    payout_date,
    payout_count,
    total_minor
   FROM ledger.payout_files f;


ALTER VIEW ledger.payout_files_view OWNER TO ledgerline_owner;

--
-- Name: VIEW payout_files_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.payout_files_view IS 'Published by the payouts module: payout instruction files with their count and total.';


--
-- Name: payout_integrity_incidents; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payout_integrity_incidents (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    payout_id uuid,
    operation text NOT NULL,
    sql_state text NOT NULL,
    detail text NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    resolved_at timestamp with time zone,
    resolved_by_api_key_id uuid,
    resolution_note text,
    CONSTRAINT payout_integrity_incidents_detail CHECK (((length(detail) >= 1) AND (length(detail) <= 1000))),
    CONSTRAINT payout_integrity_incidents_note CHECK (((resolution_note IS NULL) OR ((length(resolution_note) >= 1) AND (length(resolution_note) <= 500)))),
    CONSTRAINT payout_integrity_incidents_operation CHECK ((operation = ANY (ARRAY['ASSEMBLE'::text, 'MARK_PAID'::text, 'MARK_RETURNED'::text, 'CANCEL'::text, 'RECORD_FILE'::text]))),
    CONSTRAINT payout_integrity_incidents_resolution CHECK ((((resolved_at IS NULL) = (resolved_by_api_key_id IS NULL)) AND ((resolved_at IS NULL) = (resolution_note IS NULL)))),
    CONSTRAINT payout_integrity_incidents_sql_state CHECK ((sql_state ~ '^[0-9A-Z]{5}$'::text))
);


ALTER TABLE ledger.payout_integrity_incidents OWNER TO ledgerline_owner;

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
-- Name: payout_status_lines; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.payout_status_lines (
    id uuid NOT NULL,
    file_id uuid NOT NULL,
    line_no integer NOT NULL,
    payout_id uuid NOT NULL,
    status text NOT NULL,
    amount_minor bigint NOT NULL,
    return_reason text,
    classification text,
    classified_at timestamp with time zone,
    CONSTRAINT payout_status_lines_amount CHECK ((amount_minor >= 0)),
    CONSTRAINT payout_status_lines_classification CHECK (((classification IS NULL) OR (classification = ANY (ARRAY['APPLIED'::text, 'ALREADY_RECORDED'::text, 'AMOUNT_MISMATCH'::text, 'UNEXPECTED_IN_STATUS'::text, 'DUPLICATE_IN_STATUS'::text, 'OUTCOME_CONFLICT'::text])))),
    CONSTRAINT payout_status_lines_classified CHECK (((classification IS NULL) = (classified_at IS NULL))),
    CONSTRAINT payout_status_lines_line_no CHECK ((line_no > 0)),
    CONSTRAINT payout_status_lines_reason CHECK ((((status = 'RETURNED'::text) = (return_reason IS NOT NULL)) AND ((return_reason IS NULL) OR (return_reason = ANY (ARRAY['ACCOUNT_CLOSED'::text, 'INVALID_DESTINATION'::text, 'DESTINATION_FROZEN'::text, 'OTHER'::text]))))),
    CONSTRAINT payout_status_lines_status CHECK ((status = ANY (ARRAY['PAID'::text, 'RETURNED'::text])))
);


ALTER TABLE ledger.payout_status_lines OWNER TO ledgerline_owner;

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
-- Name: payouts_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.payouts_view AS
 SELECT id,
    ledger_id,
    merchant_id,
    currency,
    status,
    amount_minor,
    payout_date,
    payout_file_id,
    paid_at,
    returned_at,
    return_reason
   FROM ledger.payouts p;


ALTER VIEW ledger.payouts_view OWNER TO ledgerline_owner;

--
-- Name: VIEW payouts_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.payouts_view IS 'Published by the payouts module: payouts with their status, amount, date and file.';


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
-- Name: processor_integrations_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.processor_integrations_view AS
 SELECT id,
    code
   FROM ledger.processor_integrations i;


ALTER VIEW ledger.processor_integrations_view OWNER TO ledgerline_owner;

--
-- Name: VIEW processor_integrations_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.processor_integrations_view IS 'Published by the payments module: processor integration codes.';


--
-- Name: processor_operation_keys_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.processor_operation_keys_view AS
 SELECT DISTINCT processor_idempotency_key,
    processor_id,
    payment_id,
    refund_id,
    operation
   FROM ledger.payment_attempts a
  WHERE ((outcome = 'SUCCEEDED'::text) AND (operation = ANY (ARRAY['CAPTURE'::text, 'REFUND'::text])));


ALTER VIEW ledger.processor_operation_keys_view OWNER TO ledgerline_owner;

--
-- Name: VIEW processor_operation_keys_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.processor_operation_keys_view IS 'Published by the payments module: the processor key of each confirmed capture and refund.';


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
-- Name: processors_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.processors_view AS
 SELECT id,
    ledger_id,
    code,
    integration_id,
    receivable_account_id
   FROM ledger.processors p;


ALTER VIEW ledger.processors_view OWNER TO ledgerline_owner;

--
-- Name: VIEW processors_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.processors_view IS 'Published by the payments module: per-ledger processors and their receivable accounts.';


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
-- Name: reconciliation_breaks; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.reconciliation_breaks (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    currency character(3) NOT NULL,
    file_kind text NOT NULL,
    kind text NOT NULL,
    file_id uuid,
    line_id uuid,
    subject_type text NOT NULL,
    subject_id uuid,
    expected_minor bigint,
    actual_minor bigint,
    detail text,
    dedupe_key text NOT NULL,
    status text DEFAULT 'OPEN'::text NOT NULL,
    resolution text,
    resolution_note text,
    adjustment_transaction_id uuid,
    opened_at timestamp with time zone DEFAULT now() NOT NULL,
    resolved_at timestamp with time zone,
    resolved_by_api_key_id uuid,
    CONSTRAINT reconciliation_breaks_auto_timing CHECK (((resolution IS DISTINCT FROM 'AUTO_TIMING'::text) OR (kind = 'TIMING'::text))),
    CONSTRAINT reconciliation_breaks_dedupe_length CHECK (((length(dedupe_key) >= 1) AND (length(dedupe_key) <= 200))),
    CONSTRAINT reconciliation_breaks_detail CHECK (((detail IS NULL) OR (length(detail) <= 500))),
    CONSTRAINT reconciliation_breaks_file_kind CHECK ((file_kind = ANY (ARRAY['SETTLEMENT_REPORT'::text, 'PAYOUT_STATUS'::text, 'BANK_STATEMENT'::text]))),
    CONSTRAINT reconciliation_breaks_kind CHECK ((((file_kind = 'SETTLEMENT_REPORT'::text) AND (kind = ANY (ARRAY['MISSING_IN_REPORT'::text, 'UNEXPECTED_IN_REPORT'::text, 'DUPLICATE_IN_REPORT'::text, 'AMOUNT_MISMATCH'::text, 'FEE_MISMATCH'::text, 'CURRENCY_MISMATCH'::text, 'TIMING'::text]))) OR ((file_kind = 'PAYOUT_STATUS'::text) AND (kind = ANY (ARRAY['AMOUNT_MISMATCH'::text, 'MISSING_IN_STATUS'::text, 'UNEXPECTED_IN_STATUS'::text, 'DUPLICATE_IN_STATUS'::text, 'OUTCOME_CONFLICT'::text]))) OR ((file_kind = 'BANK_STATEMENT'::text) AND (kind = ANY (ARRAY['MISSING_DEPOSIT'::text, 'DEPOSIT_AMOUNT_MISMATCH'::text, 'DEPOSIT_SPLIT'::text, 'MISSING_PAYOUT_DEBIT'::text, 'PAYOUT_AMOUNT_MISMATCH'::text, 'PAYOUT_NOT_PAID'::text, 'UNEXPECTED_CREDIT'::text, 'UNEXPECTED_DEBIT'::text, 'UNEXPLAINED_FEE'::text, 'DUPLICATE_LINE'::text, 'CASH_BALANCE_DIFFERENCE'::text]))))),
    CONSTRAINT reconciliation_breaks_note CHECK (((resolution_note IS NULL) OR ((length(resolution_note) >= 1) AND (length(resolution_note) <= 500)))),
    CONSTRAINT reconciliation_breaks_resolution CHECK (((resolution IS NULL) OR (resolution = ANY (ARRAY['AUTO_TIMING'::text, 'MATCHED_LATER'::text, 'WRITTEN_OFF'::text, 'EXTERNAL_FIX'::text, 'FALSE_POSITIVE'::text])))),
    CONSTRAINT reconciliation_breaks_resolved CHECK (((status = 'OPEN'::text) = ((resolution IS NULL) AND (resolved_at IS NULL) AND (resolved_by_api_key_id IS NULL) AND (resolution_note IS NULL)))),
    CONSTRAINT reconciliation_breaks_status CHECK ((status = ANY (ARRAY['OPEN'::text, 'RESOLVED'::text]))),
    CONSTRAINT reconciliation_breaks_subject_type CHECK ((subject_type = ANY (ARRAY['SETTLEMENT_ITEM'::text, 'REPORT_LINE'::text, 'PAYOUT'::text, 'STATUS_LINE'::text, 'SETTLEMENT_BATCH'::text, 'STATEMENT_LINE'::text, 'BANK_CASH'::text]))),
    CONSTRAINT reconciliation_breaks_write_off CHECK (((NOT (resolution IS DISTINCT FROM 'WRITTEN_OFF'::text)) = (adjustment_transaction_id IS NOT NULL))),
    CONSTRAINT reconciliation_breaks_write_off_cash CHECK (((resolution IS DISTINCT FROM 'WRITTEN_OFF'::text) OR (file_kind = 'BANK_STATEMENT'::text)))
);


ALTER TABLE ledger.reconciliation_breaks OWNER TO ledgerline_owner;

--
-- Name: reconciliation_events; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.reconciliation_events (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    kind text NOT NULL,
    file_id uuid,
    break_id uuid,
    occurred_at timestamp with time zone NOT NULL,
    CONSTRAINT reconciliation_events_kind CHECK ((kind = ANY (ARRAY['FILE_INGESTED'::text, 'BREAK_OPENED'::text, 'BREAK_RESOLVED'::text]))),
    CONSTRAINT reconciliation_events_subject CHECK ((((kind = 'FILE_INGESTED'::text) AND (file_id IS NOT NULL) AND (break_id IS NULL)) OR ((kind <> 'FILE_INGESTED'::text) AND (break_id IS NOT NULL) AND (file_id IS NULL))))
);


ALTER TABLE ledger.reconciliation_events OWNER TO ledgerline_owner;

--
-- Name: reconciliation_expectations; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.reconciliation_expectations (
    subject_type text NOT NULL,
    subject_id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    currency character(3) NOT NULL,
    source text NOT NULL,
    file_id uuid NOT NULL,
    expected_on date NOT NULL,
    expected_minor bigint NOT NULL,
    status text DEFAULT 'PENDING'::text NOT NULL,
    break_id uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT reconciliation_expectations_break CHECK (((status = 'BREAK'::text) = (break_id IS NOT NULL))),
    CONSTRAINT reconciliation_expectations_status CHECK ((status = ANY (ARRAY['PENDING'::text, 'BREAK'::text, 'CLEARED'::text]))),
    CONSTRAINT reconciliation_expectations_subject_type CHECK ((subject_type = ANY (ARRAY['SETTLEMENT_ITEM'::text, 'BATCH_DEPOSIT'::text, 'PAYOUT_DEBIT'::text])))
);


ALTER TABLE ledger.reconciliation_expectations OWNER TO ledgerline_owner;

--
-- Name: reconciliation_settings; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.reconciliation_settings (
    ledger_id uuid NOT NULL,
    require_reconciled_settlement boolean DEFAULT false NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by_api_key_id uuid NOT NULL
);


ALTER TABLE ledger.reconciliation_settings OWNER TO ledgerline_owner;

--
-- Name: reconciliation_settings_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.reconciliation_settings_view AS
 SELECT ledger_id,
    require_reconciled_settlement
   FROM ledger.reconciliation_settings s;


ALTER VIEW ledger.reconciliation_settings_view OWNER TO ledgerline_owner;

--
-- Name: VIEW reconciliation_settings_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.reconciliation_settings_view IS 'Published by the reconciliation module: per-ledger reconciliation settings.';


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
-- Name: settlement_batches_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.settlement_batches_view AS
 SELECT id,
    integration_id,
    ledger_id,
    processor_id,
    currency,
    settlement_date,
    status,
    gross_minor,
    fee_minor,
    net_minor,
    item_count,
    settlement_transaction_id,
    closed_at
   FROM ledger.settlement_batches b;


ALTER VIEW ledger.settlement_batches_view OWNER TO ledgerline_owner;

--
-- Name: VIEW settlement_batches_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.settlement_batches_view IS 'Published by the settlement module: batches with their date, status and totals.';


--
-- Name: settlement_deposits_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.settlement_deposits_view AS
 SELECT matched_batch_id AS batch_id,
    id AS line_id,
    transaction_id,
    classified_at AS matched_at
   FROM ledger.bank_statement_lines l
  WHERE (matched_batch_id IS NOT NULL);


ALTER VIEW ledger.settlement_deposits_view OWNER TO ledgerline_owner;

--
-- Name: VIEW settlement_deposits_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.settlement_deposits_view IS 'Published by the reconciliation module: settlement batches whose bank deposit is matched.';


--
-- Name: settlement_items_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.settlement_items_view AS
 SELECT id,
    batch_id,
    kind,
    payment_id,
    refund_id,
    source_transaction_id,
    gross_minor,
    processor_fee_minor,
    net_minor
   FROM ledger.settlement_items i;


ALTER VIEW ledger.settlement_items_view OWNER TO ledgerline_owner;

--
-- Name: VIEW settlement_items_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.settlement_items_view IS 'Published by the settlement module: settlement items with their source and amounts.';


--
-- Name: settlement_report_lines; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.settlement_report_lines (
    id uuid NOT NULL,
    file_id uuid NOT NULL,
    line_no integer NOT NULL,
    settlement_date date NOT NULL,
    batch_reference text NOT NULL,
    processor_reference text NOT NULL,
    merchant_reference text NOT NULL,
    authorization_reference text NOT NULL,
    operation text NOT NULL,
    gross_minor bigint NOT NULL,
    fee_minor bigint NOT NULL,
    net_minor bigint NOT NULL,
    currency text NOT NULL,
    captured_at timestamp with time zone NOT NULL,
    classification text,
    matched_item_id uuid,
    classified_at timestamp with time zone,
    CONSTRAINT settlement_report_lines_classification CHECK (((classification IS NULL) OR (classification = ANY (ARRAY['MATCHED'::text, 'UNEXPECTED_IN_REPORT'::text, 'DUPLICATE_IN_REPORT'::text, 'AMOUNT_MISMATCH'::text, 'FEE_MISMATCH'::text, 'CURRENCY_MISMATCH'::text, 'TIMING'::text])))),
    CONSTRAINT settlement_report_lines_classified CHECK (((classification IS NULL) = (classified_at IS NULL))),
    CONSTRAINT settlement_report_lines_currency CHECK ((currency ~ '^[A-Z]{3}$'::text)),
    CONSTRAINT settlement_report_lines_line_no CHECK ((line_no > 0)),
    CONSTRAINT settlement_report_lines_match CHECK (((matched_item_id IS NOT NULL) = COALESCE((classification = ANY (ARRAY['MATCHED'::text, 'AMOUNT_MISMATCH'::text, 'FEE_MISMATCH'::text, 'CURRENCY_MISMATCH'::text, 'TIMING'::text])), false))),
    CONSTRAINT settlement_report_lines_net CHECK ((net_minor = (gross_minor - fee_minor))),
    CONSTRAINT settlement_report_lines_operation CHECK ((operation = ANY (ARRAY['CAPTURE'::text, 'REFUND'::text]))),
    CONSTRAINT settlement_report_lines_texts CHECK ((((length(batch_reference) >= 1) AND (length(batch_reference) <= 128)) AND ((length(processor_reference) >= 1) AND (length(processor_reference) <= 128)) AND ((length(merchant_reference) >= 1) AND (length(merchant_reference) <= 255)) AND ((length(authorization_reference) >= 1) AND (length(authorization_reference) <= 128))))
);


ALTER TABLE ledger.settlement_report_lines OWNER TO ledgerline_owner;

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
1	3	1	2026-12-26 20:20:39.848772	2026-12-26 20:20:39.86988	2026-12-26 20:20:40.049886	COMPLETED	COMPLETED		2026-12-26 20:20:40.0539
2	3	2	2026-12-26 20:20:40.575366	2026-12-26 20:20:40.58178	2026-12-26 20:20:40.77544	COMPLETED	COMPLETED		2026-12-26 20:20:40.779157
3	3	3	2026-12-26 20:20:40.891894	2026-12-26 20:20:40.897732	2026-12-26 20:20:40.991265	COMPLETED	COMPLETED		2026-12-26 20:20:40.994476
4	3	4	2026-12-26 20:20:41.059457	2026-12-26 20:20:41.064292	2026-12-26 20:20:41.279816	COMPLETED	COMPLETED		2026-12-26 20:20:41.284155
\.


--
-- Data for Name: batch_job_execution_context; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_execution_context (job_execution_id, short_context, serialized_context) FROM stdin;
1	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
2	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
3	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
4	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
\.


--
-- Data for Name: batch_job_execution_params; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_execution_params (job_execution_id, parameter_name, parameter_type, parameter_value, identifying) FROM stdin;
1	ledger	java.lang.String	e18904ce-15c9-44ea-a4a6-cfed39993e41	Y
1	principal	java.lang.String	00000000-0000-0000-0000-000000000000	N
1	integration	java.lang.String	SIM-A	Y
1	currency	java.lang.String	USD	Y
1	settlementDate	java.time.LocalDate	2026-12-28	Y
2	file	java.lang.String	c21ac112-f017-4023-b789-80a034c5acd3	Y
3	file	java.lang.String	07e19551-e986-44e8-96d5-3f09984ecf9b	Y
4	file	java.lang.String	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	Y
\.


--
-- Data for Name: batch_job_instance; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_instance (job_instance_id, version, job_name, job_key) FROM stdin;
1	0	settlementAssignmentJob	28b9d3113e00370d5308c16f16d9e4c9
2	0	inboundFileJob	0698e4c20a451b3ebf9b8222ecdd6355
3	0	inboundFileJob	8c73e6ae06a36dd50669a2b32eb0b797
4	0	inboundFileJob	fe0ba7e5f11b296dcd6db94a645253a3
\.


--
-- Data for Name: batch_step_execution; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution (step_execution_id, version, step_name, job_execution_id, create_time, start_time, end_time, status, commit_count, read_count, filter_count, write_count, read_skip_count, write_skip_count, process_skip_count, rollback_count, exit_code, exit_message, last_updated) FROM stdin;
8	4	reconcileFileStep	4	2026-12-26 20:20:41.111601	2026-12-26 20:20:41.115356	2026-12-26 20:20:41.26497	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 20:20:41.271889
1	4	assignItemsStep	1	2026-12-26 20:20:39.883339	2026-12-26 20:20:39.887628	2026-12-26 20:20:39.951518	COMPLETED	1	5	0	5	0	0	0	0	COMPLETED		2026-12-26 20:20:39.957515
2	4	closeBatchStep	1	2026-12-26 20:20:39.970988	2026-12-26 20:20:39.974676	2026-12-26 20:20:40.035944	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 20:20:40.042455
3	4	parseFileStep	2	2026-12-26 20:20:40.592848	2026-12-26 20:20:40.597848	2026-12-26 20:20:40.630925	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 20:20:40.637324
4	4	reconcileFileStep	2	2026-12-26 20:20:40.652045	2026-12-26 20:20:40.655795	2026-12-26 20:20:40.763151	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 20:20:40.768471
5	4	parseFileStep	3	2026-12-26 20:20:40.909335	2026-12-26 20:20:40.913157	2026-12-26 20:20:40.934127	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 20:20:40.939413
6	4	reconcileFileStep	3	2026-12-26 20:20:40.952474	2026-12-26 20:20:40.955815	2026-12-26 20:20:40.980979	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 20:20:40.985281
7	4	parseFileStep	4	2026-12-26 20:20:41.073894	2026-12-26 20:20:41.077424	2026-12-26 20:20:41.095462	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-26 20:20:41.099785
\.


--
-- Data for Name: batch_step_execution_context; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution_context (step_execution_id, short_context, serialized_context) FROM stdin;
1	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAAEdAAcc2V0dGxlYWJsZS5sYXN0VHJhbnNhY3Rpb25JZHQAJDZjZTM5Y2Y0LTExMDEtNGFjOS05MGYxLTY4ODYzNzJmZTFlMXQAGXNldHRsZWFibGUubGFzdFJlY29yZGVkQXR0ABsyMDI2LTEyLTI3VDAxOjIwOjM3LjE3MjU3MFp0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAOm9yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLml0ZW0uQ2h1bmtPcmllbnRlZFN0ZXB4	\N
6	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMTdkODFhMDRmYzB0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
2	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGdjb20ubGVkZ2VybGluZS5zZXR0bGVtZW50LmFwcGxpY2F0aW9uLlNldHRsZW1lbnRKb2JDb25maWd1cmF0aW9uJFNldHRsZW1lbnRDbG9zZVRhc2tsZXQkJFNwcmluZ0NHTElCJCQwdAANYmF0Y2gudmVyc2lvbnQABTYuMC43dAAOYmF0Y2guc3RlcFR5cGV0ADdvcmcuc3ByaW5nZnJhbWV3b3JrLmJhdGNoLmNvcmUuc3RlcC50YXNrbGV0LlRhc2tsZXRTdGVweA==	\N
3	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMTdkODE5ZjU5ZTh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
7	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMTdkODE5ZjU5ZTh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
4	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMTdkODFhMDRmYzB0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
5	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMTdkODE5ZjU5ZTh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
8	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMTdkODFhMDRmYzB0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
\.


--
-- Data for Name: account_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.account_balances (account_id, normal_balance, allow_negative, posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at) FROM stdin;
6f5732e1-772e-477d-bddb-404bc3193030	DEBIT	t	0	0	0	0	0	2026-12-27 01:20:34.938615+00
83607fdd-c9d5-44d7-893b-5a0cf849e55f	DEBIT	t	0	0	0	0	0	2026-12-27 01:20:35.270149+00
9753b8bf-ffb5-4d61-b415-a787685c8f25	DEBIT	t	10	0	0	0	1	2026-12-27 01:20:35.673529+00
86734fdd-eab9-4851-8df9-15bce67c6d29	CREDIT	t	31774	31774	0	800	16	2026-12-27 01:20:40.364118+00
fefd6eac-4787-4599-9212-6643ac4b6916	DEBIT	t	10238	10238	0	0	2	2026-12-27 01:20:41.120426+00
bfd275ed-722e-40a1-9f85-5707b610f2e4	CREDIT	f	25628	25628	0	0	4	2026-12-27 01:20:41.120426+00
2db53e4f-40f9-4eff-8811-9f6375dc85b3	DEBIT	t	700	0	0	0	1	2026-12-27 01:20:41.120426+00
858a9a38-3dd6-48db-a217-c11ee1abaa76	DEBIT	t	66739	17514	0	0	8	2026-12-27 01:20:41.394726+00
a5ec966e-437f-4ed7-8a1f-f4b78a0aa127	CREDIT	t	0	11	0	0	2	2026-12-27 01:20:41.394726+00
04fa8d4a-5eac-42d2-a7a9-fb62594034e3	CREDIT	t	0	900	0	300	6	2026-12-27 01:20:35.955863+00
8022b62d-b9d5-495c-ac24-4b4e437d955e	CREDIT	f	0	1084	0	0	1	2026-12-27 01:20:36.208736+00
7fcfcffc-0711-4692-bcaf-3e33e24e6483	DEBIT	t	1084	0	0	0	1	2026-12-27 01:20:36.208736+00
defdd9c6-2b0d-4752-8785-1588ebc67380	DEBIT	t	0	1000	0	0	1	2026-12-27 01:20:36.208736+00
c108b79c-f5ed-4fcf-8547-9c69d539a7aa	CREDIT	t	0	686	0	0	4	2026-12-27 01:20:37.785014+00
0db85067-527e-4e91-803f-b8cf6a0ad11c	CREDIT	f	9900	57500	1100	0	18	2026-12-27 01:20:38.143859+00
f7383bb0-8ed3-4e23-9744-b0c86a79018f	DEBIT	t	15500	15500	0	0	6	2026-12-27 01:20:39.984688+00
c2536d4d-3d5f-46dc-9fc7-d80b819e75e0	DEBIT	t	262	0	0	0	1	2026-12-27 01:20:39.984688+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
b1c7c836-c1f5-4e5c-88c9-07c40797f672	e18904ce-15c9-44ea-a4a6-cfed39993e41	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-27 01:20:34.938615+00	\N	\N
288dcd25-33bd-4dc5-a1a7-34b68bcebf71	e18904ce-15c9-44ea-a4a6-cfed39993e41	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-27 01:20:34.938615+00	\N	\N
80dd08be-055f-4253-a3f6-6aa0dc0928df	e18904ce-15c9-44ea-a4a6-cfed39993e41	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-27 01:20:35.997734+00	2026-12-27 01:20:36.068557+00	b8726818-4e3c-4374-98d2-976c750f4cb5
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
858a9a38-3dd6-48db-a217-c11ee1abaa76	e18904ce-15c9-44ea-a4a6-cfed39993e41	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-27 01:20:34.938615+00	BANK_CASH
6f5732e1-772e-477d-bddb-404bc3193030	e18904ce-15c9-44ea-a4a6-cfed39993e41	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-27 01:20:34.938615+00	\N
fefd6eac-4787-4599-9212-6643ac4b6916	e18904ce-15c9-44ea-a4a6-cfed39993e41	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-27 01:20:34.938615+00	SETTLEMENT_CLEARING
04fa8d4a-5eac-42d2-a7a9-fb62594034e3	e18904ce-15c9-44ea-a4a6-cfed39993e41	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-27 01:20:34.938615+00	\N
0db85067-527e-4e91-803f-b8cf6a0ad11c	e18904ce-15c9-44ea-a4a6-cfed39993e41	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-27 01:20:34.938615+00	\N
c108b79c-f5ed-4fcf-8547-9c69d539a7aa	e18904ce-15c9-44ea-a4a6-cfed39993e41	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-27 01:20:34.938615+00	FEE_REVENUE
defdd9c6-2b0d-4752-8785-1588ebc67380	e18904ce-15c9-44ea-a4a6-cfed39993e41	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-27 01:20:34.938615+00	FX_POSITION
a5ec966e-437f-4ed7-8a1f-f4b78a0aa127	e18904ce-15c9-44ea-a4a6-cfed39993e41	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-27 01:20:34.938615+00	\N
9753b8bf-ffb5-4d61-b415-a787685c8f25	e18904ce-15c9-44ea-a4a6-cfed39993e41	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-27 01:20:34.938615+00	\N
c2536d4d-3d5f-46dc-9fc7-d80b819e75e0	e18904ce-15c9-44ea-a4a6-cfed39993e41	PROCESSOR_FEE_EXPENSE	Processor fee expense	EXPENSE	DEBIT	USD	t	2026-12-27 01:20:34.938615+00	PROCESSOR_FEE_EXPENSE
bfd275ed-722e-40a1-9f85-5707b610f2e4	e18904ce-15c9-44ea-a4a6-cfed39993e41	PAYOUTS_IN_TRANSIT	Merchant payouts in transit	LIABILITY	CREDIT	USD	f	2026-12-27 01:20:34.938615+00	PAYOUTS_IN_TRANSIT
2db53e4f-40f9-4eff-8811-9f6375dc85b3	e18904ce-15c9-44ea-a4a6-cfed39993e41	BANK_FEE_EXPENSE	Bank fee expense	EXPENSE	DEBIT	USD	t	2026-12-27 01:20:34.938615+00	BANK_FEE_EXPENSE
86734fdd-eab9-4851-8df9-15bce67c6d29	e18904ce-15c9-44ea-a4a6-cfed39993e41	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-27 01:20:35.09164+00	\N
f7383bb0-8ed3-4e23-9744-b0c86a79018f	e18904ce-15c9-44ea-a4a6-cfed39993e41	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-27 01:20:35.223402+00	\N
83607fdd-c9d5-44d7-893b-5a0cf849e55f	e18904ce-15c9-44ea-a4a6-cfed39993e41	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-27 01:20:35.270149+00	\N
8022b62d-b9d5-495c-ac24-4b4e437d955e	e18904ce-15c9-44ea-a4a6-cfed39993e41	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-27 01:20:36.156561+00	\N
7fcfcffc-0711-4692-bcaf-3e33e24e6483	e18904ce-15c9-44ea-a4a6-cfed39993e41	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-27 01:20:36.175197+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-27 01:20:25.644245+00	2026-12-27 01:20:25.644245+00
b8726818-4e3c-4374-98d2-976c750f4cb5	test-84156faa-4f25-4dba-aadb-81158f5edd5e	\\xf6839e4ad6734d099babb75362f76814c2be81bfe8966a2dd957752146fb18ec	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-27 01:20:34.585702+00	\N
\.


--
-- Data for Name: balance_rebuilds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.balance_rebuilds (id, ledger_id, mode, requested_by_api_key_id, started_at, finished_at, accounts_checked, differences, repaired_accounts) FROM stdin;
\.


--
-- Data for Name: bank_statement_lines; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.bank_statement_lines (id, file_id, line_no, value_date, bank_reference, description, amount_minor, counterparty_reference, classification, matched_batch_id, matched_payout_id, transaction_id, late, classified_at) FROM stdin;
b98f4114-9ac8-475a-8365-28ab950a4af3	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	3	2026-12-27	FIX-1	SETTLEMENT	10238	STL:SIM-A:20261228	DEPOSIT_MATCHED	383b02a8-f92a-4264-9cba-89640c328fbd	\N	5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	f	2026-12-27 01:20:41.152381+00
c43b735a-fb00-49c4-b6ba-7d260c969833	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	4	2026-12-27	FIX-2	PAYOUT	-12814	PAYOUT:334770af-54b6-4948-9c10-d814c3363236	PAYOUT_MATCHED	\N	334770af-54b6-4948-9c10-d814c3363236	aeb7021a-d84b-45c0-b140-5071df85dcb8	f	2026-12-27 01:20:41.177435+00
311968d3-24a1-4c0b-93d9-d6b2a2c8598e	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	5	2026-12-27	FIX-3	SERVICE CHARGE	-700	FEE	FEE_MATCHED	\N	\N	c075f37d-9736-4834-945e-6d65a518e258	f	2026-12-27 01:20:41.198954+00
cd202e49-4395-4299-b384-7ea8ca12ffbe	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	6	2026-12-27	FIX-4	INTEREST	1	REF-FIXTURE	UNEXPECTED_CREDIT	\N	\N	\N	f	2026-12-27 01:20:41.202109+00
\.


--
-- Data for Name: business_calendars; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.business_calendars (code, time_zone, created_by_api_key_id, created_at) FROM stdin;
FIX-UTC	UTC	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.703926+00
\.


--
-- Data for Name: calendar_holidays; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.calendar_holidays (calendar_code, holiday_date, name, created_by_api_key_id, created_at) FROM stdin;
FIX-UTC	2027-12-27	Fixture holiday	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.748891+00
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
b8b854fd-dc80-4be1-82f6-9bfb2b769234	c74158e3-104e-4a10-82e1-b676ae0513e9	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	DEBIT	50000	POSTED	2026-12-27 01:20:35.376571+00	1	2026-12-27 01:20:35.35975+00
1436bc19-bbc1-4da2-a180-31ce1089896a	c74158e3-104e-4a10-82e1-b676ae0513e9	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	CREDIT	50000	POSTED	2026-12-27 01:20:35.376571+00	1	2026-12-27 01:20:35.35975+00
bc314a5c-50ec-45cc-b625-a710081eb8dc	4e12ee67-fd22-4e59-afce-10e74158655c	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	DEBIT	4000	POSTED	2026-12-27 01:20:35.558262+00	2	2026-12-27 01:20:35.552331+00
c3b8f7ae-47d6-4beb-9dae-7f927b9469ab	4e12ee67-fd22-4e59-afce-10e74158655c	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	CREDIT	4000	POSTED	2026-12-27 01:20:35.558262+00	2	2026-12-27 01:20:35.552331+00
e3d9a1b6-da78-476f-ae77-fe0c843124b2	e16fa63a-7f2d-4e28-b041-453f4a67c254	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	4000	POSTED	2026-12-27 01:20:35.624926+00	3	2026-12-27 01:20:35.61218+00
df254778-a8b9-4a4d-a9ea-ed783176b4f4	e16fa63a-7f2d-4e28-b041-453f4a67c254	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	CREDIT	4000	POSTED	2026-12-27 01:20:35.624926+00	3	2026-12-27 01:20:35.61218+00
f12c6976-fd05-4f81-8891-862f652bff63	29d1394f-a1d0-4754-8ed7-caff961c0740	e18904ce-15c9-44ea-a4a6-cfed39993e41	9753b8bf-ffb5-4d61-b415-a787685c8f25	USD	DEBIT	10	POSTED	2026-12-27 01:20:35.680287+00	1	2026-12-27 01:20:35.673529+00
58a3d2a0-780c-4f75-b4c2-e8e0828cf223	29d1394f-a1d0-4754-8ed7-caff961c0740	e18904ce-15c9-44ea-a4a6-cfed39993e41	a5ec966e-437f-4ed7-8a1f-f4b78a0aa127	USD	CREDIT	10	POSTED	2026-12-27 01:20:35.680287+00	1	2026-12-27 01:20:35.673529+00
b2f3b0f0-7fe4-4c1a-831a-48e8e9a2033f	23ed2b34-df94-4d42-8272-e2eead5704f7	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	1200	DISCARDED	2026-12-27 01:20:35.743703+00	4	2026-12-27 01:20:35.736115+00
72e4613f-2a80-4f1a-8efc-fc0a74142eeb	23ed2b34-df94-4d42-8272-e2eead5704f7	e18904ce-15c9-44ea-a4a6-cfed39993e41	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	CREDIT	1200	DISCARDED	2026-12-27 01:20:35.743703+00	1	2026-12-27 01:20:35.736115+00
312c12db-728a-4224-bc85-39d8b4f3718e	e1619f4b-eea1-470e-b6e6-8c08f0425278	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	900	POSTED	2026-12-27 01:20:35.821698+00	6	2026-12-27 01:20:35.816438+00
40b2e78c-9e1b-4aeb-ba6c-2b798f0b8139	e1619f4b-eea1-470e-b6e6-8c08f0425278	e18904ce-15c9-44ea-a4a6-cfed39993e41	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	CREDIT	900	POSTED	2026-12-27 01:20:35.821698+00	3	2026-12-27 01:20:35.816438+00
f69ec275-7448-4983-8a4f-d58e74482c3c	48e275eb-fe49-4ec4-8f8d-645945274354	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	700	DISCARDED	2026-12-27 01:20:35.889922+00	7	2026-12-27 01:20:35.88476+00
4a0c0c5c-b143-4e47-9f5e-e47dc0af5d84	48e275eb-fe49-4ec4-8f8d-645945274354	e18904ce-15c9-44ea-a4a6-cfed39993e41	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	CREDIT	700	DISCARDED	2026-12-27 01:20:35.889922+00	4	2026-12-27 01:20:35.88476+00
5a78353a-862c-4968-b6c0-4af3d64ee6a9	09d1794d-9f77-4193-81a7-122faafe5556	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	300	PENDING	2026-12-27 01:20:35.960503+00	9	2026-12-27 01:20:35.955863+00
d05828be-cf49-42f3-ac18-5e2626a7c0c8	09d1794d-9f77-4193-81a7-122faafe5556	e18904ce-15c9-44ea-a4a6-cfed39993e41	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	CREDIT	300	PENDING	2026-12-27 01:20:35.960503+00	6	2026-12-27 01:20:35.955863+00
4d63405b-378c-4a02-a6df-f5de11bb926f	dcd08c79-d452-4a8a-a748-0093edcf61c6	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-27 01:20:36.023094+00
146501de-3d9c-4b0d-a8dd-2cd8e26ca8d9	dcd08c79-d452-4a8a-a748-0093edcf61c6	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-27 01:20:36.023094+00
5f225e3a-222a-4809-9503-3d8a658ac686	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	1000	POSTED	2026-12-27 01:20:36.226512+00	11	2026-12-27 01:20:36.208736+00
9963b143-1cb0-48e4-bd8f-798c7a91ee79	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	e18904ce-15c9-44ea-a4a6-cfed39993e41	defdd9c6-2b0d-4752-8785-1588ebc67380	USD	CREDIT	1000	POSTED	2026-12-27 01:20:36.226512+00	1	2026-12-27 01:20:36.208736+00
9ce2b3b7-4be8-40df-a7f9-2e18d39b3539	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	e18904ce-15c9-44ea-a4a6-cfed39993e41	7fcfcffc-0711-4692-bcaf-3e33e24e6483	EUR	DEBIT	1084	POSTED	2026-12-27 01:20:36.226512+00	1	2026-12-27 01:20:36.208736+00
ca6741da-4040-407b-8ad2-bc4147ea08f4	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	e18904ce-15c9-44ea-a4a6-cfed39993e41	8022b62d-b9d5-495c-ac24-4b4e437d955e	EUR	CREDIT	1084	POSTED	2026-12-27 01:20:36.226512+00	1	2026-12-27 01:20:36.208736+00
2f7e6a3e-96e3-4c52-9d10-72495e93daad	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	e18904ce-15c9-44ea-a4a6-cfed39993e41	f7383bb0-8ed3-4e23-9744-b0c86a79018f	USD	DEBIT	10000	POSTED	2026-12-27 01:20:36.536877+00	1	2026-12-27 01:20:36.521241+00
91858932-8adb-41ec-84fb-61a45676a82c	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	9680	POSTED	2026-12-27 01:20:36.536877+00	1	2026-12-27 01:20:36.521241+00
a0f72801-0487-44fd-b903-30ec26f0ecab	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	e18904ce-15c9-44ea-a4a6-cfed39993e41	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	USD	CREDIT	320	POSTED	2026-12-27 01:20:36.536877+00	1	2026-12-27 01:20:36.521241+00
eb19276a-6a3b-4a2f-865e-5226e574f32d	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	DEBIT	3000	POSTED	2026-12-27 01:20:36.727859+00	2	2026-12-27 01:20:36.716251+00
917685a3-6b4d-4d70-b276-e58bab579a15	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	e18904ce-15c9-44ea-a4a6-cfed39993e41	f7383bb0-8ed3-4e23-9744-b0c86a79018f	USD	CREDIT	3000	POSTED	2026-12-27 01:20:36.727859+00	2	2026-12-27 01:20:36.716251+00
d432fe05-75ef-4472-897f-17afc96d42b3	98035145-185c-4391-aec3-274827f11494	e18904ce-15c9-44ea-a4a6-cfed39993e41	f7383bb0-8ed3-4e23-9744-b0c86a79018f	USD	DEBIT	2000	POSTED	2026-12-27 01:20:36.886719+00	3	2026-12-27 01:20:36.878505+00
c4ece0f5-698a-4837-994f-e195e8729346	98035145-185c-4391-aec3-274827f11494	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	1912	POSTED	2026-12-27 01:20:36.886719+00	3	2026-12-27 01:20:36.878505+00
2914ccbf-2c8e-459f-8778-b1fb804717b6	98035145-185c-4391-aec3-274827f11494	e18904ce-15c9-44ea-a4a6-cfed39993e41	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	USD	CREDIT	88	POSTED	2026-12-27 01:20:36.886719+00	2	2026-12-27 01:20:36.878505+00
128e2468-cbc3-4a3b-b123-5cbc4586b6e7	0a737c66-d1fc-4a31-905c-d87de0980191	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	DEBIT	2000	POSTED	2026-12-27 01:20:36.990428+00	4	2026-12-27 01:20:36.983362+00
b40b23aa-3e83-4d4f-b381-c0144e963161	0a737c66-d1fc-4a31-905c-d87de0980191	e18904ce-15c9-44ea-a4a6-cfed39993e41	f7383bb0-8ed3-4e23-9744-b0c86a79018f	USD	CREDIT	2000	POSTED	2026-12-27 01:20:36.990428+00	4	2026-12-27 01:20:36.983362+00
98bcaac2-b1ca-4b4b-84e9-ffaf58814ea8	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	e18904ce-15c9-44ea-a4a6-cfed39993e41	f7383bb0-8ed3-4e23-9744-b0c86a79018f	USD	DEBIT	3500	POSTED	2026-12-27 01:20:37.17257+00	5	2026-12-27 01:20:37.163498+00
ff4bd6db-2f87-4e69-8320-8d0e6386a0ed	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	3368	POSTED	2026-12-27 01:20:37.17257+00	5	2026-12-27 01:20:37.163498+00
78e444fa-40d4-494d-80ef-5bcda7819386	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	e18904ce-15c9-44ea-a4a6-cfed39993e41	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	USD	CREDIT	132	POSTED	2026-12-27 01:20:37.17257+00	3	2026-12-27 01:20:37.163498+00
5ae979eb-1f08-43cb-a67b-4ed680b0935c	2afc8849-6f48-4d02-ab1c-edd4bc52a09c	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	4000	DISCARDED	2026-12-27 01:20:37.748079+00	12	2026-12-27 01:20:37.727327+00
090f223a-99ea-4f04-8fc8-38fb6edc8a4f	2afc8849-6f48-4d02-ab1c-edd4bc52a09c	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	4000	DISCARDED	2026-12-27 01:20:37.748079+00	6	2026-12-27 01:20:37.727327+00
4f5ad94a-d595-4ff3-b3a0-64a744cfade9	7fb7a603-29de-4162-bd7a-c00a20780373	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	4000	POSTED	2026-12-27 01:20:37.796944+00	14	2026-12-27 01:20:37.785014+00
6eef2c98-1a22-4aec-b5b4-0a0a3bec3c63	7fb7a603-29de-4162-bd7a-c00a20780373	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	4000	POSTED	2026-12-27 01:20:37.796944+00	8	2026-12-27 01:20:37.785014+00
dd26aad4-15a2-44c6-8a6a-e8e592530779	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	DEBIT	146	POSTED	2026-12-27 01:20:37.789119+00	9	2026-12-27 01:20:37.785014+00
947f8afc-44a2-4faf-8750-a31410fe17ca	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	e18904ce-15c9-44ea-a4a6-cfed39993e41	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	USD	CREDIT	146	POSTED	2026-12-27 01:20:37.789119+00	4	2026-12-27 01:20:37.785014+00
674f29f1-bb32-4675-bfe5-ed4cb451ccf8	b03cdabb-41da-4e03-9c0a-0efdb7776e13	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	DEBIT	1000	POSTED	2026-12-27 01:20:37.927775+00	10	2026-12-27 01:20:37.918282+00
a0e25ded-3bd2-4e4d-bc5e-1c2677fe9779	b03cdabb-41da-4e03-9c0a-0efdb7776e13	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	CREDIT	1000	POSTED	2026-12-27 01:20:37.927775+00	15	2026-12-27 01:20:37.918282+00
eee4c801-63dc-46ed-a90d-b5244c23c335	094e7734-e60d-43cc-9118-fe1c4ff20153	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	800	PENDING	2026-12-27 01:20:38.008225+00	16	2026-12-27 01:20:37.99306+00
a482adc8-5aad-4d86-9980-9dabe9b6358f	094e7734-e60d-43cc-9118-fe1c4ff20153	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	800	PENDING	2026-12-27 01:20:38.008225+00	11	2026-12-27 01:20:37.99306+00
d870807f-9de2-4019-a3ac-22585221d7b3	3a581eb1-f5b8-40c3-b6f1-b21f95a4f292	e18904ce-15c9-44ea-a4a6-cfed39993e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	DEBIT	600	DISCARDED	2026-12-27 01:20:38.080386+00	17	2026-12-27 01:20:38.067514+00
12196a1e-6b7c-4f93-bcd9-0a5f55037b2d	3a581eb1-f5b8-40c3-b6f1-b21f95a4f292	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	600	DISCARDED	2026-12-27 01:20:38.080386+00	12	2026-12-27 01:20:38.067514+00
e2c2d34e-845b-41a2-9632-dad38ae34cdb	fdc6bbaf-bb43-4592-becf-f8c319d71d6e	e18904ce-15c9-44ea-a4a6-cfed39993e41	f7383bb0-8ed3-4e23-9744-b0c86a79018f	USD	CREDIT	10500	POSTED	2026-12-27 01:20:40.001484+00	6	2026-12-27 01:20:39.984688+00
85f0b8bb-1036-4dd5-9c5c-75eab56d2024	fdc6bbaf-bb43-4592-becf-f8c319d71d6e	e18904ce-15c9-44ea-a4a6-cfed39993e41	fefd6eac-4787-4599-9212-6643ac4b6916	USD	DEBIT	10238	POSTED	2026-12-27 01:20:40.001484+00	1	2026-12-27 01:20:39.984688+00
ad24c0b0-6938-4c99-9397-7e3db6c73186	fdc6bbaf-bb43-4592-becf-f8c319d71d6e	e18904ce-15c9-44ea-a4a6-cfed39993e41	c2536d4d-3d5f-46dc-9fc7-d80b819e75e0	USD	DEBIT	262	POSTED	2026-12-27 01:20:40.001484+00	1	2026-12-27 01:20:39.984688+00
9a39f65f-876f-4115-a841-1d98ef6c4d5f	7bedfad0-8ce9-497d-b5c7-55232b8def89	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	DEBIT	12814	POSTED	2026-12-27 01:20:40.135198+00	14	2026-12-27 01:20:40.102343+00
90b667a6-a5ee-4819-8f45-1c00c028bc9a	7bedfad0-8ce9-497d-b5c7-55232b8def89	e18904ce-15c9-44ea-a4a6-cfed39993e41	bfd275ed-722e-40a1-9f85-5707b610f2e4	USD	CREDIT	12814	POSTED	2026-12-27 01:20:40.135198+00	1	2026-12-27 01:20:40.102343+00
88f52c45-5305-43d1-a2ef-95148c26d995	a150728c-2f0f-4455-9f2a-90248c430a67	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	CREDIT	12814	POSTED	2026-12-27 01:20:40.290462+00	15	2026-12-27 01:20:40.287113+00
2408ede1-b106-4280-aa6e-1e6ea249054f	a150728c-2f0f-4455-9f2a-90248c430a67	e18904ce-15c9-44ea-a4a6-cfed39993e41	bfd275ed-722e-40a1-9f85-5707b610f2e4	USD	DEBIT	12814	POSTED	2026-12-27 01:20:40.290462+00	2	2026-12-27 01:20:40.287113+00
3e371b29-039a-4369-905e-b0a8134b168d	01de40af-691c-4cc5-8c3c-1ce26a87d54e	e18904ce-15c9-44ea-a4a6-cfed39993e41	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	DEBIT	12814	POSTED	2026-12-27 01:20:40.379691+00	16	2026-12-27 01:20:40.364118+00
3dc0116b-d9fb-473b-a65e-470b28fa3aec	01de40af-691c-4cc5-8c3c-1ce26a87d54e	e18904ce-15c9-44ea-a4a6-cfed39993e41	bfd275ed-722e-40a1-9f85-5707b610f2e4	USD	CREDIT	12814	POSTED	2026-12-27 01:20:40.379691+00	3	2026-12-27 01:20:40.364118+00
e07f001f-2944-44a0-b6f0-e46e7438484d	5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	DEBIT	10238	POSTED	2026-12-27 01:20:41.133741+00	5	2026-12-27 01:20:41.120426+00
2bea6694-b02d-4bba-bed3-5d27e8ed62b8	5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	e18904ce-15c9-44ea-a4a6-cfed39993e41	fefd6eac-4787-4599-9212-6643ac4b6916	USD	CREDIT	10238	POSTED	2026-12-27 01:20:41.133741+00	2	2026-12-27 01:20:41.120426+00
f1479798-e4e8-4e42-bb5d-f1fc3b63c89c	aeb7021a-d84b-45c0-b140-5071df85dcb8	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	CREDIT	12814	POSTED	2026-12-27 01:20:41.1623+00	6	2026-12-27 01:20:41.120426+00
e8845f74-5d91-4b81-9826-039281b28f5a	aeb7021a-d84b-45c0-b140-5071df85dcb8	e18904ce-15c9-44ea-a4a6-cfed39993e41	bfd275ed-722e-40a1-9f85-5707b610f2e4	USD	DEBIT	12814	POSTED	2026-12-27 01:20:41.1623+00	4	2026-12-27 01:20:41.120426+00
b401634c-59e3-4f30-bf90-3b2b33f60409	c075f37d-9736-4834-945e-6d65a518e258	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	CREDIT	700	POSTED	2026-12-27 01:20:41.183868+00	7	2026-12-27 01:20:41.120426+00
12b14c4f-f018-4556-9392-3b4b48a7d73d	c075f37d-9736-4834-945e-6d65a518e258	e18904ce-15c9-44ea-a4a6-cfed39993e41	2db53e4f-40f9-4eff-8811-9f6375dc85b3	USD	DEBIT	700	POSTED	2026-12-27 01:20:41.183868+00	1	2026-12-27 01:20:41.120426+00
99405a78-6e47-4ce5-8c28-e759d2372a90	e53e171f-7220-4cd2-8fca-c6472e8929d1	e18904ce-15c9-44ea-a4a6-cfed39993e41	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	DEBIT	1	POSTED	2026-12-27 01:20:41.4029+00	8	2026-12-27 01:20:41.394726+00
5be050e1-795f-48b8-8909-d9d462a19e6a	e53e171f-7220-4cd2-8fca-c6472e8929d1	e18904ce-15c9-44ea-a4a6-cfed39993e41	a5ec966e-437f-4ed7-8a1f-f4b78a0aa127	USD	CREDIT	1	POSTED	2026-12-27 01:20:41.4029+00	2	2026-12-27 01:20:41.394726+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-26 20:20:25.354022	27	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-26 20:20:25.432551	14	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-26 20:20:25.473157	57	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-26 20:20:25.560891	25	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-26 20:20:25.609599	6	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-26 20:20:25.635115	21	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-26 20:20:25.673974	25	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-26 20:20:25.717206	13	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-26 20:20:25.748289	22	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-26 20:20:25.788876	88	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-26 20:20:25.89981	45	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-26 20:20:25.966495	14	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-26 20:20:25.996326	4	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-26 20:20:26.014116	39	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-26 20:20:26.074042	113	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-26 20:20:26.22017	17	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-26 20:20:26.252295	15	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-26 20:20:26.282958	56	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-26 20:20:26.358675	26	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-26 20:20:26.399842	33	t
21	21	processor integrations	SQL	V21__processor_integrations.sql	1628882992	ledgerline_owner	2026-12-26 20:20:26.455862	34	t
22	22	transactional outbox	SQL	V22__transactional_outbox.sql	1325958976	ledgerline_owner	2026-12-26 20:20:26.504016	30	t
23	23	event consumers	SQL	V23__event_consumers.sql	-848130060	ledgerline_owner	2026-12-26 20:20:26.549212	53	t
24	24	merchant webhooks	SQL	V24__merchant_webhooks.sql	-1999924359	ledgerline_owner	2026-12-26 20:20:26.617673	73	t
25	25	webhook attempt cap	SQL	V25__webhook_attempt_cap.sql	-140314948	ledgerline_owner	2026-12-26 20:20:26.731527	15	t
26	26	settlement	SQL	V26__settlement.sql	383661700	ledgerline_owner	2026-12-26 20:20:26.759611	106	t
27	27	merchant payouts	SQL	V27__merchant_payouts.sql	-293533510	ledgerline_owner	2026-12-26 20:20:26.885661	116	t
28	28	payout destination status	SQL	V28__payout_destination_status.sql	-334419274	ledgerline_owner	2026-12-26 20:20:27.024951	14	t
29	29	payout integrity incidents	SQL	V29__payout_integrity_incidents.sql	-1529588337	ledgerline_owner	2026-12-26 20:20:27.051826	11	t
30	30	module read views	SQL	V30__module_read_views.sql	-306303557	ledgerline_owner	2026-12-26 20:20:27.075038	20	t
31	31	reconciliation	SQL	V31__reconciliation.sql	-1890208807	ledgerline_owner	2026-12-26 20:20:27.107474	148	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
78a9f90a-3046-43ca-8923-c3ac11577e05	e18904ce-15c9-44ea-a4a6-cfed39993e41	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	0db85067-527e-4e91-803f-b8cf6a0ad11c	8022b62d-b9d5-495c-ac24-4b4e437d955e	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.208736+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
12988a2a-e390-4c73-95aa-fc4ef5146e50	e18904ce-15c9-44ea-a4a6-cfed39993e41	23ed2b34-df94-4d42-8272-e2eead5704f7	0db85067-527e-4e91-803f-b8cf6a0ad11c	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	1200	CAPTURED	900	e1619f4b-eea1-470e-b6e6-8c08f0425278	2026-12-28 01:20:35.702292+00	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:35.736115+00	2026-12-27 01:20:35.816438+00	\N
f9e26bc8-7feb-408c-98e8-271762ed4305	e18904ce-15c9-44ea-a4a6-cfed39993e41	48e275eb-fe49-4ec4-8f8d-645945274354	0db85067-527e-4e91-803f-b8cf6a0ad11c	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	700	RELEASED	\N	\N	2026-12-28 01:20:35.871023+00	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:35.88476+00	2026-12-27 01:20:35.925481+00	\N
54e59a9a-6f34-4513-8ca8-5f970a3d194d	e18904ce-15c9-44ea-a4a6-cfed39993e41	09d1794d-9f77-4193-81a7-122faafe5556	0db85067-527e-4e91-803f-b8cf6a0ad11c	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	300	AUTHORIZED	\N	\N	2026-12-28 01:20:35.94424+00	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	2026-12-27 01:20:35.955863+00	\N	\N
bd5091d0-d41a-4702-9fcc-39b73c9ddc7a	e18904ce-15c9-44ea-a4a6-cfed39993e41	2afc8849-6f48-4d02-ab1c-edd4bc52a09c	0db85067-527e-4e91-803f-b8cf6a0ad11c	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	4000	CAPTURED	4000	7fb7a603-29de-4162-bd7a-c00a20780373	2027-01-03 01:20:37.745373+00	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.727327+00	2026-12-27 01:20:37.785014+00	PAYMENTS
8f764e39-fe8f-43da-b265-7befd1c9bdf1	e18904ce-15c9-44ea-a4a6-cfed39993e41	094e7734-e60d-43cc-9118-fe1c4ff20153	0db85067-527e-4e91-803f-b8cf6a0ad11c	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	800	AUTHORIZED	\N	\N	2027-01-03 01:20:38.006104+00	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	2026-12-27 01:20:37.99306+00	\N	PAYMENTS
2d0e6056-7b84-4995-8adc-6e8ecfce5ef8	e18904ce-15c9-44ea-a4a6-cfed39993e41	3a581eb1-f5b8-40c3-b6f1-b21f95a4f292	0db85067-527e-4e91-803f-b8cf6a0ad11c	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	600	RELEASED	\N	\N	2027-01-03 01:20:38.080386+00	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:38.067514+00	2026-12-27 01:20:38.143859+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
b8726818-4e3c-4374-98d2-976c750f4cb5	fb9187e8-2a95-47a3-b509-bf37f20bca77	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\x56efd6dc45be28f35506c71a7745a85b4730513897fd97a0dc34d1fa99f2ddae	c74158e3-104e-4a10-82e1-b676ae0513e9	201	{"id":"c74158e3-104e-4a10-82e1-b676ae0513e9","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T01:20:35.376571Z","createdAt":"2026-12-27T01:20:35.359750Z","bookingSeq":1,"createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"c74158e3-104e-4a10-82e1-b676ae0513e9","accountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T01:20:35.376571Z"},{"transactionId":"c74158e3-104e-4a10-82e1-b676ae0513e9","accountId":"858a9a38-3dd6-48db-a217-c11ee1abaa76","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T01:20:35.376571Z"}]}	2026-12-27 01:20:35.35975+00	2026-12-27 01:20:35.35975+00	POST_TRANSACTION	TRANSACTION	c74158e3-104e-4a10-82e1-b676ae0513e9	/v1/transactions/c74158e3-104e-4a10-82e1-b676ae0513e9
b8726818-4e3c-4374-98d2-976c750f4cb5	c20eb668-bdff-4c9d-8dc7-b747e04fdac1	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\x57546ff8a255fff5cc16d1918adb905b3c122baab3e86f2443564aa5a56d0839	4e12ee67-fd22-4e59-afce-10e74158655c	201	{"id":"4e12ee67-fd22-4e59-afce-10e74158655c","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T01:20:35.558262Z","createdAt":"2026-12-27T01:20:35.552331Z","bookingSeq":2,"createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"4e12ee67-fd22-4e59-afce-10e74158655c","accountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-27T01:20:35.558262Z"},{"transactionId":"4e12ee67-fd22-4e59-afce-10e74158655c","accountId":"858a9a38-3dd6-48db-a217-c11ee1abaa76","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-27T01:20:35.558262Z"}]}	2026-12-27 01:20:35.552331+00	2026-12-27 01:20:35.552331+00	POST_TRANSACTION	TRANSACTION	4e12ee67-fd22-4e59-afce-10e74158655c	/v1/transactions/4e12ee67-fd22-4e59-afce-10e74158655c
b8726818-4e3c-4374-98d2-976c750f4cb5	ee8657e7-ea7e-44cb-8895-62836776ddc5	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\x5a87097754c1c8965d4cf9f97122dcfab9ce77e49b6c523c602c00062cc46d08	e16fa63a-7f2d-4e28-b041-453f4a67c254	201	{"id":"e16fa63a-7f2d-4e28-b041-453f4a67c254","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","status":"POSTED","kind":"REVERSAL","description":"Reversal of 4e12ee67-fd22-4e59-afce-10e74158655c","externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T01:20:35.624926Z","createdAt":"2026-12-27T01:20:35.612180Z","bookingSeq":3,"createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","reversesTransactionId":"4e12ee67-fd22-4e59-afce-10e74158655c","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"e16fa63a-7f2d-4e28-b041-453f4a67c254","accountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-27T01:20:35.624926Z"},{"transactionId":"e16fa63a-7f2d-4e28-b041-453f4a67c254","accountId":"858a9a38-3dd6-48db-a217-c11ee1abaa76","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-27T01:20:35.624926Z"}]}	2026-12-27 01:20:35.61218+00	2026-12-27 01:20:35.61218+00	REVERSE_TRANSACTION	TRANSACTION	e16fa63a-7f2d-4e28-b041-453f4a67c254	/v1/transactions/e16fa63a-7f2d-4e28-b041-453f4a67c254
b8726818-4e3c-4374-98d2-976c750f4cb5	5b538904-d470-4b86-9d84-2838d5120510	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\xa9128995070726c8643b817bdfce7b110a0a4e1d297f431f4340629999aa6190	29d1394f-a1d0-4754-8ed7-caff961c0740	201	{"id":"29d1394f-a1d0-4754-8ed7-caff961c0740","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T01:20:35.680287Z","createdAt":"2026-12-27T01:20:35.673529Z","bookingSeq":4,"createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","reversesTransactionId":null,"adjustsTransactionId":"4e12ee67-fd22-4e59-afce-10e74158655c","reason":"bank fee correction","entries":[{"transactionId":"29d1394f-a1d0-4754-8ed7-caff961c0740","accountId":"9753b8bf-ffb5-4d61-b415-a787685c8f25","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T01:20:35.680287Z"},{"transactionId":"29d1394f-a1d0-4754-8ed7-caff961c0740","accountId":"a5ec966e-437f-4ed7-8a1f-f4b78a0aa127","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T01:20:35.680287Z"}]}	2026-12-27 01:20:35.673529+00	2026-12-27 01:20:35.673529+00	POST_TRANSACTION	TRANSACTION	29d1394f-a1d0-4754-8ed7-caff961c0740	/v1/transactions/29d1394f-a1d0-4754-8ed7-caff961c0740
b8726818-4e3c-4374-98d2-976c750f4cb5	76c27233-1891-4976-8f13-dcd92ae6b964	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\xd6a9ca76e0a2999062ab282ab96d6f9ceb512963656412cd1e2d308db4b3f02a	23ed2b34-df94-4d42-8272-e2eead5704f7	201	{"id":"12988a2a-e390-4c73-95aa-fc4ef5146e50","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","state":"AUTHORIZED","sourceAccountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","destinationAccountId":"04fa8d4a-5eac-42d2-a7a9-fb62594034e3","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"23ed2b34-df94-4d42-8272-e2eead5704f7","captureTransactionId":null,"expiresAt":"2026-12-28T01:20:35.702292Z","createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","closedBy":null,"createdAt":"2026-12-27T01:20:35.736115Z","closedAt":null}	2026-12-27 01:20:35.736115+00	2026-12-27 01:20:35.736115+00	AUTHORIZE_HOLD	HOLD	12988a2a-e390-4c73-95aa-fc4ef5146e50	/v1/holds/12988a2a-e390-4c73-95aa-fc4ef5146e50
b8726818-4e3c-4374-98d2-976c750f4cb5	da3b9412-cb0f-47d9-ba8a-f9cb6c3b00d1	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\xa3ec070114d29b797e4e8ef01a2b844107100ba313503ebe82dc428c729dbfa5	e1619f4b-eea1-470e-b6e6-8c08f0425278	200	{"id":"12988a2a-e390-4c73-95aa-fc4ef5146e50","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","state":"CAPTURED","sourceAccountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","destinationAccountId":"04fa8d4a-5eac-42d2-a7a9-fb62594034e3","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"23ed2b34-df94-4d42-8272-e2eead5704f7","captureTransactionId":"e1619f4b-eea1-470e-b6e6-8c08f0425278","expiresAt":"2026-12-28T01:20:35.702292Z","createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","closedBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","createdAt":"2026-12-27T01:20:35.736115Z","closedAt":"2026-12-27T01:20:35.816438Z"}	2026-12-27 01:20:35.816438+00	2026-12-27 01:20:35.816438+00	CAPTURE_HOLD	HOLD	12988a2a-e390-4c73-95aa-fc4ef5146e50	/v1/holds/12988a2a-e390-4c73-95aa-fc4ef5146e50
b8726818-4e3c-4374-98d2-976c750f4cb5	d4c6a838-5e54-49af-916c-cfce3d4c9562	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\xbb63b149a173009f34a797133f757dfbb3b465cd1b5a5be61ebdfdc2963f705f	48e275eb-fe49-4ec4-8f8d-645945274354	201	{"id":"f9e26bc8-7feb-408c-98e8-271762ed4305","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","state":"AUTHORIZED","sourceAccountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","destinationAccountId":"04fa8d4a-5eac-42d2-a7a9-fb62594034e3","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"48e275eb-fe49-4ec4-8f8d-645945274354","captureTransactionId":null,"expiresAt":"2026-12-28T01:20:35.871023Z","createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","closedBy":null,"createdAt":"2026-12-27T01:20:35.884760Z","closedAt":null}	2026-12-27 01:20:35.88476+00	2026-12-27 01:20:35.88476+00	AUTHORIZE_HOLD	HOLD	f9e26bc8-7feb-408c-98e8-271762ed4305	/v1/holds/f9e26bc8-7feb-408c-98e8-271762ed4305
b8726818-4e3c-4374-98d2-976c750f4cb5	0b722240-44d9-4786-9bc3-a8d2bc1fa98f	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\x5651ef364e28ea1c3439d745f07c114bf15286aec42dd1f1cc021133db8e5a4f	\N	200	{"id":"f9e26bc8-7feb-408c-98e8-271762ed4305","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","state":"RELEASED","sourceAccountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","destinationAccountId":"04fa8d4a-5eac-42d2-a7a9-fb62594034e3","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"48e275eb-fe49-4ec4-8f8d-645945274354","captureTransactionId":null,"expiresAt":"2026-12-28T01:20:35.871023Z","createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","closedBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","createdAt":"2026-12-27T01:20:35.884760Z","closedAt":"2026-12-27T01:20:35.925481Z"}	2026-12-27 01:20:35.925481+00	2026-12-27 01:20:35.925481+00	RELEASE_HOLD	HOLD	f9e26bc8-7feb-408c-98e8-271762ed4305	/v1/holds/f9e26bc8-7feb-408c-98e8-271762ed4305
b8726818-4e3c-4374-98d2-976c750f4cb5	f20faee3-cdf2-4d29-9392-1b5c28485a8d	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\x1729da8586cacbefd1bbc4628327d5c61b02a250012425d06f55f842974d0cfd	09d1794d-9f77-4193-81a7-122faafe5556	201	{"id":"54e59a9a-6f34-4513-8ca8-5f970a3d194d","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","state":"AUTHORIZED","sourceAccountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","destinationAccountId":"04fa8d4a-5eac-42d2-a7a9-fb62594034e3","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"09d1794d-9f77-4193-81a7-122faafe5556","captureTransactionId":null,"expiresAt":"2026-12-28T01:20:35.944240Z","createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","closedBy":null,"createdAt":"2026-12-27T01:20:35.955863Z","closedAt":null}	2026-12-27 01:20:35.955863+00	2026-12-27 01:20:35.955863+00	AUTHORIZE_HOLD	HOLD	54e59a9a-6f34-4513-8ca8-5f970a3d194d	/v1/holds/54e59a9a-6f34-4513-8ca8-5f970a3d194d
b8726818-4e3c-4374-98d2-976c750f4cb5	f5c25126-6385-4024-b150-2ee5d9154403	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\xa63a93977c033da87048856be74027dc4e29bb9d9da5b177665215afe7ddb33b	dcd08c79-d452-4a8a-a748-0093edcf61c6	201	{"id":"dcd08c79-d452-4a8a-a748-0093edcf61c6","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-27T01:20:36.023094Z","bookingSeq":9,"createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"dcd08c79-d452-4a8a-a748-0093edcf61c6","accountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"dcd08c79-d452-4a8a-a748-0093edcf61c6","accountId":"858a9a38-3dd6-48db-a217-c11ee1abaa76","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-27 01:20:36.023094+00	2026-12-27 01:20:36.023094+00	POST_TRANSACTION	TRANSACTION	dcd08c79-d452-4a8a-a748-0093edcf61c6	/v1/transactions/dcd08c79-d452-4a8a-a748-0093edcf61c6
b8726818-4e3c-4374-98d2-976c750f4cb5	799fa1d0-c46c-49d9-8796-c4c73a3b6c7b	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\xcffa8992fb89afc0bbe22d29a96f02d2c88d44319597ef925e7ed6ec0463defd	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	201	{"id":"78a9f90a-3046-43ca-8923-c3ac11577e05","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","transactionId":"0b46ad70-291b-4ca7-8afa-f8030e9b2e41","sourceAccountId":"0db85067-527e-4e91-803f-b8cf6a0ad11c","targetAccountId":"8022b62d-b9d5-495c-ac24-4b4e437d955e","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","createdAt":"2026-12-27T01:20:36.208736Z"}	2026-12-27 01:20:36.208736+00	2026-12-27 01:20:36.208736+00	CONVERT_FX	FX_CONVERSION	78a9f90a-3046-43ca-8923-c3ac11577e05	/v1/fx-conversions/78a9f90a-3046-43ca-8923-c3ac11577e05
b8726818-4e3c-4374-98d2-976c750f4cb5	38a6893c-2068-4ab9-9588-b1d2426b6390	e18904ce-15c9-44ea-a4a6-cfed39993e41	\\x84313bbdf078c4b9e37238d4a42e87f44ebb6c94996805c44c6e82435fb09332	e53e171f-7220-4cd2-8fca-c6472e8929d1	201	{"id":"e53e171f-7220-4cd2-8fca-c6472e8929d1","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T01:20:41.402900Z","createdAt":"2026-12-27T01:20:41.394726Z","bookingSeq":29,"createdBy":"b8726818-4e3c-4374-98d2-976c750f4cb5","reversesTransactionId":null,"adjustsTransactionId":"5cd39d77-1ad5-4d40-b8a9-186861b7fd7c","reason":"unidentified bank credit","entries":[{"transactionId":"e53e171f-7220-4cd2-8fca-c6472e8929d1","accountId":"858a9a38-3dd6-48db-a217-c11ee1abaa76","direction":"DEBIT","amount":{"amount":"0.01","currency":"USD"},"status":"POSTED","accountVersion":8,"effectiveAt":"2026-12-27T01:20:41.402900Z"},{"transactionId":"e53e171f-7220-4cd2-8fca-c6472e8929d1","accountId":"a5ec966e-437f-4ed7-8a1f-f4b78a0aa127","direction":"CREDIT","amount":{"amount":"0.01","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-27T01:20:41.402900Z"}]}	2026-12-27 01:20:41.394726+00	2026-12-27 01:20:41.394726+00	POST_TRANSACTION	TRANSACTION	e53e171f-7220-4cd2-8fca-c6472e8929d1	/v1/transactions/e53e171f-7220-4cd2-8fca-c6472e8929d1
\.


--
-- Data for Name: inbound_files; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.inbound_files (id, kind, source, ledger_id, currency, business_date, format_version, sha256, file_name, size_bytes, content, line_count, total_minor, reference, payout_file_id, opening_balance_minor, closing_balance_minor, status, reject_reason, reject_detail, received_at, received_by_api_key_id, parsed_at, reconciled_at, rejected_at) FROM stdin;
c21ac112-f017-4023-b789-80a034c5acd3	SETTLEMENT_REPORT	SIM-A	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	2026-12-28	1	6c9a0e829e717344f6e7bdcfc20f9be1e6fc09e3ccab4c29f18a4b7af734a61f	settlement_report.csv	1365	\\x482c312c323032362d31322d32382c5553442c53494d2d5553442d32303236313232380a7265636f72645f747970652c736574746c656d656e745f646174652c62617463685f7265666572656e63652c70726f636573736f725f7265666572656e63652c6d65726368616e745f7265666572656e63652c617574686f72697a6174696f6e5f7265666572656e63652c6f7065726174696f6e2c67726f73735f6d696e6f722c6665655f6d696e6f722c6e65745f6d696e6f722c63757272656e63792c63617074757265645f61740a442c323032362d31322d32382c53494d2d5553442d32303236313232382c6361705f325f33303633393736333439333534653437306232333737316338643730363662642c7061795f37383536623532302d656566372d343364302d613039322d3862626630653166343037645f636170747572655f312c617574685f325f36643636613032663336633932653837613132366466323236363362366433362c434150545552452c31303030302c3136302c393834302c5553442c323032362d31322d32375430313a32303a33362e3531363530385a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c7265665f325f61623835616464336662343936633263356166326564613533636638333462372c7061795f37383536623532302d656566372d343364302d613039322d3862626630653166343037645f726566756e645f62643864643234652d613566332d346630652d396266372d6530303061353034656231375f312c617574685f325f36643636613032663336633932653837613132366466323236363362366433362c524546554e442c2d333030302c302c2d333030302c5553442c323032362d31322d32375430313a32303a33362e3731313730315a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c6361705f325f36376563633534323061666364636563383830353530616262383266313635612c7061795f33663633313338322d343864382d346332652d623332332d3233323437376538343637615f636170747572655f312c617574685f325f32313638333832613835323664643862613863343263396165383533363162382c434150545552452c323030302c34302c313936302c5553442c323032362d31322d32375430313a32303a33362e3837303935385a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c7265665f325f66653037623063376337356563316665353861613634316439646335373363302c7061795f33663633313338322d343864382d346332652d623332332d3233323437376538343637615f726566756e645f63353763336533652d633635392d346466662d393035632d6439393463653034366531375f312c617574685f325f32313638333832613835323664643862613863343263396165383533363162382c524546554e442c2d323137372c302c2d323137372c5553442c323032362d31322d32375430313a32303a33362e3938303138335a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c6361705f325f38656337343034393134383162316531343335363265386662653634373865352c7061795f39613064373864342d333431342d346362322d396138382d6438396461343336643631305f636170747572655f312c617574685f325f35323039666661393462366536643031656239386261323430356139633463652c434150545552452c333639392c36322c333633372c5553442c323032362d31322d32375430313a32303a33372e3136303238385a0a542c352c31303532322c3236322c31303236300a	5	10260	SIM-USD-20261228	\N	\N	\N	RECONCILED	\N	\N	2026-12-27 01:20:40.556761+00	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:40.606666+00	2026-12-27 01:20:40.746401+00	\N
07e19551-e986-44e8-96d5-3f09984ecf9b	PAYOUT_STATUS	SIMBANK	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	2026-12-29	LLPAYOUTSTATUS-1	e3c9b46314296a6b7772d69c21b0469f7e2e3ed7dee790fa8bb47f8e71a12858	payout_status.csv	270	\\x482c4c4c5041594f55545354415455532d312c30316365303135362d366464612d333763392d623931362d6561313261363366306462342c323032362d31322d32392c5553442c42414e4b5245462d464958545552450a7265636f72645f747970652c7061796f75745f69642c7374617475732c616d6f756e742c72657475726e5f726561736f6e0a442c33333437373061662d353462362d343934382d396331302d6438313463333336333233362c504149442c3132382e31342c0a542c312c3132382e31342c302e30302c353064303962386666303136616437633737373438353636623431356532613365343466343337636138316666373330333439353362303535353363333864300a	1	12814	BANKREF-FIXTURE	01ce0156-6dda-37c9-b916-ea12a63f0db4	\N	\N	RECONCILED	\N	\N	2026-12-27 01:20:40.87834+00	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:40.920169+00	2026-12-27 01:20:40.968404+00	\N
b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	BANK_STATEMENT	SIMBANK	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	2026-12-27	LLBANKSTMT-1	0a8c8edfd2421fa5644450a8f7ae904786872b34f861b88f9c7cfad58e16ad9e	bank_statement.csv	368	\\x482c4c4c42414e4b53544d542d312c4143432d312c323032362d31322d32372c5553442c3130303030300a7265636f72645f747970652c76616c75655f646174652c62616e6b5f7265666572656e63652c6465736372697074696f6e2c616d6f756e745f6d696e6f722c636f756e74657270617274795f7265666572656e63650a442c323032362d31322d32372c4649582d312c534554544c454d454e542c31303233382c53544c3a53494d2d413a32303236313232380a442c323032362d31322d32372c4649582d322c5041594f55542c2d31323831342c5041594f55543a33333437373061662d353462362d343934382d396331302d6438313463333336333233360a442c323032362d31322d32372c4649582d332c53455256494345204348415247452c2d3730302c4645450a442c323032362d31322d32372c4649582d342c494e5445524553542c312c5245462d464958545552450a542c342c31303233392c31333531342c39363732350a	4	-3275	ACC-1	\N	100000	96725	RECONCILED	\N	\N	2026-12-27 01:20:41.046089+00	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:41.08341+00	2026-12-27 01:20:41.234513+00	\N
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason) FROM stdin;
c74158e3-104e-4a10-82e1-b676ae0513e9	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	transfer	2026-12-27 01:20:35.376571+00	2026-12-27 01:20:35.35975+00	1	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	STANDARD	\N	\N	\N
4e12ee67-fd22-4e59-afce-10e74158655c	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	transfer	2026-12-27 01:20:35.558262+00	2026-12-27 01:20:35.552331+00	2	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	STANDARD	\N	\N	\N
e16fa63a-7f2d-4e28-b041-453f4a67c254	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Reversal of 4e12ee67-fd22-4e59-afce-10e74158655c	2026-12-27 01:20:35.624926+00	2026-12-27 01:20:35.61218+00	3	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	REVERSAL	4e12ee67-fd22-4e59-afce-10e74158655c	\N	\N
29d1394f-a1d0-4754-8ed7-caff961c0740	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	\N	2026-12-27 01:20:35.680287+00	2026-12-27 01:20:35.673529+00	4	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	ADJUSTMENT	\N	4e12ee67-fd22-4e59-afce-10e74158655c	bank fee correction
23ed2b34-df94-4d42-8272-e2eead5704f7	e18904ce-15c9-44ea-a4a6-cfed39993e41	ARCHIVED	\N	2026-12-27 01:20:35.743703+00	2026-12-27 01:20:35.736115+00	5	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
e1619f4b-eea1-470e-b6e6-8c08f0425278	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Capture of hold 12988a2a-e390-4c73-95aa-fc4ef5146e50	2026-12-27 01:20:35.821698+00	2026-12-27 01:20:35.816438+00	6	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_CAPTURE	\N	\N	\N
48e275eb-fe49-4ec4-8f8d-645945274354	e18904ce-15c9-44ea-a4a6-cfed39993e41	ARCHIVED	\N	2026-12-27 01:20:35.889922+00	2026-12-27 01:20:35.88476+00	7	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
09d1794d-9f77-4193-81a7-122faafe5556	e18904ce-15c9-44ea-a4a6-cfed39993e41	PENDING	\N	2026-12-27 01:20:35.960503+00	2026-12-27 01:20:35.955863+00	8	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
dcd08c79-d452-4a8a-a748-0093edcf61c6	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-27 01:20:36.023094+00	9	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	STANDARD	\N	\N	\N
0b46ad70-291b-4ca7-8afa-f8030e9b2e41	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	\N	2026-12-27 01:20:36.226512+00	2026-12-27 01:20:36.208736+00	10	b8726818-4e3c-4374-98d2-976c750f4cb5	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N
cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Capture of payment 7856b520-eef7-43d0-a092-8bbf0e1f407d	2026-12-27 01:20:36.536877+00	2026-12-27 01:20:36.521241+00	11	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
2b415837-f359-4f3c-bf63-07d4ee8cd1e4	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Refund bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17 of payment 7856b520-eef7-43d0-a092-8bbf0e1f407d	2026-12-27 01:20:36.727859+00	2026-12-27 01:20:36.716251+00	12	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	REFUND	\N	\N	\N
98035145-185c-4391-aec3-274827f11494	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Capture of payment 3f631382-48d8-4c2e-b323-232477e8467a	2026-12-27 01:20:36.886719+00	2026-12-27 01:20:36.878505+00	13	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
0a737c66-d1fc-4a31-905c-d87de0980191	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Refund c57c3e3e-c659-4dff-905c-d994ce046e17 of payment 3f631382-48d8-4c2e-b323-232477e8467a	2026-12-27 01:20:36.990428+00	2026-12-27 01:20:36.983362+00	14	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	REFUND	\N	\N	\N
6ce39cf4-1101-4ac9-90f1-6886372fe1e1	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Capture of payment 9a0d78d4-3414-4cb2-9a88-d89da436d610	2026-12-27 01:20:37.17257+00	2026-12-27 01:20:37.163498+00	15	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	PAYMENT_CAPTURE	\N	\N	\N
2afc8849-6f48-4d02-ab1c-edd4bc52a09c	e18904ce-15c9-44ea-a4a6-cfed39993e41	ARCHIVED	Payment ba40f7cc-7274-46eb-982b-d2bd6c0004ee	2026-12-27 01:20:37.748079+00	2026-12-27 01:20:37.727327+00	16	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
7fb7a603-29de-4162-bd7a-c00a20780373	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Capture of hold bd5091d0-d41a-4702-9fcc-39b73c9ddc7a	2026-12-27 01:20:37.796944+00	2026-12-27 01:20:37.785014+00	17	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_CAPTURE	\N	\N	\N
c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Fee of hold capture bd5091d0-d41a-4702-9fcc-39b73c9ddc7a	2026-12-27 01:20:37.789119+00	2026-12-27 01:20:37.785014+00	18	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	PAYMENT_FEE	\N	\N	\N
b03cdabb-41da-4e03-9c0a-0efdb7776e13	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Refund a3ffcbe5-2235-406c-b097-f662a25c3970 of payment ba40f7cc-7274-46eb-982b-d2bd6c0004ee	2026-12-27 01:20:37.927775+00	2026-12-27 01:20:37.918282+00	19	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	REFUND	\N	\N	\N
094e7734-e60d-43cc-9118-fe1c4ff20153	e18904ce-15c9-44ea-a4a6-cfed39993e41	PENDING	Payment 11aa49ec-36a6-4b8a-815a-c7c1ec4048da	2026-12-27 01:20:38.008225+00	2026-12-27 01:20:37.99306+00	20	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
3a581eb1-f5b8-40c3-b6f1-b21f95a4f292	e18904ce-15c9-44ea-a4a6-cfed39993e41	ARCHIVED	Payment fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	2026-12-27 01:20:38.080386+00	2026-12-27 01:20:38.067514+00	21	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N
fdc6bbaf-bb43-4592-becf-f8c319d71d6e	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Settlement SIM-A USD 2026-12-28	2026-12-27 01:20:40.001484+00	2026-12-27 01:20:39.984688+00	22	00000000-0000-0000-0000-000000000000	settlement:383b02a8-f92a-4264-9cba-89640c328fbd	\N	SETTLEMENT	\N	\N	\N
7bedfad0-8ce9-497d-b5c7-55232b8def89	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Payout to merchant M1 for 2026-12-28	2026-12-27 01:20:40.135198+00	2026-12-27 01:20:40.102343+00	23	00000000-0000-0000-0000-000000000000	payout:13509fed-4e5e-4fa6-bbdd-c950b0c063a4	\N	PAYOUT	\N	\N	\N
a150728c-2f0f-4455-9f2a-90248c430a67	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Payout 13509fed-4e5e-4fa6-bbdd-c950b0c063a4 returned	2026-12-27 01:20:40.290462+00	2026-12-27 01:20:40.287113+00	24	b8726818-4e3c-4374-98d2-976c750f4cb5	payout:13509fed-4e5e-4fa6-bbdd-c950b0c063a4	\N	PAYOUT_REVERSAL	\N	\N	\N
01de40af-691c-4cc5-8c3c-1ce26a87d54e	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Payout to merchant M1 for 2026-12-29	2026-12-27 01:20:40.379691+00	2026-12-27 01:20:40.364118+00	25	00000000-0000-0000-0000-000000000000	payout:334770af-54b6-4948-9c10-d814c3363236	\N	PAYOUT	\N	\N	\N
5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Bank line FIX-1 of 2026-12-27	2026-12-27 01:20:41.133741+00	2026-12-27 01:20:41.120426+00	26	b8726818-4e3c-4374-98d2-976c750f4cb5	bank-line:b98f4114-9ac8-475a-8365-28ab950a4af3	\N	BANK_DEPOSIT	\N	\N	\N
aeb7021a-d84b-45c0-b140-5071df85dcb8	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Bank line FIX-2 of 2026-12-27	2026-12-27 01:20:41.1623+00	2026-12-27 01:20:41.120426+00	27	b8726818-4e3c-4374-98d2-976c750f4cb5	bank-line:c43b735a-fb00-49c4-b6ba-7d260c969833	\N	PAYOUT_CLEARED	\N	\N	\N
c075f37d-9736-4834-945e-6d65a518e258	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	Bank line FIX-3 of 2026-12-27	2026-12-27 01:20:41.183868+00	2026-12-27 01:20:41.120426+00	28	b8726818-4e3c-4374-98d2-976c750f4cb5	bank-line:311968d3-24a1-4c0b-93d9-d6b2a2c8598e	\N	BANK_FEE	\N	\N	\N
e53e171f-7220-4cd2-8fca-c6472e8929d1	e18904ce-15c9-44ea-a4a6-cfed39993e41	POSTED	\N	2026-12-27 01:20:41.4029+00	2026-12-27 01:20:41.394726+00	29	b8726818-4e3c-4374-98d2-976c750f4cb5	\N	\N	ADJUSTMENT	\N	5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	unidentified bank credit
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger-ef34e701-4c5f-4af5-ad49-edb3617e1a60	USD	2026-12-27 01:20:34.938615+00
\.


--
-- Data for Name: merchant_activity; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchant_activity (projection_version, event_id, merchant_id, ledger_id, payment_id, aggregate_version, event_type, refund_id, refund_status, from_status, status, cause, method, amount_minor, captured_amount_minor, fee_minor, refund_amount_minor, refunded_minor, currency, occurred_at, applied_at) FROM stdin;
\.


--
-- Data for Name: merchant_payout_settings; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchant_payout_settings (merchant_id, ledger_id, currency, schedule, weekly_day, calendar_code, payout_lag_business_days, minimum_payout_minor, destination_token, destination_last4, payouts_enabled, wallet_hold_business_days, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at, destination_status, destination_invalidated_by_payout_id, destination_invalidated_at) FROM stdin;
a71a91f8-a119-44fb-acee-cc02d6f2e0e1	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	DAILY	\N	FIX-UTC	1	100	dtok_fixturefixturefixture001	4242	t	0	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:40.08739+00	2026-12-27 01:20:40.354843+00	VALID	\N	\N
\.


--
-- Data for Name: merchants; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchants (id, ledger_id, code, name, currency, payable_account_id, fee_bps, fee_fixed_minor, created_by_api_key_id, created_at) FROM stdin;
a71a91f8-a119-44fb-acee-cc02d6f2e0e1	e18904ce-15c9-44ea-a4a6-cfed39993e41	M1	Merchant one	USD	86734fdd-eab9-4851-8df9-15bce67c6d29	290	30	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:35.09164+00
\.


--
-- Data for Name: outbox_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.outbox_events (id, seq, aggregate_type, aggregate_id, aggregate_version, ledger_id, source_table, source_id, topic, partition_key, event_type, schema_subject, payload_json, created_at, published_at, publish_attempts, last_error) FROM stdin;
808521ff-9324-4a6b-a05b-05aa4d3ccca0	1	LEDGER_TRANSACTION	c74158e3-104e-4a10-82e1-b676ae0513e9	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	c74158e3-104e-4a10-82e1-b676ae0513e9	ledgerline.ledger.transactions	c74158e3-104e-4a10-82e1-b676ae0513e9	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "b8b854fd-dc80-4be1-82f6-9bfb2b769234", "direction": "DEBIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 50000, "account_version": 1}, {"currency": "USD", "entry_id": "1436bc19-bbc1-4da2-a180-31ce1089896a", "direction": "CREDIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 50000, "account_version": 1}], "envelope": {"event_id": "808521ff-9324-4a6b-a05b-05aa4d3ccca0", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334435376571, "recorded_at": 1798334435481198, "aggregate_id": "c74158e3-104e-4a10-82e1-b676ae0513e9", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "e299bc83-d201-44ca-a5aa-9ad05cf2a048", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 1, "description": {"string": "transfer"}, "effective_at": 1798334435376571, "transaction_id": "c74158e3-104e-4a10-82e1-b676ae0513e9", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:35.35975+00	\N	0	\N
e52d1623-094c-45f0-b4ab-a9a85dd07e9d	2	LEDGER_TRANSACTION	4e12ee67-fd22-4e59-afce-10e74158655c	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	4e12ee67-fd22-4e59-afce-10e74158655c	ledgerline.ledger.transactions	4e12ee67-fd22-4e59-afce-10e74158655c	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "bc314a5c-50ec-45cc-b625-a710081eb8dc", "direction": "DEBIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 4000, "account_version": 2}, {"currency": "USD", "entry_id": "c3b8f7ae-47d6-4beb-9dae-7f927b9469ab", "direction": "CREDIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 4000, "account_version": 2}], "envelope": {"event_id": "e52d1623-094c-45f0-b4ab-a9a85dd07e9d", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334435558262, "recorded_at": 1798334435570011, "aggregate_id": "4e12ee67-fd22-4e59-afce-10e74158655c", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "088119b6-736f-48aa-be36-706a48415033", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 2, "description": {"string": "transfer"}, "effective_at": 1798334435558262, "transaction_id": "4e12ee67-fd22-4e59-afce-10e74158655c", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:35.552331+00	\N	0	\N
9478e721-e974-4c46-ae2b-8dad5ca6d395	3	LEDGER_TRANSACTION	e16fa63a-7f2d-4e28-b041-453f4a67c254	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	e16fa63a-7f2d-4e28-b041-453f4a67c254	ledgerline.ledger.transactions	e16fa63a-7f2d-4e28-b041-453f4a67c254	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "e3d9a1b6-da78-476f-ae77-fe0c843124b2", "direction": "DEBIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 4000, "account_version": 3}, {"currency": "USD", "entry_id": "df254778-a8b9-4a4d-a9ea-ed783176b4f4", "direction": "CREDIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 4000, "account_version": 3}], "envelope": {"event_id": "9478e721-e974-4c46-ae2b-8dad5ca6d395", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334435624926, "recorded_at": 1798334435641506, "aggregate_id": "e16fa63a-7f2d-4e28-b041-453f4a67c254", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "d0e79ccb-4104-47c8-aa03-3709bf1d0344", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 3, "description": {"string": "Reversal of 4e12ee67-fd22-4e59-afce-10e74158655c"}, "effective_at": 1798334435624926, "transaction_id": "e16fa63a-7f2d-4e28-b041-453f4a67c254", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": {"string": "4e12ee67-fd22-4e59-afce-10e74158655c"}}	2026-12-27 01:20:35.61218+00	\N	0	\N
d09107e8-a675-4e66-a96d-21b909eff622	4	LEDGER_TRANSACTION	29d1394f-a1d0-4754-8ed7-caff961c0740	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	29d1394f-a1d0-4754-8ed7-caff961c0740	ledgerline.ledger.transactions	29d1394f-a1d0-4754-8ed7-caff961c0740	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "bank fee correction"}, "entries": [{"currency": "USD", "entry_id": "f12c6976-fd05-4f81-8891-862f652bff63", "direction": "DEBIT", "account_id": "9753b8bf-ffb5-4d61-b415-a787685c8f25", "amount_minor": 10, "account_version": 1}, {"currency": "USD", "entry_id": "58a3d2a0-780c-4f75-b4c2-e8e0828cf223", "direction": "CREDIT", "account_id": "a5ec966e-437f-4ed7-8a1f-f4b78a0aa127", "amount_minor": 10, "account_version": 1}], "envelope": {"event_id": "d09107e8-a675-4e66-a96d-21b909eff622", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334435680287, "recorded_at": 1798334435691296, "aggregate_id": "29d1394f-a1d0-4754-8ed7-caff961c0740", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "c247dee5-9028-44f9-bcfb-596249743796", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 4, "description": null, "effective_at": 1798334435680287, "transaction_id": "29d1394f-a1d0-4754-8ed7-caff961c0740", "external_reference": null, "adjusts_transaction_id": {"string": "4e12ee67-fd22-4e59-afce-10e74158655c"}, "reverses_transaction_id": null}	2026-12-27 01:20:35.673529+00	\N	0	\N
2c30e12f-4623-40f7-ad5b-728add5a8455	63	PAYOUT	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payout_events	bf0d714e-6765-48cd-9884-133de4ba4d95	ledgerline.payouts	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	PayoutReturned	com.ledgerline.events.v1.PayoutReturned	{"currency": "USD", "envelope": {"event_id": "2c30e12f-4623-40f7-ad5b-728add5a8455", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PayoutReturned", "occurred_at": 1798334440290462, "recorded_at": 1798334440317722, "aggregate_id": "13509fed-4e5e-4fa6-bbdd-c950b0c063a4", "aggregate_type": "PAYOUT", "correlation_id": "023a2b25-beb7-401b-8358-df0b25cb06df", "schema_version": 1, "aggregate_version": 3}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "payout_id": "13509fed-4e5e-4fa6-bbdd-c950b0c063a4", "item_count": 8, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "payout_date": 20815, "returned_at": 1798334440290462, "amount_minor": 12814, "return_reason": "ACCOUNT_CLOSED", "payout_file_id": "e78ee873-2651-3a8d-bfea-8223d0a95f36", "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "7bedfad0-8ce9-497d-b5c7-55232b8def89", "reversal_transaction_id": "a150728c-2f0f-4455-9f2a-90248c430a67"}	2026-12-27 01:20:40.287113+00	\N	0	\N
d0abcc31-4a60-43ac-9f54-8b2c48f84ac8	5	LEDGER_TRANSACTION	e1619f4b-eea1-470e-b6e6-8c08f0425278	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	e1619f4b-eea1-470e-b6e6-8c08f0425278	ledgerline.ledger.transactions	e1619f4b-eea1-470e-b6e6-8c08f0425278	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "312c12db-728a-4224-bc85-39d8b4f3718e", "direction": "DEBIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 900, "account_version": 6}, {"currency": "USD", "entry_id": "40b2e78c-9e1b-4aeb-ba6c-2b798f0b8139", "direction": "CREDIT", "account_id": "04fa8d4a-5eac-42d2-a7a9-fb62594034e3", "amount_minor": 900, "account_version": 3}], "envelope": {"event_id": "d0abcc31-4a60-43ac-9f54-8b2c48f84ac8", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334435821698, "recorded_at": 1798334435852108, "aggregate_id": "e1619f4b-eea1-470e-b6e6-8c08f0425278", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "5cd35033-1520-47ba-90c0-d8b6713c51e8", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 6, "description": {"string": "Capture of hold 12988a2a-e390-4c73-95aa-fc4ef5146e50"}, "effective_at": 1798334435821698, "transaction_id": "e1619f4b-eea1-470e-b6e6-8c08f0425278", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:35.816438+00	\N	0	\N
94b9dcf6-e1ca-4af8-87e5-e4c8aa231602	6	LEDGER_TRANSACTION	dcd08c79-d452-4a8a-a748-0093edcf61c6	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	dcd08c79-d452-4a8a-a748-0093edcf61c6	ledgerline.ledger.transactions	dcd08c79-d452-4a8a-a748-0093edcf61c6	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "4d63405b-378c-4a02-a6df-f5de11bb926f", "direction": "DEBIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 2500, "account_version": 4}, {"currency": "USD", "entry_id": "146501de-3d9c-4b0d-a8dd-2cd8e26ca8d9", "direction": "CREDIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 2500, "account_version": 10}], "envelope": {"event_id": "94b9dcf6-e1ca-4af8-87e5-e4c8aa231602", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1794355200000000, "recorded_at": 1798334436037520, "aggregate_id": "dcd08c79-d452-4a8a-a748-0093edcf61c6", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "da728894-10f3-4bbc-8317-3c4cbdc98b45", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 9, "description": {"string": "transfer"}, "effective_at": 1794355200000000, "transaction_id": "dcd08c79-d452-4a8a-a748-0093edcf61c6", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:36.023094+00	\N	0	\N
a7026523-30f7-4d84-acc4-f98f27c23e56	7	ACCOUNTING_PERIOD	80dd08be-055f-4253-a3f6-6aa0dc0928df	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	accounting_periods	80dd08be-055f-4253-a3f6-6aa0dc0928df	ledgerline.periods	80dd08be-055f-4253-a3f6-6aa0dc0928df	AccountingPeriodClosed	com.ledgerline.events.v1.AccountingPeriodClosed	{"ends_at": 1796083200000000, "envelope": {"event_id": "a7026523-30f7-4d84-acc4-f98f27c23e56", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "AccountingPeriodClosed", "occurred_at": 1798334436068557, "recorded_at": 1798334436084031, "aggregate_id": "80dd08be-055f-4253-a3f6-6aa0dc0928df", "aggregate_type": "ACCOUNTING_PERIOD", "correlation_id": "9c64a9da-e66e-4323-8ce3-197bdb07767e", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798334436068557, "closed_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "period_id": "80dd08be-055f-4253-a3f6-6aa0dc0928df", "starts_at": 1793491200000000, "closing_balances": [{"currency": "USD", "account_id": "04fa8d4a-5eac-42d2-a7a9-fb62594034e3", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "posted_debits_minor": 0, "posted_credits_minor": 2500}, {"currency": "USD", "account_id": "2db53e4f-40f9-4eff-8811-9f6375dc85b3", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "6f5732e1-772e-477d-bddb-404bc3193030", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "83607fdd-c9d5-44d7-893b-5a0cf849e55f", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "posted_debits_minor": 2500, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "9753b8bf-ffb5-4d61-b415-a787685c8f25", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "a5ec966e-437f-4ed7-8a1f-f4b78a0aa127", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "bfd275ed-722e-40a1-9f85-5707b610f2e4", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "c108b79c-f5ed-4fcf-8547-9c69d539a7aa", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "c2536d4d-3d5f-46dc-9fc7-d80b819e75e0", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "defdd9c6-2b0d-4752-8785-1588ebc67380", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "f7383bb0-8ed3-4e23-9744-b0c86a79018f", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "fefd6eac-4787-4599-9212-6643ac4b6916", "posted_debits_minor": 0, "posted_credits_minor": 0}]}	2026-12-27 01:20:36.060994+00	\N	0	\N
f41397fe-57ad-42c5-8902-acc15a35510b	8	LEDGER_TRANSACTION	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	ledgerline.ledger.transactions	0b46ad70-291b-4ca7-8afa-f8030e9b2e41	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "FX_CONVERSION", "reason": null, "entries": [{"currency": "USD", "entry_id": "5f225e3a-222a-4809-9503-3d8a658ac686", "direction": "DEBIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 1000, "account_version": 11}, {"currency": "USD", "entry_id": "9963b143-1cb0-48e4-bd8f-798c7a91ee79", "direction": "CREDIT", "account_id": "defdd9c6-2b0d-4752-8785-1588ebc67380", "amount_minor": 1000, "account_version": 1}, {"currency": "EUR", "entry_id": "9ce2b3b7-4be8-40df-a7f9-2e18d39b3539", "direction": "DEBIT", "account_id": "7fcfcffc-0711-4692-bcaf-3e33e24e6483", "amount_minor": 1084, "account_version": 1}, {"currency": "EUR", "entry_id": "ca6741da-4040-407b-8ad2-bc4147ea08f4", "direction": "CREDIT", "account_id": "8022b62d-b9d5-495c-ac24-4b4e437d955e", "amount_minor": 1084, "account_version": 1}], "envelope": {"event_id": "f41397fe-57ad-42c5-8902-acc15a35510b", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334436226512, "recorded_at": 1798334436238057, "aggregate_id": "0b46ad70-291b-4ca7-8afa-f8030e9b2e41", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "d001ebf1-637d-4b4d-a0e2-68c1b140adaa", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 10, "description": null, "effective_at": 1798334436226512, "transaction_id": "0b46ad70-291b-4ca7-8afa-f8030e9b2e41", "external_reference": {"string": "fx-upgrade"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:36.208736+00	\N	0	\N
932b9655-0797-43b2-8baa-20a9a575cc45	9	FX_CONVERSION	78a9f90a-3046-43ca-8923-c3ac11577e05	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	fx_conversions	78a9f90a-3046-43ca-8923-c3ac11577e05	ledgerline.fx	78a9f90a-3046-43ca-8923-c3ac11577e05	FxConversionExecuted	com.ledgerline.events.v1.FxConversionExecuted	{"rate": "1.0845", "envelope": {"event_id": "932b9655-0797-43b2-8baa-20a9a575cc45", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "FxConversionExecuted", "occurred_at": 1798334436226512, "recorded_at": 1798334436248055, "aggregate_id": "78a9f90a-3046-43ca-8923-c3ac11577e05", "aggregate_type": "FX_CONVERSION", "correlation_id": "d001ebf1-637d-4b4d-a0e2-68c1b140adaa", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "rate_source": "treasury-desk", "effective_at": 1798334436226512, "conversion_id": "78a9f90a-3046-43ca-8923-c3ac11577e05", "rounding_mode": "HALF_EVEN", "residual_minor": "0.5", "transaction_id": "0b46ad70-291b-4ca7-8afa-f8030e9b2e41", "quote_reference": "quote-upgrade", "source_currency": "USD", "target_currency": "EUR", "source_account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "target_account_id": "8022b62d-b9d5-495c-ac24-4b4e437d955e", "source_amount_minor": 1000, "target_amount_minor": 1084, "unrounded_target_minor": "1084.5"}	2026-12-27 01:20:36.208736+00	\N	0	\N
c275d092-5207-4c5b-9a11-a6ddebd94f00	10	PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	7326a42a-7f56-429b-b63d-d45684edee28	ledgerline.payments	7856b520-eef7-43d0-a092-8bbf0e1f407d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c275d092-5207-4c5b-9a11-a6ddebd94f00", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436296721, "recorded_at": 1798334436320191, "aggregate_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "aggregate_type": "PAYMENT", "correlation_id": "0e4db67b-63f4-4e7b-ac21-9bd9c63cadf8", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798334436296721}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:36.296721+00	\N	0	\N
e1c970b5-4a57-4d63-bb69-2a1024b71e60	11	PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	6dbf5091-0fe9-4b14-942b-96377bb787ac	ledgerline.payments	7856b520-eef7-43d0-a092-8bbf0e1f407d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e1c970b5-4a57-4d63-bb69-2a1024b71e60", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436296721, "recorded_at": 1798334436368536, "aggregate_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "aggregate_type": "PAYMENT", "correlation_id": "0e4db67b-63f4-4e7b-ac21-9bd9c63cadf8", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZING", "attempt_id": {"string": "46fcb1e0-7ef5-40db-9f64-02d8214f2235"}, "payment_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798334436296721}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.296721+00	\N	0	\N
a3fedbd5-2e40-4114-aa8a-9178c8d8fcbc	12	PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	13d906ed-80d0-41bf-9ce2-45f4b6b149ff	ledgerline.payments	7856b520-eef7-43d0-a092-8bbf0e1f407d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CALLBACK_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a3fedbd5-2e40-4114-aa8a-9178c8d8fcbc", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436426184, "recorded_at": 1798334436460833, "aggregate_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "aggregate_type": "PAYMENT", "correlation_id": "fc3dbbec-d1e9-48ad-a0a7-df079a2e1000", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "AUTHORIZED", "attempt_id": {"string": "46fcb1e0-7ef5-40db-9f64-02d8214f2235"}, "payment_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798334436296721}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.426184+00	\N	0	\N
e76694fd-0c8e-49bf-bdaa-e49fd835360e	13	PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	4	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	4afe0dc2-8135-425a-857e-fd1b639ac676	ledgerline.payments	7856b520-eef7-43d0-a092-8bbf0e1f407d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "e76694fd-0c8e-49bf-bdaa-e49fd835360e", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436480783, "recorded_at": 1798334436501180, "aggregate_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "aggregate_type": "PAYMENT", "correlation_id": "0e4db67b-63f4-4e7b-ac21-9bd9c63cadf8", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CAPTURING", "attempt_id": {"string": "67f26f00-0be9-4138-82fc-02b5291b2414"}, "payment_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798334436296721}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.480783+00	\N	0	\N
81ad1272-e4c2-40f3-9c29-ad46e39d1285	14	LEDGER_TRANSACTION	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	ledgerline.ledger.transactions	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "2f7e6a3e-96e3-4c52-9d10-72495e93daad", "direction": "DEBIT", "account_id": "f7383bb0-8ed3-4e23-9744-b0c86a79018f", "amount_minor": 10000, "account_version": 1}, {"currency": "USD", "entry_id": "91858932-8adb-41ec-84fb-61a45676a82c", "direction": "CREDIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 9680, "account_version": 1}, {"currency": "USD", "entry_id": "a0f72801-0487-44fd-b903-30ec26f0ecab", "direction": "CREDIT", "account_id": "c108b79c-f5ed-4fcf-8547-9c69d539a7aa", "amount_minor": 320, "account_version": 1}], "envelope": {"event_id": "81ad1272-e4c2-40f3-9c29-ad46e39d1285", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334436536877, "recorded_at": 1798334436555277, "aggregate_id": "cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "0e4db67b-63f4-4e7b-ac21-9bd9c63cadf8", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 11, "description": {"string": "Capture of payment 7856b520-eef7-43d0-a092-8bbf0e1f407d"}, "effective_at": 1798334436536877, "transaction_id": "cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:36.521241+00	\N	0	\N
7be84f33-8046-4d38-abd9-b4f8f7de1a07	15	PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	5	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	e5989437-5982-4068-89c3-dde4b6dc97cd	ledgerline.payments	7856b520-eef7-43d0-a092-8bbf0e1f407d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7be84f33-8046-4d38-abd9-b4f8f7de1a07", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436521241, "recorded_at": 1798334436567099, "aggregate_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "aggregate_type": "PAYMENT", "correlation_id": "0e4db67b-63f4-4e7b-ac21-9bd9c63cadf8", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 320}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CAPTURED", "attempt_id": {"string": "67f26f00-0be9-4138-82fc-02b5291b2414"}, "payment_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "from_status": {"string": "CAPTURING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798334436296721}, "captured_amount_minor": {"long": 10000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.521241+00	\N	0	\N
85961d59-64f1-4ec6-8ef1-c54260923c2b	31	PAYMENT	9a0d78d4-3414-4cb2-9a88-d89da436d610	4	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	fba89e86-0822-4163-981f-9b80a87330ca	ledgerline.payments	9a0d78d4-3414-4cb2-9a88-d89da436d610	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "85961d59-64f1-4ec6-8ef1-c54260923c2b", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437141367, "recorded_at": 1798334437153756, "aggregate_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "aggregate_type": "PAYMENT", "correlation_id": "48e27742-f206-4230-97a8-3130727d267d", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CAPTURING", "attempt_id": {"string": "22b774c3-68f7-4c48-94e7-6df56ad335ce"}, "payment_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798334437052919}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.141367+00	\N	0	\N
b5c9101d-251a-445f-88b4-28e9b5d6bde6	32	LEDGER_TRANSACTION	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	ledgerline.ledger.transactions	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "98bcaac2-b1ca-4b4b-84e9-ffaf58814ea8", "direction": "DEBIT", "account_id": "f7383bb0-8ed3-4e23-9744-b0c86a79018f", "amount_minor": 3500, "account_version": 5}, {"currency": "USD", "entry_id": "ff4bd6db-2f87-4e69-8320-8d0e6386a0ed", "direction": "CREDIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 3368, "account_version": 5}, {"currency": "USD", "entry_id": "78e444fa-40d4-494d-80ef-5bcda7819386", "direction": "CREDIT", "account_id": "c108b79c-f5ed-4fcf-8547-9c69d539a7aa", "amount_minor": 132, "account_version": 3}], "envelope": {"event_id": "b5c9101d-251a-445f-88b4-28e9b5d6bde6", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334437172570, "recorded_at": 1798334437187096, "aggregate_id": "6ce39cf4-1101-4ac9-90f1-6886372fe1e1", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "48e27742-f206-4230-97a8-3130727d267d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 15, "description": {"string": "Capture of payment 9a0d78d4-3414-4cb2-9a88-d89da436d610"}, "effective_at": 1798334437172570, "transaction_id": "6ce39cf4-1101-4ac9-90f1-6886372fe1e1", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:37.163498+00	\N	0	\N
d75680aa-2f95-4e21-8c77-19b976755ea1	33	PAYMENT	9a0d78d4-3414-4cb2-9a88-d89da436d610	5	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	6e970ff8-21d6-41a9-80fc-94e20d4ba562	ledgerline.payments	9a0d78d4-3414-4cb2-9a88-d89da436d610	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d75680aa-2f95-4e21-8c77-19b976755ea1", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437163498, "recorded_at": 1798334437199887, "aggregate_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "aggregate_type": "PAYMENT", "correlation_id": "48e27742-f206-4230-97a8-3130727d267d", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 132}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CAPTURED", "attempt_id": {"string": "22b774c3-68f7-4c48-94e7-6df56ad335ce"}, "payment_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "from_status": {"string": "CAPTURING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798334437052919}, "captured_amount_minor": {"long": 3500}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.163498+00	\N	0	\N
34617add-7f6b-4a8a-ae69-bb5a53280369	45	PAYMENT	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	7999b360-30bb-437f-a3c0-245031920d0d	ledgerline.payments	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "34617add-7f6b-4a8a-ae69-bb5a53280369", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437727327, "recorded_at": 1798334437737246, "aggregate_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "aggregate_type": "PAYMENT", "correlation_id": "5d3493d3-5de7-434b-8466-8653ae1cc140", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798334437727327}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.727327+00	\N	0	\N
a43abfa0-719e-4beb-b41f-a6d2de7bd61b	16	PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	6	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	45ae4acd-34f2-4876-8c54-07bf6171c2c0	ledgerline.payments	7856b520-eef7-43d0-a092-8bbf0e1f407d	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 3000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a43abfa0-719e-4beb-b41f-a6d2de7bd61b", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "RefundStatusChanged", "occurred_at": 1798334436674398, "recorded_at": 1798334436695966, "aggregate_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "aggregate_type": "PAYMENT", "correlation_id": "0119eba3-4153-481c-8eae-4297258be916", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 320}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "refund_id": "bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17", "attempt_id": {"string": "7b31f81e-0210-4c69-a7fc-88aeb8c765f7"}, "payment_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 3000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798334436681197}, "external_reference": null, "payment_created_at": {"long": 1798334436296721}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.674398+00	\N	0	\N
4060593d-a16c-4c96-a35b-4212e4610d45	17	LEDGER_TRANSACTION	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	ledgerline.ledger.transactions	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "eb19276a-6a3b-4a2f-865e-5226e574f32d", "direction": "DEBIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 3000, "account_version": 2}, {"currency": "USD", "entry_id": "917685a3-6b4d-4d70-b276-e58bab579a15", "direction": "CREDIT", "account_id": "f7383bb0-8ed3-4e23-9744-b0c86a79018f", "amount_minor": 3000, "account_version": 2}], "envelope": {"event_id": "4060593d-a16c-4c96-a35b-4212e4610d45", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334436727859, "recorded_at": 1798334436740263, "aggregate_id": "2b415837-f359-4f3c-bf63-07d4ee8cd1e4", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "0119eba3-4153-481c-8eae-4297258be916", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 12, "description": {"string": "Refund bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17 of payment 7856b520-eef7-43d0-a092-8bbf0e1f407d"}, "effective_at": 1798334436727859, "transaction_id": "2b415837-f359-4f3c-bf63-07d4ee8cd1e4", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:36.716251+00	\N	0	\N
0d86daa2-a304-4cba-86cd-a844bf46b7d9	18	PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	7	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	1bb3554d-79c3-45c6-9e09-97dd1c0003cc	ledgerline.payments	7856b520-eef7-43d0-a092-8bbf0e1f407d	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 3000}, "currency": "USD", "envelope": {"event_id": "0d86daa2-a304-4cba-86cd-a844bf46b7d9", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "RefundStatusChanged", "occurred_at": 1798334436716251, "recorded_at": 1798334436753202, "aggregate_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "aggregate_type": "PAYMENT", "correlation_id": "0119eba3-4153-481c-8eae-4297258be916", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 320}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "refund_id": "bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17", "attempt_id": {"string": "7b31f81e-0210-4c69-a7fc-88aeb8c765f7"}, "payment_id": "7856b520-eef7-43d0-a092-8bbf0e1f407d", "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 3000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798334436681197}, "external_reference": null, "payment_created_at": {"long": 1798334436296721}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": {"string": "2b415837-f359-4f3c-bf63-07d4ee8cd1e4"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.716251+00	\N	0	\N
9aa91e9f-7e09-488b-be87-bed0874f2827	19	PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	d0738225-fc35-45f8-9a61-97193f6b7d01	ledgerline.payments	3f631382-48d8-4c2e-b323-232477e8467a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "9aa91e9f-7e09-488b-be87-bed0874f2827", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436804917, "recorded_at": 1798334436814412, "aggregate_id": "3f631382-48d8-4c2e-b323-232477e8467a", "aggregate_type": "PAYMENT", "correlation_id": "f234b638-08ef-4f39-ac60-7cebb85682b4", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "3f631382-48d8-4c2e-b323-232477e8467a", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334436804917}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:36.804917+00	\N	0	\N
31c3f323-9a99-452a-a235-0dd1ec6e92fd	67	PAYOUT	334770af-54b6-4948-9c10-d814c3363236	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payout_events	81ac1c6f-a0a6-4420-8442-ee226edc6e23	ledgerline.payouts	334770af-54b6-4948-9c10-d814c3363236	PayoutPaid	com.ledgerline.events.v1.PayoutPaid	{"paid_at": 1798334440468149, "currency": "USD", "envelope": {"event_id": "31c3f323-9a99-452a-a235-0dd1ec6e92fd", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PayoutPaid", "occurred_at": 1798334440468149, "recorded_at": 1798334440474589, "aggregate_id": "334770af-54b6-4948-9c10-d814c3363236", "aggregate_type": "PAYOUT", "correlation_id": "8ad3ebd9-589a-4d93-83b2-073d47fa8808", "schema_version": 1, "aggregate_version": 3}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "payout_id": "334770af-54b6-4948-9c10-d814c3363236", "item_count": 8, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "payout_date": 20816, "amount_minor": 12814, "payout_file_id": "01ce0156-6dda-37c9-b916-ea12a63f0db4", "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "01de40af-691c-4cc5-8c3c-1ce26a87d54e"}	2026-12-27 01:20:40.467704+00	\N	0	\N
fc368759-5817-4b1f-9864-319e81954eb6	20	PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	09584965-5b19-49da-b626-8a89793b42c8	ledgerline.payments	3f631382-48d8-4c2e-b323-232477e8467a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "fc368759-5817-4b1f-9864-319e81954eb6", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436804917, "recorded_at": 1798334436825764, "aggregate_id": "3f631382-48d8-4c2e-b323-232477e8467a", "aggregate_type": "PAYMENT", "correlation_id": "f234b638-08ef-4f39-ac60-7cebb85682b4", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZING", "attempt_id": {"string": "a3c3f109-859f-494f-89dd-80f2184fa052"}, "payment_id": "3f631382-48d8-4c2e-b323-232477e8467a", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334436804917}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.804917+00	\N	0	\N
46e0b1fe-2dc3-4faf-80fb-7413d55b87fd	21	PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	6b2e6cea-b052-4044-83c1-6290a18ccd54	ledgerline.payments	3f631382-48d8-4c2e-b323-232477e8467a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "46e0b1fe-2dc3-4faf-80fb-7413d55b87fd", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436836451, "recorded_at": 1798334436846757, "aggregate_id": "3f631382-48d8-4c2e-b323-232477e8467a", "aggregate_type": "PAYMENT", "correlation_id": "f234b638-08ef-4f39-ac60-7cebb85682b4", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZED", "attempt_id": {"string": "a3c3f109-859f-494f-89dd-80f2184fa052"}, "payment_id": "3f631382-48d8-4c2e-b323-232477e8467a", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334436804917}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.836451+00	\N	0	\N
df0324d2-85ca-4360-917b-967b71a81e2b	22	PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	4	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	87182247-4659-452c-8b82-85331d4933a2	ledgerline.payments	3f631382-48d8-4c2e-b323-232477e8467a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "df0324d2-85ca-4360-917b-967b71a81e2b", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436855158, "recorded_at": 1798334436866187, "aggregate_id": "3f631382-48d8-4c2e-b323-232477e8467a", "aggregate_type": "PAYMENT", "correlation_id": "f234b638-08ef-4f39-ac60-7cebb85682b4", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CAPTURING", "attempt_id": {"string": "e2931cfd-60d6-4710-8295-27a7907904df"}, "payment_id": "3f631382-48d8-4c2e-b323-232477e8467a", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334436804917}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.855158+00	\N	0	\N
3faa18b6-7a1a-43b6-b3bf-d7cb880a15b9	23	LEDGER_TRANSACTION	98035145-185c-4391-aec3-274827f11494	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	98035145-185c-4391-aec3-274827f11494	ledgerline.ledger.transactions	98035145-185c-4391-aec3-274827f11494	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "d432fe05-75ef-4472-897f-17afc96d42b3", "direction": "DEBIT", "account_id": "f7383bb0-8ed3-4e23-9744-b0c86a79018f", "amount_minor": 2000, "account_version": 3}, {"currency": "USD", "entry_id": "c4ece0f5-698a-4837-994f-e195e8729346", "direction": "CREDIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 1912, "account_version": 3}, {"currency": "USD", "entry_id": "2914ccbf-2c8e-459f-8778-b1fb804717b6", "direction": "CREDIT", "account_id": "c108b79c-f5ed-4fcf-8547-9c69d539a7aa", "amount_minor": 88, "account_version": 2}], "envelope": {"event_id": "3faa18b6-7a1a-43b6-b3bf-d7cb880a15b9", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334436886719, "recorded_at": 1798334436898698, "aggregate_id": "98035145-185c-4391-aec3-274827f11494", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "f234b638-08ef-4f39-ac60-7cebb85682b4", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 13, "description": {"string": "Capture of payment 3f631382-48d8-4c2e-b323-232477e8467a"}, "effective_at": 1798334436886719, "transaction_id": "98035145-185c-4391-aec3-274827f11494", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:36.878505+00	\N	0	\N
fdc81824-bef0-45c5-b387-7629f940e1f7	24	PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	5	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	bacc8415-eae6-4c86-9e05-8fbf59711aad	ledgerline.payments	3f631382-48d8-4c2e-b323-232477e8467a	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "fdc81824-bef0-45c5-b387-7629f940e1f7", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334436878505, "recorded_at": 1798334436906524, "aggregate_id": "3f631382-48d8-4c2e-b323-232477e8467a", "aggregate_type": "PAYMENT", "correlation_id": "f234b638-08ef-4f39-ac60-7cebb85682b4", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 88}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CAPTURED", "attempt_id": {"string": "e2931cfd-60d6-4710-8295-27a7907904df"}, "payment_id": "3f631382-48d8-4c2e-b323-232477e8467a", "from_status": {"string": "CAPTURING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334436804917}, "captured_amount_minor": {"long": 2000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.878505+00	\N	0	\N
317193a5-e3c3-462c-bc80-ee301305de84	25	PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	6	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	a829cada-53a4-43d8-8337-60e65f4961d7	ledgerline.payments	3f631382-48d8-4c2e-b323-232477e8467a	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 2000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "317193a5-e3c3-462c-bc80-ee301305de84", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "RefundStatusChanged", "occurred_at": 1798334436962058, "recorded_at": 1798334436973235, "aggregate_id": "3f631382-48d8-4c2e-b323-232477e8467a", "aggregate_type": "PAYMENT", "correlation_id": "e93910fb-026b-4fd9-92df-98835709287e", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 88}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "refund_id": "c57c3e3e-c659-4dff-905c-d994ce046e17", "attempt_id": {"string": "617a7360-d218-4add-913d-40ebcadc7b05"}, "payment_id": "3f631382-48d8-4c2e-b323-232477e8467a", "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798334436965168}, "external_reference": null, "payment_created_at": {"long": 1798334436804917}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.962058+00	\N	0	\N
c561ed12-1594-4247-8e99-8a7d99931f38	26	LEDGER_TRANSACTION	0a737c66-d1fc-4a31-905c-d87de0980191	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	0a737c66-d1fc-4a31-905c-d87de0980191	ledgerline.ledger.transactions	0a737c66-d1fc-4a31-905c-d87de0980191	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "128e2468-cbc3-4a3b-b123-5cbc4586b6e7", "direction": "DEBIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 2000, "account_version": 4}, {"currency": "USD", "entry_id": "b40b23aa-3e83-4d4f-b381-c0144e963161", "direction": "CREDIT", "account_id": "f7383bb0-8ed3-4e23-9744-b0c86a79018f", "amount_minor": 2000, "account_version": 4}], "envelope": {"event_id": "c561ed12-1594-4247-8e99-8a7d99931f38", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334436990428, "recorded_at": 1798334437002239, "aggregate_id": "0a737c66-d1fc-4a31-905c-d87de0980191", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "e93910fb-026b-4fd9-92df-98835709287e", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 14, "description": {"string": "Refund c57c3e3e-c659-4dff-905c-d994ce046e17 of payment 3f631382-48d8-4c2e-b323-232477e8467a"}, "effective_at": 1798334436990428, "transaction_id": "0a737c66-d1fc-4a31-905c-d87de0980191", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:36.983362+00	\N	0	\N
46e5c829-779e-40c2-8812-a50f0260978d	27	PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	7	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	e79c322d-bc46-4c76-9769-d5a32b86fb75	ledgerline.payments	3f631382-48d8-4c2e-b323-232477e8467a	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 2000}, "currency": "USD", "envelope": {"event_id": "46e5c829-779e-40c2-8812-a50f0260978d", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "RefundStatusChanged", "occurred_at": 1798334436983362, "recorded_at": 1798334437011746, "aggregate_id": "3f631382-48d8-4c2e-b323-232477e8467a", "aggregate_type": "PAYMENT", "correlation_id": "e93910fb-026b-4fd9-92df-98835709287e", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 88}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "refund_id": "c57c3e3e-c659-4dff-905c-d994ce046e17", "attempt_id": {"string": "617a7360-d218-4add-913d-40ebcadc7b05"}, "payment_id": "3f631382-48d8-4c2e-b323-232477e8467a", "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "refund_status": "SUCCEEDED", "payment_status": "REFUNDED", "refund_created_at": {"long": 1798334436965168}, "external_reference": null, "payment_created_at": {"long": 1798334436804917}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": {"string": "0a737c66-d1fc-4a31-905c-d87de0980191"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:36.983362+00	\N	0	\N
0884ca52-57b2-48ed-9d3b-9b83f8458649	28	PAYMENT	9a0d78d4-3414-4cb2-9a88-d89da436d610	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	cf533e5d-a971-486b-a5a1-e613126c607e	ledgerline.payments	9a0d78d4-3414-4cb2-9a88-d89da436d610	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "0884ca52-57b2-48ed-9d3b-9b83f8458649", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437052919, "recorded_at": 1798334437059906, "aggregate_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "aggregate_type": "PAYMENT", "correlation_id": "b4687154-7008-4107-b8b7-d782bd0169b6", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798334437052919}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.052919+00	\N	0	\N
9320161e-fffd-49d8-8a57-7f7813ce5bd1	70	INBOUND_FILE	c21ac112-f017-4023-b789-80a034c5acd3	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	6c1f09ce-3380-4a52-b611-3bdafd0a305d	ledgerline.reconciliation	c21ac112-f017-4023-b789-80a034c5acd3	InboundFileIngested	com.ledgerline.events.v1.InboundFileIngested	{"kind": "SETTLEMENT_REPORT", "sha256": "6c9a0e829e717344f6e7bdcfc20f9be1e6fc09e3ccab4c29f18a4b7af734a61f", "source": "SIM-A", "status": "RECONCILED", "file_id": "c21ac112-f017-4023-b789-80a034c5acd3", "currency": {"string": "USD"}, "envelope": {"event_id": "9320161e-fffd-49d8-8a57-7f7813ce5bd1", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "InboundFileIngested", "occurred_at": 1798334440746401, "recorded_at": 1798334440754461, "aggregate_id": "c21ac112-f017-4023-b789-80a034c5acd3", "aggregate_type": "INBOUND_FILE", "correlation_id": "ba501566-b10a-465d-a320-e1a32db62d9f", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "line_count": {"int": 5}, "occurred_at": 1798334440746401, "breaks_opened": {"int": 2}, "business_date": {"int": 20815}, "reject_reason": null, "matched_line_count": {"int": 3}}	2026-12-27 01:20:40.663459+00	\N	0	\N
58d3e79b-9717-4cb0-9cc2-5482ef971bfc	29	PAYMENT	9a0d78d4-3414-4cb2-9a88-d89da436d610	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	40b34668-ce85-4b56-a54e-db4e76829dbc	ledgerline.payments	9a0d78d4-3414-4cb2-9a88-d89da436d610	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "58d3e79b-9717-4cb0-9cc2-5482ef971bfc", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437052919, "recorded_at": 1798334437070842, "aggregate_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "aggregate_type": "PAYMENT", "correlation_id": "b4687154-7008-4107-b8b7-d782bd0169b6", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZING", "attempt_id": {"string": "6c1bbf94-aaf9-469e-9ae3-4000cae95328"}, "payment_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798334437052919}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.052919+00	\N	0	\N
f5e719a4-c317-4da4-b5aa-6e01731cb767	30	PAYMENT	9a0d78d4-3414-4cb2-9a88-d89da436d610	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	388fd51e-c560-4d1e-80e9-f5614c6c378d	ledgerline.payments	9a0d78d4-3414-4cb2-9a88-d89da436d610	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f5e719a4-c317-4da4-b5aa-6e01731cb767", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437080452, "recorded_at": 1798334437089309, "aggregate_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "aggregate_type": "PAYMENT", "correlation_id": "b4687154-7008-4107-b8b7-d782bd0169b6", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZED", "attempt_id": {"string": "6c1bbf94-aaf9-469e-9ae3-4000cae95328"}, "payment_id": "9a0d78d4-3414-4cb2-9a88-d89da436d610", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798334437052919}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.080452+00	\N	0	\N
a71ddd33-486f-4536-87fd-31b889c66ef5	34	PAYMENT	fd14ff27-69ac-4090-b96c-afaeceb22fbf	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	e83bdcf4-319f-4345-a956-c3312bf4b086	ledgerline.payments	fd14ff27-69ac-4090-b96c-afaeceb22fbf	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a71ddd33-486f-4536-87fd-31b889c66ef5", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437270725, "recorded_at": 1798334437281615, "aggregate_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "aggregate_type": "PAYMENT", "correlation_id": "1b0314c4-ea2e-4610-977b-1256160987d2", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798334437270725}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.270725+00	\N	0	\N
7b7aa27c-83f0-4012-acd0-6439ed4d1b19	35	PAYMENT	fd14ff27-69ac-4090-b96c-afaeceb22fbf	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	e28eacd8-68e3-4ab7-8ee2-52f6f2c43924	ledgerline.payments	fd14ff27-69ac-4090-b96c-afaeceb22fbf	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7b7aa27c-83f0-4012-acd0-6439ed4d1b19", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437270725, "recorded_at": 1798334437296827, "aggregate_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "aggregate_type": "PAYMENT", "correlation_id": "1b0314c4-ea2e-4610-977b-1256160987d2", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZING", "attempt_id": {"string": "1f507c82-72d2-4175-8ce4-0cff936be141"}, "payment_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798334437270725}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.270725+00	\N	0	\N
4d04756b-3bf3-46f3-8b8c-370d8e6cf8fe	36	PAYMENT	fd14ff27-69ac-4090-b96c-afaeceb22fbf	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	c6af03d8-4fc3-4ba5-b733-ccb9fa032f97	ledgerline.payments	fd14ff27-69ac-4090-b96c-afaeceb22fbf	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4d04756b-3bf3-46f3-8b8c-370d8e6cf8fe", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437310532, "recorded_at": 1798334437322543, "aggregate_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "aggregate_type": "PAYMENT", "correlation_id": "1b0314c4-ea2e-4610-977b-1256160987d2", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZED", "attempt_id": {"string": "1f507c82-72d2-4175-8ce4-0cff936be141"}, "payment_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798334437270725}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.310532+00	\N	0	\N
6cca4efa-84ed-46c2-9e3c-a83f840fb1a0	37	PAYMENT	fd14ff27-69ac-4090-b96c-afaeceb22fbf	4	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	97241105-7039-4e4f-9ae8-f8d23fb264b8	ledgerline.payments	fd14ff27-69ac-4090-b96c-afaeceb22fbf	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "6cca4efa-84ed-46c2-9e3c-a83f840fb1a0", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437389202, "recorded_at": 1798334437404290, "aggregate_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "aggregate_type": "PAYMENT", "correlation_id": "e96d9741-1626-4795-97b0-639e7c618b5e", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CANCELING", "attempt_id": {"string": "6107ec06-9ca1-4be5-bb06-d9115d3d988f"}, "payment_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798334437270725}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.389202+00	\N	0	\N
b7415026-b0b1-4346-90e5-9672c922aa10	38	PAYMENT	fd14ff27-69ac-4090-b96c-afaeceb22fbf	5	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	19947cc5-7c58-4db8-bd9d-7590f15253e8	ledgerline.payments	fd14ff27-69ac-4090-b96c-afaeceb22fbf	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b7415026-b0b1-4346-90e5-9672c922aa10", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437417177, "recorded_at": 1798334437426137, "aggregate_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "aggregate_type": "PAYMENT", "correlation_id": "e96d9741-1626-4795-97b0-639e7c618b5e", "schema_version": 1, "aggregate_version": 5}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CANCELED", "attempt_id": {"string": "6107ec06-9ca1-4be5-bb06-d9115d3d988f"}, "payment_id": "fd14ff27-69ac-4090-b96c-afaeceb22fbf", "from_status": {"string": "CANCELING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798334437270725}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.417177+00	\N	0	\N
ed1e30f3-c078-4df7-99fc-4f3e75e210ad	39	PAYMENT	ee90c6aa-1adf-49d2-9a46-811b4532db81	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	1d60e771-8bbe-497b-8e81-ba2af3c331bd	ledgerline.payments	ee90c6aa-1adf-49d2-9a46-811b4532db81	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ed1e30f3-c078-4df7-99fc-4f3e75e210ad", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437491610, "recorded_at": 1798334437503631, "aggregate_id": "ee90c6aa-1adf-49d2-9a46-811b4532db81", "aggregate_type": "PAYMENT", "correlation_id": "9ce4b8e6-8ea3-4c05-a798-3500308b51b0", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "ee90c6aa-1adf-49d2-9a46-811b4532db81", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798334437491610}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.49161+00	\N	0	\N
58ff33ea-0e83-421f-aba1-df57157a9f17	40	PAYMENT	ee90c6aa-1adf-49d2-9a46-811b4532db81	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	8b2ce085-e51f-4351-8cc0-7a545baa68c9	ledgerline.payments	ee90c6aa-1adf-49d2-9a46-811b4532db81	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "58ff33ea-0e83-421f-aba1-df57157a9f17", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437491610, "recorded_at": 1798334437520123, "aggregate_id": "ee90c6aa-1adf-49d2-9a46-811b4532db81", "aggregate_type": "PAYMENT", "correlation_id": "9ce4b8e6-8ea3-4c05-a798-3500308b51b0", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZING", "attempt_id": {"string": "34077e48-f7d4-484a-a2da-1ad253b381f7"}, "payment_id": "ee90c6aa-1adf-49d2-9a46-811b4532db81", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798334437491610}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.49161+00	\N	0	\N
8f01ac42-365b-44dc-a759-bf0ab18c392d	41	PAYMENT	ee90c6aa-1adf-49d2-9a46-811b4532db81	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	b2a7c14d-23e1-4dfe-ab69-ca003f248b41	ledgerline.payments	ee90c6aa-1adf-49d2-9a46-811b4532db81	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "8f01ac42-365b-44dc-a759-bf0ab18c392d", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437535251, "recorded_at": 1798334437548331, "aggregate_id": "ee90c6aa-1adf-49d2-9a46-811b4532db81", "aggregate_type": "PAYMENT", "correlation_id": "9ce4b8e6-8ea3-4c05-a798-3500308b51b0", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZED", "attempt_id": {"string": "34077e48-f7d4-484a-a2da-1ad253b381f7"}, "payment_id": "ee90c6aa-1adf-49d2-9a46-811b4532db81", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798334437491610}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.535251+00	\N	0	\N
6d070fe2-8952-4a3d-b4d5-4acd8fedfcfb	42	PAYMENT	9f30c199-87b7-4049-a75c-81552f3fb7fe	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	9903097c-bdcd-4eaf-868a-909eeef3a8c1	ledgerline.payments	9f30c199-87b7-4049-a75c-81552f3fb7fe	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "6d070fe2-8952-4a3d-b4d5-4acd8fedfcfb", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437617176, "recorded_at": 1798334437628856, "aggregate_id": "9f30c199-87b7-4049-a75c-81552f3fb7fe", "aggregate_type": "PAYMENT", "correlation_id": "f0095bf6-5732-4c60-9d88-4a166d9264c1", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "9f30c199-87b7-4049-a75c-81552f3fb7fe", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334437617176}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.617176+00	\N	0	\N
5b3e5b00-d26a-4480-9738-af7d14e3400a	43	PAYMENT	9f30c199-87b7-4049-a75c-81552f3fb7fe	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	b2543f64-72cd-424b-a4c7-41b0647975e1	ledgerline.payments	9f30c199-87b7-4049-a75c-81552f3fb7fe	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5b3e5b00-d26a-4480-9738-af7d14e3400a", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437617176, "recorded_at": 1798334437643581, "aggregate_id": "9f30c199-87b7-4049-a75c-81552f3fb7fe", "aggregate_type": "PAYMENT", "correlation_id": "f0095bf6-5732-4c60-9d88-4a166d9264c1", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZING", "attempt_id": {"string": "78688c61-2d18-4041-9d15-3b6876ddfaa2"}, "payment_id": "9f30c199-87b7-4049-a75c-81552f3fb7fe", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334437617176}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.617176+00	\N	0	\N
52580c93-2080-4038-9f54-eb57ab03a9a7	44	PAYMENT	9f30c199-87b7-4049-a75c-81552f3fb7fe	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	faaae841-82a5-477c-83fc-e8cfa2b1eace	ledgerline.payments	9f30c199-87b7-4049-a75c-81552f3fb7fe	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_DECLINED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "52580c93-2080-4038-9f54-eb57ab03a9a7", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437657018, "recorded_at": 1798334437668619, "aggregate_id": "9f30c199-87b7-4049-a75c-81552f3fb7fe", "aggregate_type": "PAYMENT", "correlation_id": "f0095bf6-5732-4c60-9d88-4a166d9264c1", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "DECLINED", "attempt_id": {"string": "78688c61-2d18-4041-9d15-3b6876ddfaa2"}, "payment_id": "9f30c199-87b7-4049-a75c-81552f3fb7fe", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798334437617176}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 01:20:37.657018+00	\N	0	\N
28c05e67-fe18-433e-9af9-441bebdaa97a	50	LEDGER_TRANSACTION	b03cdabb-41da-4e03-9c0a-0efdb7776e13	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	b03cdabb-41da-4e03-9c0a-0efdb7776e13	ledgerline.ledger.transactions	b03cdabb-41da-4e03-9c0a-0efdb7776e13	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "674f29f1-bb32-4675-bfe5-ed4cb451ccf8", "direction": "DEBIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 1000, "account_version": 10}, {"currency": "USD", "entry_id": "a0e25ded-3bd2-4e4d-bc5e-1c2677fe9779", "direction": "CREDIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 1000, "account_version": 15}], "envelope": {"event_id": "28c05e67-fe18-433e-9af9-441bebdaa97a", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334437927775, "recorded_at": 1798334437939561, "aggregate_id": "b03cdabb-41da-4e03-9c0a-0efdb7776e13", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "231b0d4b-bd58-4825-847e-73b2fae6a0c3", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 19, "description": {"string": "Refund a3ffcbe5-2235-406c-b097-f662a25c3970 of payment ba40f7cc-7274-46eb-982b-d2bd6c0004ee"}, "effective_at": 1798334437927775, "transaction_id": "b03cdabb-41da-4e03-9c0a-0efdb7776e13", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:37.918282+00	\N	0	\N
f03dd508-cf2f-4d56-ba79-cf8ec67a84de	51	PAYMENT	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	4	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	b8c6ec26-0df9-4537-9cf4-1e5240438ea2	ledgerline.payments	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "WALLET_REFUND_SUCCEEDED", "method": "WALLET", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 1000}, "currency": "USD", "envelope": {"event_id": "f03dd508-cf2f-4d56-ba79-cf8ec67a84de", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "RefundStatusChanged", "occurred_at": 1798334437918282, "recorded_at": 1798334437950077, "aggregate_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "aggregate_type": "PAYMENT", "correlation_id": "231b0d4b-bd58-4825-847e-73b2fae6a0c3", "schema_version": 1, "aggregate_version": 4}, "fee_minor": {"long": 146}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "refund_id": "a3ffcbe5-2235-406c-b097-f662a25c3970", "attempt_id": null, "payment_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 1000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798334437921821}, "external_reference": null, "payment_created_at": {"long": 1798334437727327}, "from_payment_status": "CAPTURED", "payment_amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "refund_transaction_id": {"string": "b03cdabb-41da-4e03-9c0a-0efdb7776e13"}, "processor_integration_code": null}	2026-12-27 01:20:37.918282+00	\N	0	\N
68842bbd-0912-4af6-aa76-f3644d959dd9	46	PAYMENT	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	9ea8dd83-b71c-4808-be13-28c843dae21e	ledgerline.payments	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "68842bbd-0912-4af6-aa76-f3644d959dd9", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437727327, "recorded_at": 1798334437776515, "aggregate_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "aggregate_type": "PAYMENT", "correlation_id": "5d3493d3-5de7-434b-8466-8653ae1cc140", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798334437727327}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.727327+00	\N	0	\N
ceb4954e-e122-4123-8a4c-4f681e48f68e	47	LEDGER_TRANSACTION	7fb7a603-29de-4162-bd7a-c00a20780373	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	7fb7a603-29de-4162-bd7a-c00a20780373	ledgerline.ledger.transactions	7fb7a603-29de-4162-bd7a-c00a20780373	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "4f5ad94a-d595-4ff3-b3a0-64a744cfade9", "direction": "DEBIT", "account_id": "0db85067-527e-4e91-803f-b8cf6a0ad11c", "amount_minor": 4000, "account_version": 14}, {"currency": "USD", "entry_id": "6eef2c98-1a22-4aec-b5b4-0a0a3bec3c63", "direction": "CREDIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 4000, "account_version": 8}], "envelope": {"event_id": "ceb4954e-e122-4123-8a4c-4f681e48f68e", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334437796944, "recorded_at": 1798334437821910, "aggregate_id": "7fb7a603-29de-4162-bd7a-c00a20780373", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "5d3493d3-5de7-434b-8466-8653ae1cc140", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 17, "description": {"string": "Capture of hold bd5091d0-d41a-4702-9fcc-39b73c9ddc7a"}, "effective_at": 1798334437796944, "transaction_id": "7fb7a603-29de-4162-bd7a-c00a20780373", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:37.785014+00	\N	0	\N
50abb975-6c0c-4741-904c-079c683fc18e	48	LEDGER_TRANSACTION	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	ledgerline.ledger.transactions	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "dd26aad4-15a2-44c6-8a6a-e8e592530779", "direction": "DEBIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 146, "account_version": 9}, {"currency": "USD", "entry_id": "947f8afc-44a2-4faf-8750-a31410fe17ca", "direction": "CREDIT", "account_id": "c108b79c-f5ed-4fcf-8547-9c69d539a7aa", "amount_minor": 146, "account_version": 4}], "envelope": {"event_id": "50abb975-6c0c-4741-904c-079c683fc18e", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334437789119, "recorded_at": 1798334437847515, "aggregate_id": "c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "5d3493d3-5de7-434b-8466-8653ae1cc140", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 18, "description": {"string": "Fee of hold capture bd5091d0-d41a-4702-9fcc-39b73c9ddc7a"}, "effective_at": 1798334437789119, "transaction_id": "c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:37.785014+00	\N	0	\N
46eaf851-b98d-4009-b690-73328e34e8b3	49	PAYMENT	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	4f4b163b-eaf2-4cbc-b3b2-dcebcbd5fdce	ledgerline.payments	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_CAPTURED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "46eaf851-b98d-4009-b690-73328e34e8b3", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437785014, "recorded_at": 1798334437858530, "aggregate_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "aggregate_type": "PAYMENT", "correlation_id": "5d3493d3-5de7-434b-8466-8653ae1cc140", "schema_version": 1, "aggregate_version": 3}, "fee_minor": {"long": 146}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CAPTURED", "attempt_id": null, "payment_id": "ba40f7cc-7274-46eb-982b-d2bd6c0004ee", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798334437727327}, "captured_amount_minor": {"long": 4000}, "processor_integration_code": null}	2026-12-27 01:20:37.785014+00	\N	0	\N
b8a5871d-3022-4691-b264-ddd8d0869eb2	52	PAYMENT	11aa49ec-36a6-4b8a-815a-c7c1ec4048da	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	8b0301d9-f3e0-4166-b934-6ac5472349dc	ledgerline.payments	11aa49ec-36a6-4b8a-815a-c7c1ec4048da	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b8a5871d-3022-4691-b264-ddd8d0869eb2", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437993060, "recorded_at": 1798334438002835, "aggregate_id": "11aa49ec-36a6-4b8a-815a-c7c1ec4048da", "aggregate_type": "PAYMENT", "correlation_id": "febf4cb3-145c-4be7-a6b8-6319cac63332", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "11aa49ec-36a6-4b8a-815a-c7c1ec4048da", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798334437993060}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.99306+00	\N	0	\N
48532a76-724f-4133-8d38-3b604b72a291	53	PAYMENT	11aa49ec-36a6-4b8a-815a-c7c1ec4048da	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	7682a3c3-7a8d-4983-adf7-d7206a05a8ff	ledgerline.payments	11aa49ec-36a6-4b8a-815a-c7c1ec4048da	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "48532a76-724f-4133-8d38-3b604b72a291", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334437993060, "recorded_at": 1798334438024147, "aggregate_id": "11aa49ec-36a6-4b8a-815a-c7c1ec4048da", "aggregate_type": "PAYMENT", "correlation_id": "febf4cb3-145c-4be7-a6b8-6319cac63332", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "11aa49ec-36a6-4b8a-815a-c7c1ec4048da", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798334437993060}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:37.99306+00	\N	0	\N
9796335c-1105-403b-8982-afbb2c2247ec	54	PAYMENT	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	a7ff6296-2d50-4cd0-b306-ddc8c0f04974	ledgerline.payments	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "9796335c-1105-403b-8982-afbb2c2247ec", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334438067514, "recorded_at": 1798334438075291, "aggregate_id": "fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197", "aggregate_type": "PAYMENT", "correlation_id": "429219d8-3d6b-430f-bc5c-a6359da0644d", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CREATED", "attempt_id": null, "payment_id": "fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197", "from_status": null, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798334438067514}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:38.067514+00	\N	0	\N
46b7cb12-f8c1-450a-9ee2-6380c511cf92	55	PAYMENT	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	5b21326e-1541-4478-b74d-a772d4e2d35c	ledgerline.payments	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "46b7cb12-f8c1-450a-9ee2-6380c511cf92", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334438067514, "recorded_at": 1798334438100351, "aggregate_id": "fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197", "aggregate_type": "PAYMENT", "correlation_id": "429219d8-3d6b-430f-bc5c-a6359da0644d", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197", "from_status": {"string": "CREATED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798334438067514}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:38.067514+00	\N	0	\N
4817f957-b078-4dac-9366-0352bff6e3fa	57	LEDGER_TRANSACTION	fdc6bbaf-bb43-4592-becf-f8c319d71d6e	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	fdc6bbaf-bb43-4592-becf-f8c319d71d6e	ledgerline.ledger.transactions	fdc6bbaf-bb43-4592-becf-f8c319d71d6e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "SETTLEMENT", "reason": null, "entries": [{"currency": "USD", "entry_id": "e2c2d34e-845b-41a2-9632-dad38ae34cdb", "direction": "CREDIT", "account_id": "f7383bb0-8ed3-4e23-9744-b0c86a79018f", "amount_minor": 10500, "account_version": 6}, {"currency": "USD", "entry_id": "85f0b8bb-1036-4dd5-9c5c-75eab56d2024", "direction": "DEBIT", "account_id": "fefd6eac-4787-4599-9212-6643ac4b6916", "amount_minor": 10238, "account_version": 1}, {"currency": "USD", "entry_id": "ad24c0b0-6938-4c99-9397-7e3db6c73186", "direction": "DEBIT", "account_id": "c2536d4d-3d5f-46dc-9fc7-d80b819e75e0", "amount_minor": 262, "account_version": 1}], "envelope": {"event_id": "4817f957-b078-4dac-9366-0352bff6e3fa", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334440001484, "recorded_at": 1798334440012770, "aggregate_id": "fdc6bbaf-bb43-4592-becf-f8c319d71d6e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "2c9c9a54-7767-4a83-ba2c-76bcceb97f87", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 22, "description": {"string": "Settlement SIM-A USD 2026-12-28"}, "effective_at": 1798334440001484, "transaction_id": "fdc6bbaf-bb43-4592-becf-f8c319d71d6e", "external_reference": {"string": "settlement:383b02a8-f92a-4264-9cba-89640c328fbd"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:39.984688+00	\N	0	\N
24c48c56-d07d-47f1-9cbf-0da90b850e47	58	SETTLEMENT_BATCH	383b02a8-f92a-4264-9cba-89640c328fbd	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	settlement_batches	383b02a8-f92a-4264-9cba-89640c328fbd	ledgerline.settlement	383b02a8-f92a-4264-9cba-89640c328fbd	SettlementBatchClosed	com.ledgerline.events.v1.SettlementBatchClosed	{"batch_id": "383b02a8-f92a-4264-9cba-89640c328fbd", "currency": "USD", "envelope": {"event_id": "24c48c56-d07d-47f1-9cbf-0da90b850e47", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "SettlementBatchClosed", "occurred_at": 1798334440001484, "recorded_at": 1798334440021466, "aggregate_id": "383b02a8-f92a-4264-9cba-89640c328fbd", "aggregate_type": "SETTLEMENT_BATCH", "correlation_id": "6a6e9a59-5116-47c6-a3e7-b982fca10b6f", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798334440001484, "closed_by": "00000000-0000-0000-0000-000000000000", "fee_minor": 262, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "net_minor": 10238, "item_count": 5, "gross_minor": 10500, "processor_id": "3f62c8b7-e702-4f32-b826-497cfff2410b", "late_item_count": 0, "settlement_date": 20815, "integration_code": "SIM-A", "settlement_transaction_id": {"string": "fdc6bbaf-bb43-4592-becf-f8c319d71d6e"}}	2026-12-27 01:20:39.984688+00	\N	0	\N
ed4342c9-bfc7-401b-87dd-b67f9aa10900	56	PAYMENT	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	3	e18904ce-15c9-44ea-a4a6-cfed39993e41	payment_events	827bae49-4d80-431e-8948-1508e0a6d08d	ledgerline.payments	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_RELEASED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "ed4342c9-bfc7-401b-87dd-b67f9aa10900", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PaymentStatusChanged", "occurred_at": 1798334438143859, "recorded_at": 1798334438159690, "aggregate_id": "fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197", "aggregate_type": "PAYMENT", "correlation_id": "43850703-1da3-4112-a67d-7b658fba43bf", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "principal": "b8726818-4e3c-4374-98d2-976c750f4cb5", "to_status": "CANCELED", "attempt_id": null, "payment_id": "fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798334438067514}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 01:20:38.143859+00	\N	0	\N
5b128fba-837d-447b-ba71-42df31f1e89a	59	LEDGER_TRANSACTION	7bedfad0-8ce9-497d-b5c7-55232b8def89	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	7bedfad0-8ce9-497d-b5c7-55232b8def89	ledgerline.ledger.transactions	7bedfad0-8ce9-497d-b5c7-55232b8def89	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT", "reason": null, "entries": [{"currency": "USD", "entry_id": "9a39f65f-876f-4115-a841-1d98ef6c4d5f", "direction": "DEBIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 12814, "account_version": 14}, {"currency": "USD", "entry_id": "90b667a6-a5ee-4819-8f45-1c00c028bc9a", "direction": "CREDIT", "account_id": "bfd275ed-722e-40a1-9f85-5707b610f2e4", "amount_minor": 12814, "account_version": 1}], "envelope": {"event_id": "5b128fba-837d-447b-ba71-42df31f1e89a", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334440135198, "recorded_at": 1798334440146889, "aggregate_id": "7bedfad0-8ce9-497d-b5c7-55232b8def89", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "44fb0c1b-984f-4a52-a20c-b92b430fd940", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 23, "description": {"string": "Payout to merchant M1 for 2026-12-28"}, "effective_at": 1798334440135198, "transaction_id": "7bedfad0-8ce9-497d-b5c7-55232b8def89", "external_reference": {"string": "payout:13509fed-4e5e-4fa6-bbdd-c950b0c063a4"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:40.102343+00	\N	0	\N
b01e0636-a5b3-4ee7-8fff-61ebc2966cd9	60	PAYOUT	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payout_events	e1bbd9e3-135f-4d02-b5a0-d4fead3a00af	ledgerline.payouts	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	PayoutCreated	com.ledgerline.events.v1.PayoutCreated	{"currency": "USD", "envelope": {"event_id": "b01e0636-a5b3-4ee7-8fff-61ebc2966cd9", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PayoutCreated", "occurred_at": 1798334440135198, "recorded_at": 1798334440191861, "aggregate_id": "13509fed-4e5e-4fa6-bbdd-c950b0c063a4", "aggregate_type": "PAYOUT", "correlation_id": "14255b3b-c3a5-4f79-aa4f-9fd6e67f406a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "payout_id": "13509fed-4e5e-4fa6-bbdd-c950b0c063a4", "item_count": 8, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "payout_date": 20815, "amount_minor": 12814, "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "7bedfad0-8ce9-497d-b5c7-55232b8def89"}	2026-12-27 01:20:40.102343+00	\N	0	\N
4c3163a7-c396-44ee-b8ab-d3658f822e22	61	PAYOUT	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payout_events	539c733f-f2cd-4d6f-aa75-dfde67d853d4	ledgerline.payouts	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	PayoutSubmitted	com.ledgerline.events.v1.PayoutSubmitted	{"currency": "USD", "envelope": {"event_id": "4c3163a7-c396-44ee-b8ab-d3658f822e22", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PayoutSubmitted", "occurred_at": 1798334440228867, "recorded_at": 1798334440238271, "aggregate_id": "13509fed-4e5e-4fa6-bbdd-c950b0c063a4", "aggregate_type": "PAYOUT", "correlation_id": "3560ed70-d152-4383-ba73-75dedb8bdaa3", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "payout_id": "13509fed-4e5e-4fa6-bbdd-c950b0c063a4", "item_count": 8, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "payout_date": 20815, "amount_minor": 12814, "submitted_at": 1798334440228867, "payout_file_id": "e78ee873-2651-3a8d-bfea-8223d0a95f36", "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "7bedfad0-8ce9-497d-b5c7-55232b8def89"}	2026-12-27 01:20:40.216896+00	\N	0	\N
be671504-f70c-4824-bbf0-e2a0d65f17af	62	LEDGER_TRANSACTION	a150728c-2f0f-4455-9f2a-90248c430a67	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	a150728c-2f0f-4455-9f2a-90248c430a67	ledgerline.ledger.transactions	a150728c-2f0f-4455-9f2a-90248c430a67	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT_REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "88f52c45-5305-43d1-a2ef-95148c26d995", "direction": "CREDIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 12814, "account_version": 15}, {"currency": "USD", "entry_id": "2408ede1-b106-4280-aa6e-1e6ea249054f", "direction": "DEBIT", "account_id": "bfd275ed-722e-40a1-9f85-5707b610f2e4", "amount_minor": 12814, "account_version": 2}], "envelope": {"event_id": "be671504-f70c-4824-bbf0-e2a0d65f17af", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334440290462, "recorded_at": 1798334440299967, "aggregate_id": "a150728c-2f0f-4455-9f2a-90248c430a67", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "023a2b25-beb7-401b-8358-df0b25cb06df", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 24, "description": {"string": "Payout 13509fed-4e5e-4fa6-bbdd-c950b0c063a4 returned"}, "effective_at": 1798334440290462, "transaction_id": "a150728c-2f0f-4455-9f2a-90248c430a67", "external_reference": {"string": "payout:13509fed-4e5e-4fa6-bbdd-c950b0c063a4"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:40.287113+00	\N	0	\N
cf4c7710-a30d-4713-a6fc-5303293d5004	64	LEDGER_TRANSACTION	01de40af-691c-4cc5-8c3c-1ce26a87d54e	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	01de40af-691c-4cc5-8c3c-1ce26a87d54e	ledgerline.ledger.transactions	01de40af-691c-4cc5-8c3c-1ce26a87d54e	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT", "reason": null, "entries": [{"currency": "USD", "entry_id": "3e371b29-039a-4369-905e-b0a8134b168d", "direction": "DEBIT", "account_id": "86734fdd-eab9-4851-8df9-15bce67c6d29", "amount_minor": 12814, "account_version": 16}, {"currency": "USD", "entry_id": "3dc0116b-d9fb-473b-a65e-470b28fa3aec", "direction": "CREDIT", "account_id": "bfd275ed-722e-40a1-9f85-5707b610f2e4", "amount_minor": 12814, "account_version": 3}], "envelope": {"event_id": "cf4c7710-a30d-4713-a6fc-5303293d5004", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334440379691, "recorded_at": 1798334440390577, "aggregate_id": "01de40af-691c-4cc5-8c3c-1ce26a87d54e", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "4bbc1689-2268-4fad-806f-b0086d6c45a9", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 25, "description": {"string": "Payout to merchant M1 for 2026-12-29"}, "effective_at": 1798334440379691, "transaction_id": "01de40af-691c-4cc5-8c3c-1ce26a87d54e", "external_reference": {"string": "payout:334770af-54b6-4948-9c10-d814c3363236"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:40.364118+00	\N	0	\N
a91ab853-ffdf-4ba0-8f5c-26698612ab83	65	PAYOUT	334770af-54b6-4948-9c10-d814c3363236	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	payout_events	c7b0ba5b-d4a1-4995-8190-d6849e22f01f	ledgerline.payouts	334770af-54b6-4948-9c10-d814c3363236	PayoutCreated	com.ledgerline.events.v1.PayoutCreated	{"currency": "USD", "envelope": {"event_id": "a91ab853-ffdf-4ba0-8f5c-26698612ab83", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PayoutCreated", "occurred_at": 1798334440379691, "recorded_at": 1798334440415927, "aggregate_id": "334770af-54b6-4948-9c10-d814c3363236", "aggregate_type": "PAYOUT", "correlation_id": "bcd45f07-f282-415e-bfba-a01627cc9f06", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "payout_id": "334770af-54b6-4948-9c10-d814c3363236", "item_count": 8, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "payout_date": 20816, "amount_minor": 12814, "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "01de40af-691c-4cc5-8c3c-1ce26a87d54e"}	2026-12-27 01:20:40.364118+00	\N	0	\N
8d8f7915-75c8-4c6c-b653-fd35fa1c3bc4	66	PAYOUT	334770af-54b6-4948-9c10-d814c3363236	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	payout_events	48a25a13-8137-4be9-a471-a056b4732123	ledgerline.payouts	334770af-54b6-4948-9c10-d814c3363236	PayoutSubmitted	com.ledgerline.events.v1.PayoutSubmitted	{"currency": "USD", "envelope": {"event_id": "8d8f7915-75c8-4c6c-b653-fd35fa1c3bc4", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "PayoutSubmitted", "occurred_at": 1798334440428459, "recorded_at": 1798334440433832, "aggregate_id": "334770af-54b6-4948-9c10-d814c3363236", "aggregate_type": "PAYOUT", "correlation_id": "8433b6b4-43b0-46d1-9b62-7733c1aee24b", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "payout_id": "334770af-54b6-4948-9c10-d814c3363236", "item_count": 8, "merchant_id": "a71a91f8-a119-44fb-acee-cc02d6f2e0e1", "payout_date": 20816, "amount_minor": 12814, "submitted_at": 1798334440428459, "payout_file_id": "01ce0156-6dda-37c9-b916-ea12a63f0db4", "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "01de40af-691c-4cc5-8c3c-1ce26a87d54e"}	2026-12-27 01:20:40.425508+00	\N	0	\N
237c4d36-72bd-4040-b7fa-6038077a780e	68	RECONCILIATION_BREAK	5ccec580-3888-4d91-be0d-664fd5f48804	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	7e2f3d91-84b2-441d-9746-ceebe62869aa	ledgerline.reconciliation	5ccec580-3888-4d91-be0d-664fd5f48804	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "AMOUNT_MISMATCH", "file_id": {"string": "c21ac112-f017-4023-b789-80a034c5acd3"}, "line_id": {"string": "f4cf679b-fa4e-4d6b-9a6f-56b2dc12b180"}, "break_id": "5ccec580-3888-4d91-be0d-664fd5f48804", "currency": "USD", "envelope": {"event_id": "237c4d36-72bd-4040-b7fa-6038077a780e", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798334440700875, "recorded_at": 1798334440709582, "aggregate_id": "5ccec580-3888-4d91-be0d-664fd5f48804", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "ba501566-b10a-465d-a320-e1a32db62d9f", "schema_version": 1, "aggregate_version": 1}, "file_kind": "SETTLEMENT_REPORT", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "opened_at": 1798334440700875, "subject_id": {"string": "3a249683-7406-4fd8-a203-50790add4ab7"}, "actual_minor": {"long": -2177}, "subject_type": "SETTLEMENT_ITEM", "expected_minor": {"long": -2000}}	2026-12-27 01:20:40.663459+00	\N	0	\N
80183562-0e11-439c-a744-6eae9f2ed76e	69	RECONCILIATION_BREAK	f4e2a75e-1d8d-4065-8a1c-d1c7288f6993	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	14950194-a70e-4cd8-bb02-937444e98ad3	ledgerline.reconciliation	f4e2a75e-1d8d-4065-8a1c-d1c7288f6993	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "AMOUNT_MISMATCH", "file_id": {"string": "c21ac112-f017-4023-b789-80a034c5acd3"}, "line_id": {"string": "5d5e76cd-4522-42e0-ae76-7b445661ebdd"}, "break_id": "f4e2a75e-1d8d-4065-8a1c-d1c7288f6993", "currency": "USD", "envelope": {"event_id": "80183562-0e11-439c-a744-6eae9f2ed76e", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798334440719887, "recorded_at": 1798334440724491, "aggregate_id": "f4e2a75e-1d8d-4065-8a1c-d1c7288f6993", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "ba501566-b10a-465d-a320-e1a32db62d9f", "schema_version": 1, "aggregate_version": 1}, "file_kind": "SETTLEMENT_REPORT", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "opened_at": 1798334440719887, "subject_id": {"string": "ced4edac-d6cd-4e8d-9b77-35612318a623"}, "actual_minor": {"long": 3699}, "subject_type": "SETTLEMENT_ITEM", "expected_minor": {"long": 3500}}	2026-12-27 01:20:40.663459+00	\N	0	\N
75f1c623-c852-45a9-96e4-9f8c055a8775	79	RECONCILIATION_BREAK	ded53574-a0a3-4e7f-8cd9-dc010d884234	2	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	f4161565-b678-41af-b10f-a7c9d20b4b94	ledgerline.reconciliation	ded53574-a0a3-4e7f-8cd9-dc010d884234	ReconciliationBreakResolved	com.ledgerline.events.v1.ReconciliationBreakResolved	{"kind": "UNEXPECTED_CREDIT", "break_id": "ded53574-a0a3-4e7f-8cd9-dc010d884234", "currency": "USD", "envelope": {"event_id": "75f1c623-c852-45a9-96e4-9f8c055a8775", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "ReconciliationBreakResolved", "occurred_at": 1798334441449445, "recorded_at": 1798334441458681, "aggregate_id": "ded53574-a0a3-4e7f-8cd9-dc010d884234", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "a6ba46b3-0802-4208-8351-52f6811799bd", "schema_version": 1, "aggregate_version": 2}, "file_kind": "BANK_STATEMENT", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "resolution": "WRITTEN_OFF", "resolved_at": 1798334441449445, "resolved_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "adjustment_transaction_id": {"string": "e53e171f-7220-4cd2-8fca-c6472e8929d1"}}	2026-12-27 01:20:41.447983+00	\N	0	\N
fefb81a8-913d-4422-ace4-c8551a7ef5ad	71	INBOUND_FILE	07e19551-e986-44e8-96d5-3f09984ecf9b	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	cc319175-1cf4-4c54-8f26-66773ba39e87	ledgerline.reconciliation	07e19551-e986-44e8-96d5-3f09984ecf9b	InboundFileIngested	com.ledgerline.events.v1.InboundFileIngested	{"kind": "PAYOUT_STATUS", "sha256": "e3c9b46314296a6b7772d69c21b0469f7e2e3ed7dee790fa8bb47f8e71a12858", "source": "SIMBANK", "status": "RECONCILED", "file_id": "07e19551-e986-44e8-96d5-3f09984ecf9b", "currency": {"string": "USD"}, "envelope": {"event_id": "fefb81a8-913d-4422-ace4-c8551a7ef5ad", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "InboundFileIngested", "occurred_at": 1798334440968404, "recorded_at": 1798334440975774, "aggregate_id": "07e19551-e986-44e8-96d5-3f09984ecf9b", "aggregate_type": "INBOUND_FILE", "correlation_id": "c123c7e0-668c-43cd-a3bd-4d10e0a3137f", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "line_count": {"int": 1}, "occurred_at": 1798334440968404, "breaks_opened": {"int": 0}, "business_date": {"int": 20816}, "reject_reason": null, "matched_line_count": {"int": 1}}	2026-12-27 01:20:40.961351+00	\N	0	\N
15934a48-5b44-40c4-95ff-b2bfd26db2cd	72	LEDGER_TRANSACTION	5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	ledgerline.ledger.transactions	5cd39d77-1ad5-4d40-b8a9-186861b7fd7c	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "BANK_DEPOSIT", "reason": null, "entries": [{"currency": "USD", "entry_id": "e07f001f-2944-44a0-b6f0-e46e7438484d", "direction": "DEBIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 10238, "account_version": 5}, {"currency": "USD", "entry_id": "2bea6694-b02d-4bba-bed3-5d27e8ed62b8", "direction": "CREDIT", "account_id": "fefd6eac-4787-4599-9212-6643ac4b6916", "amount_minor": 10238, "account_version": 2}], "envelope": {"event_id": "15934a48-5b44-40c4-95ff-b2bfd26db2cd", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334441133741, "recorded_at": 1798334441145231, "aggregate_id": "5cd39d77-1ad5-4d40-b8a9-186861b7fd7c", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a828e36a-34ad-4180-9675-5233535e08a1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 26, "description": {"string": "Bank line FIX-1 of 2026-12-27"}, "effective_at": 1798334441133741, "transaction_id": "5cd39d77-1ad5-4d40-b8a9-186861b7fd7c", "external_reference": {"string": "bank-line:b98f4114-9ac8-475a-8365-28ab950a4af3"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:41.120426+00	\N	0	\N
e73ee779-b3d4-4cbc-9a9b-a434e68d4e53	73	LEDGER_TRANSACTION	aeb7021a-d84b-45c0-b140-5071df85dcb8	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	aeb7021a-d84b-45c0-b140-5071df85dcb8	ledgerline.ledger.transactions	aeb7021a-d84b-45c0-b140-5071df85dcb8	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT_CLEARED", "reason": null, "entries": [{"currency": "USD", "entry_id": "f1479798-e4e8-4e42-bb5d-f1fc3b63c89c", "direction": "CREDIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 12814, "account_version": 6}, {"currency": "USD", "entry_id": "e8845f74-5d91-4b81-9826-039281b28f5a", "direction": "DEBIT", "account_id": "bfd275ed-722e-40a1-9f85-5707b610f2e4", "amount_minor": 12814, "account_version": 4}], "envelope": {"event_id": "e73ee779-b3d4-4cbc-9a9b-a434e68d4e53", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334441162300, "recorded_at": 1798334441172416, "aggregate_id": "aeb7021a-d84b-45c0-b140-5071df85dcb8", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a828e36a-34ad-4180-9675-5233535e08a1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 27, "description": {"string": "Bank line FIX-2 of 2026-12-27"}, "effective_at": 1798334441162300, "transaction_id": "aeb7021a-d84b-45c0-b140-5071df85dcb8", "external_reference": {"string": "bank-line:c43b735a-fb00-49c4-b6ba-7d260c969833"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:41.120426+00	\N	0	\N
811910e5-6b34-4b8d-b934-ff906f29c271	74	LEDGER_TRANSACTION	c075f37d-9736-4834-945e-6d65a518e258	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	c075f37d-9736-4834-945e-6d65a518e258	ledgerline.ledger.transactions	c075f37d-9736-4834-945e-6d65a518e258	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "BANK_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "b401634c-59e3-4f30-bf90-3b2b33f60409", "direction": "CREDIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 700, "account_version": 7}, {"currency": "USD", "entry_id": "12b14c4f-f018-4556-9392-3b4b48a7d73d", "direction": "DEBIT", "account_id": "2db53e4f-40f9-4eff-8811-9f6375dc85b3", "amount_minor": 700, "account_version": 1}], "envelope": {"event_id": "811910e5-6b34-4b8d-b934-ff906f29c271", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334441183868, "recorded_at": 1798334441196072, "aggregate_id": "c075f37d-9736-4834-945e-6d65a518e258", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a828e36a-34ad-4180-9675-5233535e08a1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 28, "description": {"string": "Bank line FIX-3 of 2026-12-27"}, "effective_at": 1798334441183868, "transaction_id": "c075f37d-9736-4834-945e-6d65a518e258", "external_reference": {"string": "bank-line:311968d3-24a1-4c0b-93d9-d6b2a2c8598e"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 01:20:41.120426+00	\N	0	\N
b3b4b46f-0a6f-4d16-b8bb-7dbeaf1944c6	75	RECONCILIATION_BREAK	ded53574-a0a3-4e7f-8cd9-dc010d884234	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	493cb174-833f-4b28-bf80-8b793a07e063	ledgerline.reconciliation	ded53574-a0a3-4e7f-8cd9-dc010d884234	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "UNEXPECTED_CREDIT", "file_id": {"string": "b62309f1-6c5b-418b-a03a-fe4ab6c0bea3"}, "line_id": {"string": "cd202e49-4395-4299-b384-7ea8ca12ffbe"}, "break_id": "ded53574-a0a3-4e7f-8cd9-dc010d884234", "currency": "USD", "envelope": {"event_id": "b3b4b46f-0a6f-4d16-b8bb-7dbeaf1944c6", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798334441203678, "recorded_at": 1798334441209507, "aggregate_id": "ded53574-a0a3-4e7f-8cd9-dc010d884234", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "a828e36a-34ad-4180-9675-5233535e08a1", "schema_version": 1, "aggregate_version": 1}, "file_kind": "BANK_STATEMENT", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "opened_at": 1798334441203678, "subject_id": {"string": "cd202e49-4395-4299-b384-7ea8ca12ffbe"}, "actual_minor": {"long": 1}, "subject_type": "STATEMENT_LINE", "expected_minor": null}	2026-12-27 01:20:41.120426+00	\N	0	\N
3166c3ba-1542-4ec2-978e-8838144bd172	76	RECONCILIATION_BREAK	9474943c-c456-44a7-9314-e5925d117ec1	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	61f241e0-f2e1-4a9c-b03b-0f7992fad20e	ledgerline.reconciliation	9474943c-c456-44a7-9314-e5925d117ec1	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "CASH_BALANCE_DIFFERENCE", "file_id": {"string": "b62309f1-6c5b-418b-a03a-fe4ab6c0bea3"}, "line_id": null, "break_id": "9474943c-c456-44a7-9314-e5925d117ec1", "currency": "USD", "envelope": {"event_id": "3166c3ba-1542-4ec2-978e-8838144bd172", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798334441227080, "recorded_at": 1798334441232325, "aggregate_id": "9474943c-c456-44a7-9314-e5925d117ec1", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "a828e36a-34ad-4180-9675-5233535e08a1", "schema_version": 1, "aggregate_version": 1}, "file_kind": "BANK_STATEMENT", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "opened_at": 1798334441227080, "subject_id": null, "actual_minor": {"long": 149225}, "subject_type": "BANK_CASH", "expected_minor": {"long": 96725}}	2026-12-27 01:20:41.120426+00	\N	0	\N
4e2783d5-1913-48ba-8f6a-1a583e87b9b6	77	INBOUND_FILE	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	reconciliation_events	e832ec60-ad87-4e19-9c3d-cd2fbda0b1cc	ledgerline.reconciliation	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	InboundFileIngested	com.ledgerline.events.v1.InboundFileIngested	{"kind": "BANK_STATEMENT", "sha256": "0a8c8edfd2421fa5644450a8f7ae904786872b34f861b88f9c7cfad58e16ad9e", "source": "SIMBANK", "status": "RECONCILED", "file_id": "b62309f1-6c5b-418b-a03a-fe4ab6c0bea3", "currency": {"string": "USD"}, "envelope": {"event_id": "4e2783d5-1913-48ba-8f6a-1a583e87b9b6", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "InboundFileIngested", "occurred_at": 1798334441234513, "recorded_at": 1798334441243216, "aggregate_id": "b62309f1-6c5b-418b-a03a-fe4ab6c0bea3", "aggregate_type": "INBOUND_FILE", "correlation_id": "a828e36a-34ad-4180-9675-5233535e08a1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "line_count": {"int": 4}, "occurred_at": 1798334441234513, "breaks_opened": {"int": 2}, "business_date": {"int": 20814}, "reject_reason": null, "matched_line_count": {"int": 3}}	2026-12-27 01:20:41.120426+00	\N	0	\N
10eb1a47-ecba-4bae-8055-961b758a6d93	78	LEDGER_TRANSACTION	e53e171f-7220-4cd2-8fca-c6472e8929d1	1	e18904ce-15c9-44ea-a4a6-cfed39993e41	ledger_transactions	e53e171f-7220-4cd2-8fca-c6472e8929d1	ledgerline.ledger.transactions	e53e171f-7220-4cd2-8fca-c6472e8929d1	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "unidentified bank credit"}, "entries": [{"currency": "USD", "entry_id": "99405a78-6e47-4ce5-8c28-e759d2372a90", "direction": "DEBIT", "account_id": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "amount_minor": 1, "account_version": 8}, {"currency": "USD", "entry_id": "5be050e1-795f-48b8-8909-d9d462a19e6a", "direction": "CREDIT", "account_id": "a5ec966e-437f-4ed7-8a1f-f4b78a0aa127", "amount_minor": 1, "account_version": 2}], "envelope": {"event_id": "10eb1a47-ecba-4bae-8055-961b758a6d93", "producer": "ledger-service", "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "event_type": "LedgerTransactionPosted", "occurred_at": 1798334441402900, "recorded_at": 1798334441415322, "aggregate_id": "e53e171f-7220-4cd2-8fca-c6472e8929d1", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "42082287-ebd9-41ff-a664-39b2f0f11f8c", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "e18904ce-15c9-44ea-a4a6-cfed39993e41", "created_by": "b8726818-4e3c-4374-98d2-976c750f4cb5", "booking_seq": 29, "description": null, "effective_at": 1798334441402900, "transaction_id": "e53e171f-7220-4cd2-8fca-c6472e8929d1", "external_reference": null, "adjusts_transaction_id": {"string": "5cd39d77-1ad5-4d40-b8a9-186861b7fd7c"}, "reverses_transaction_id": null}	2026-12-27 01:20:41.394726+00	\N	0	\N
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
46fcb1e0-7ef5-40db-9f64-02d8214f2235	7856b520-eef7-43d0-a092-8bbf0e1f407d	3f62c8b7-e702-4f32-b826-497cfff2410b	AUTHORIZE	SEND	pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_authorize_1	1	10000	2026-12-27 01:20:36.361436+00	2026-12-27 01:20:36.444008+00	SUCCEEDED	\N	CALLBACK	0	2026-12-27 01:20:36.296721+00	\N
67f26f00-0be9-4138-82fc-02b5291b2414	7856b520-eef7-43d0-a092-8bbf0e1f407d	3f62c8b7-e702-4f32-b826-497cfff2410b	CAPTURE	SEND	pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_capture_1	2	10000	2026-12-27 01:20:36.491885+00	2026-12-27 01:20:36.525835+00	SUCCEEDED	200	\N	5	2026-12-27 01:20:36.480783+00	\N
7b31f81e-0210-4c69-a7fc-88aeb8c765f7	7856b520-eef7-43d0-a092-8bbf0e1f407d	3f62c8b7-e702-4f32-b826-497cfff2410b	REFUND	SEND	pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_refund_bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17_1	3	3000	2026-12-27 01:20:36.681197+00	2026-12-27 01:20:36.721942+00	SUCCEEDED	200	\N	2	2026-12-27 01:20:36.674398+00	bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17
a3c3f109-859f-494f-89dd-80f2184fa052	3f631382-48d8-4c2e-b323-232477e8467a	3f62c8b7-e702-4f32-b826-497cfff2410b	AUTHORIZE	SEND	pay_3f631382-48d8-4c2e-b323-232477e8467a_authorize_1	1	2000	2026-12-27 01:20:36.821973+00	2026-12-27 01:20:36.83929+00	SUCCEEDED	200	\N	2	2026-12-27 01:20:36.804917+00	\N
e2931cfd-60d6-4710-8295-27a7907904df	3f631382-48d8-4c2e-b323-232477e8467a	3f62c8b7-e702-4f32-b826-497cfff2410b	CAPTURE	SEND	pay_3f631382-48d8-4c2e-b323-232477e8467a_capture_1	2	2000	2026-12-27 01:20:36.864156+00	2026-12-27 01:20:36.88186+00	SUCCEEDED	200	\N	2	2026-12-27 01:20:36.855158+00	\N
617a7360-d218-4add-913d-40ebcadc7b05	3f631382-48d8-4c2e-b323-232477e8467a	3f62c8b7-e702-4f32-b826-497cfff2410b	REFUND	SEND	pay_3f631382-48d8-4c2e-b323-232477e8467a_refund_c57c3e3e-c659-4dff-905c-d994ce046e17_1	3	2000	2026-12-27 01:20:36.965168+00	2026-12-27 01:20:36.987142+00	SUCCEEDED	200	\N	2	2026-12-27 01:20:36.962058+00	c57c3e3e-c659-4dff-905c-d994ce046e17
6c1bbf94-aaf9-469e-9ae3-4000cae95328	9a0d78d4-3414-4cb2-9a88-d89da436d610	3f62c8b7-e702-4f32-b826-497cfff2410b	AUTHORIZE	SEND	pay_9a0d78d4-3414-4cb2-9a88-d89da436d610_authorize_1	1	5000	2026-12-27 01:20:37.067022+00	2026-12-27 01:20:37.082938+00	SUCCEEDED	200	\N	2	2026-12-27 01:20:37.052919+00	\N
22b774c3-68f7-4c48-94e7-6df56ad335ce	9a0d78d4-3414-4cb2-9a88-d89da436d610	3f62c8b7-e702-4f32-b826-497cfff2410b	CAPTURE	SEND	pay_9a0d78d4-3414-4cb2-9a88-d89da436d610_capture_1	2	3500	2026-12-27 01:20:37.149465+00	2026-12-27 01:20:37.166779+00	SUCCEEDED	200	\N	2	2026-12-27 01:20:37.141367+00	\N
1f507c82-72d2-4175-8ce4-0cff936be141	fd14ff27-69ac-4090-b96c-afaeceb22fbf	3f62c8b7-e702-4f32-b826-497cfff2410b	AUTHORIZE	SEND	pay_fd14ff27-69ac-4090-b96c-afaeceb22fbf_authorize_1	1	1500	2026-12-27 01:20:37.292034+00	2026-12-27 01:20:37.31311+00	SUCCEEDED	200	\N	3	2026-12-27 01:20:37.270725+00	\N
6107ec06-9ca1-4be5-bb06-d9115d3d988f	fd14ff27-69ac-4090-b96c-afaeceb22fbf	3f62c8b7-e702-4f32-b826-497cfff2410b	CANCEL	SEND	pay_fd14ff27-69ac-4090-b96c-afaeceb22fbf_cancel_1	2	\N	2026-12-27 01:20:37.398759+00	2026-12-27 01:20:37.419986+00	SUCCEEDED	200	\N	3	2026-12-27 01:20:37.389202+00	\N
34077e48-f7d4-484a-a2da-1ad253b381f7	ee90c6aa-1adf-49d2-9a46-811b4532db81	3f62c8b7-e702-4f32-b826-497cfff2410b	AUTHORIZE	SEND	pay_ee90c6aa-1adf-49d2-9a46-811b4532db81_authorize_1	1	6000	2026-12-27 01:20:37.514907+00	2026-12-27 01:20:37.538612+00	SUCCEEDED	200	\N	3	2026-12-27 01:20:37.49161+00	\N
78688c61-2d18-4041-9d15-3b6876ddfaa2	9f30c199-87b7-4049-a75c-81552f3fb7fe	3f62c8b7-e702-4f32-b826-497cfff2410b	AUTHORIZE	SEND	pay_9f30c199-87b7-4049-a75c-81552f3fb7fe_authorize_1	1	2000	2026-12-27 01:20:37.639204+00	2026-12-27 01:20:37.659806+00	DECLINED	200	\N	2	2026-12-27 01:20:37.617176+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
7326a42a-7f56-429b-b63d-d45684edee28	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.296721+00
6dbf5091-0fe9-4b14-942b-96377bb787ac	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	46fcb1e0-7ef5-40db-9f64-02d8214f2235	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.296721+00
13d906ed-80d0-41bf-9ce2-45f4b6b149ff	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	46fcb1e0-7ef5-40db-9f64-02d8214f2235	00000000-0000-0000-0000-000000000000	2026-12-27 01:20:36.426184+00
4afe0dc2-8135-425a-857e-fd1b639ac676	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	67f26f00-0be9-4138-82fc-02b5291b2414	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.480783+00
e5989437-5982-4068-89c3-dde4b6dc97cd	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	67f26f00-0be9-4138-82fc-02b5291b2414	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.521241+00
45ae4acd-34f2-4876-8c54-07bf6171c2c0	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	6	CAPTURED	CAPTURED	REFUND_SENT	7b31f81e-0210-4c69-a7fc-88aeb8c765f7	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.674398+00
1bb3554d-79c3-45c6-9e09-97dd1c0003cc	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	7b31f81e-0210-4c69-a7fc-88aeb8c765f7	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.716251+00
d0738225-fc35-45f8-9a61-97193f6b7d01	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.804917+00
09584965-5b19-49da-b626-8a89793b42c8	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	a3c3f109-859f-494f-89dd-80f2184fa052	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.804917+00
6b2e6cea-b052-4044-83c1-6290a18ccd54	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	a3c3f109-859f-494f-89dd-80f2184fa052	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.836451+00
87182247-4659-452c-8b82-85331d4933a2	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	e2931cfd-60d6-4710-8295-27a7907904df	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.855158+00
bacc8415-eae6-4c86-9e05-8fbf59711aad	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	e2931cfd-60d6-4710-8295-27a7907904df	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.878505+00
a829cada-53a4-43d8-8337-60e65f4961d7	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	6	CAPTURED	CAPTURED	REFUND_SENT	617a7360-d218-4add-913d-40ebcadc7b05	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.962058+00
e79c322d-bc46-4c76-9769-d5a32b86fb75	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	617a7360-d218-4add-913d-40ebcadc7b05	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.983362+00
cf533e5d-a971-486b-a5a1-e613126c607e	9a0d78d4-3414-4cb2-9a88-d89da436d610	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.052919+00
40b34668-ce85-4b56-a54e-db4e76829dbc	9a0d78d4-3414-4cb2-9a88-d89da436d610	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	6c1bbf94-aaf9-469e-9ae3-4000cae95328	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.052919+00
388fd51e-c560-4d1e-80e9-f5614c6c378d	9a0d78d4-3414-4cb2-9a88-d89da436d610	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	6c1bbf94-aaf9-469e-9ae3-4000cae95328	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.080452+00
fba89e86-0822-4163-981f-9b80a87330ca	9a0d78d4-3414-4cb2-9a88-d89da436d610	e18904ce-15c9-44ea-a4a6-cfed39993e41	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	22b774c3-68f7-4c48-94e7-6df56ad335ce	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.141367+00
6e970ff8-21d6-41a9-80fc-94e20d4ba562	9a0d78d4-3414-4cb2-9a88-d89da436d610	e18904ce-15c9-44ea-a4a6-cfed39993e41	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	22b774c3-68f7-4c48-94e7-6df56ad335ce	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.163498+00
e83bdcf4-319f-4345-a956-c3312bf4b086	fd14ff27-69ac-4090-b96c-afaeceb22fbf	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.270725+00
e28eacd8-68e3-4ab7-8ee2-52f6f2c43924	fd14ff27-69ac-4090-b96c-afaeceb22fbf	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	1f507c82-72d2-4175-8ce4-0cff936be141	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.270725+00
c6af03d8-4fc3-4ba5-b733-ccb9fa032f97	fd14ff27-69ac-4090-b96c-afaeceb22fbf	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	1f507c82-72d2-4175-8ce4-0cff936be141	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.310532+00
97241105-7039-4e4f-9ae8-f8d23fb264b8	fd14ff27-69ac-4090-b96c-afaeceb22fbf	e18904ce-15c9-44ea-a4a6-cfed39993e41	4	AUTHORIZED	CANCELING	CANCEL_SENT	6107ec06-9ca1-4be5-bb06-d9115d3d988f	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.389202+00
19947cc5-7c58-4db8-bd9d-7590f15253e8	fd14ff27-69ac-4090-b96c-afaeceb22fbf	e18904ce-15c9-44ea-a4a6-cfed39993e41	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	6107ec06-9ca1-4be5-bb06-d9115d3d988f	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.417177+00
1d60e771-8bbe-497b-8e81-ba2af3c331bd	ee90c6aa-1adf-49d2-9a46-811b4532db81	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.49161+00
8b2ce085-e51f-4351-8cc0-7a545baa68c9	ee90c6aa-1adf-49d2-9a46-811b4532db81	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	34077e48-f7d4-484a-a2da-1ad253b381f7	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.49161+00
b2a7c14d-23e1-4dfe-ab69-ca003f248b41	ee90c6aa-1adf-49d2-9a46-811b4532db81	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	34077e48-f7d4-484a-a2da-1ad253b381f7	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.535251+00
9903097c-bdcd-4eaf-868a-909eeef3a8c1	9f30c199-87b7-4049-a75c-81552f3fb7fe	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.617176+00
b2543f64-72cd-424b-a4c7-41b0647975e1	9f30c199-87b7-4049-a75c-81552f3fb7fe	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	78688c61-2d18-4041-9d15-3b6876ddfaa2	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.617176+00
faaae841-82a5-477c-83fc-e8cfa2b1eace	9f30c199-87b7-4049-a75c-81552f3fb7fe	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	78688c61-2d18-4041-9d15-3b6876ddfaa2	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.657018+00
7999b360-30bb-437f-a3c0-245031920d0d	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.727327+00
9ea8dd83-b71c-4808-be13-28c843dae21e	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.727327+00
4f4b163b-eaf2-4cbc-b3b2-dcebcbd5fdce	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.785014+00
b8c6ec26-0df9-4537-9cf4-1e5240438ea2	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	e18904ce-15c9-44ea-a4a6-cfed39993e41	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.918282+00
8b0301d9-f3e0-4166-b934-6ac5472349dc	11aa49ec-36a6-4b8a-815a-c7c1ec4048da	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.99306+00
7682a3c3-7a8d-4983-adf7-d7206a05a8ff	11aa49ec-36a6-4b8a-815a-c7c1ec4048da	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.99306+00
a7ff6296-2d50-4cd0-b306-ddc8c0f04974	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	e18904ce-15c9-44ea-a4a6-cfed39993e41	1	\N	CREATED	CREATED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:38.067514+00
5b21326e-1541-4478-b74d-a772d4e2d35c	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	e18904ce-15c9-44ea-a4a6-cfed39993e41	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:38.067514+00
827bae49-4d80-431e-8948-1508e0a6d08d	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	e18904ce-15c9-44ea-a4a6-cfed39993e41	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:38.143859+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
b8726818-4e3c-4374-98d2-976c750f4cb5	d816d783-7e43-49d4-a8c2-d410b2d43123	CREATE_PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	\\x19174b53a256989bea6940f1aed30307c11766f4ffcfa6255473f91300376c57	2026-12-27 01:20:36.296721+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	16616358-63d8-4387-868a-9658cd1fdc70	REFUND_PAYMENT	7856b520-eef7-43d0-a092-8bbf0e1f407d	\\x98c0f7400ff18005a6835f838a9c88b7ff2f72eced14502a7ef7368ac9cd56bd	2026-12-27 01:20:36.674398+00	bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17
b8726818-4e3c-4374-98d2-976c750f4cb5	c47e5f8e-010e-4f3d-9d4e-dafa18ea3988	CREATE_PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	\\x7b1ddda8a5a14b2995776f013a401837450f001c7c536d4149769b43c9404f4e	2026-12-27 01:20:36.804917+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	98807027-6cd0-4851-9c8b-86f3ee42dcff	REFUND_PAYMENT	3f631382-48d8-4c2e-b323-232477e8467a	\\x5e132db95b4c55ce297409cf7ea9d21d1de2cb05840acd37443e4e7f74d7a6be	2026-12-27 01:20:36.962058+00	c57c3e3e-c659-4dff-905c-d994ce046e17
b8726818-4e3c-4374-98d2-976c750f4cb5	4930c37a-4d17-425c-8ac6-41a31281c48b	CREATE_PAYMENT	9a0d78d4-3414-4cb2-9a88-d89da436d610	\\x4253ecde6c72a44c6ddb86e0c39d10623f9c25a337a46e8aca6c8a480766520a	2026-12-27 01:20:37.052919+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	7c340b02-0298-494b-9426-a83b99ace7b2	CAPTURE_PAYMENT	9a0d78d4-3414-4cb2-9a88-d89da436d610	\\x3f24b9ba7551effbbc23205bbbe5ae9570b47f2d256681207eb2f52fc139024e	2026-12-27 01:20:37.141367+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	ddfc9f90-05b1-4064-a31d-74ee56eb8622	CREATE_PAYMENT	fd14ff27-69ac-4090-b96c-afaeceb22fbf	\\xefe4cd55a7bdaff9658d5d6e0bf6a945ade6264fb5df772d20f115620f001805	2026-12-27 01:20:37.270725+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	d432237d-bb93-4cd8-8742-826809c167a3	CANCEL_PAYMENT	fd14ff27-69ac-4090-b96c-afaeceb22fbf	\\x4569bf1800f6fd2cfa6f4f297c0f431deadd939815389e05621f2104239e0007	2026-12-27 01:20:37.389202+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	fa434803-fa7c-4425-b5e6-b813013aa0e7	CREATE_PAYMENT	ee90c6aa-1adf-49d2-9a46-811b4532db81	\\x0151df1996bc5804bf6d1609153e8f52d500cfef7bf3a4cf8b62ed59969510fa	2026-12-27 01:20:37.49161+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	01509e11-c38b-4d34-b5ee-fe96d30b28fa	CREATE_PAYMENT	9f30c199-87b7-4049-a75c-81552f3fb7fe	\\xa7a9ead865080677eabfbd03546da856c7ec762c11636ee130bd9367332e319e	2026-12-27 01:20:37.617176+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	b53e7c1d-1638-472a-bff9-de41f81bd0c3	CREATE_PAYMENT	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	\\x1cf42cee495163f72cbb7f517d95f94e3226d83cc044f76ccfa7d1ce30ad6366	2026-12-27 01:20:37.727327+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	661d2efb-c9d6-421d-9426-cb69e77799aa	REFUND_PAYMENT	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	\\x0dcdc768b1db7baa4b0ad47f3b7a5d75fc57e8e03ff3fedd87a898caf901de47	2026-12-27 01:20:37.918282+00	a3ffcbe5-2235-406c-b097-f662a25c3970
b8726818-4e3c-4374-98d2-976c750f4cb5	34909715-fdf3-4043-b265-c07a4016dc65	CREATE_PAYMENT	11aa49ec-36a6-4b8a-815a-c7c1ec4048da	\\xd5338d80eb70389c760b41bfbebd03ba62e52e80d1dcd7dffe76bda9217e08f1	2026-12-27 01:20:37.99306+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	26aa668f-db88-4a53-a2b8-8aa499178c42	CREATE_PAYMENT	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	\\x97e264f22012547e7854060ab476570fae124f5fa457f9cf2f06a33fbd10a4f8	2026-12-27 01:20:38.067514+00	\N
b8726818-4e3c-4374-98d2-976c750f4cb5	f73ce33a-0c22-4934-9d5c-66bf7a8c6345	CANCEL_PAYMENT	fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	\\xdce2871f9ed150fbd09e28b40730693a20dbc7ca28d4e40ff751df80c96c1ec8	2026-12-27 01:20:38.143859+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	3f62c8b7-e702-4f32-b826-497cfff2410b	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.296721+00	2026-12-27 01:20:36.716251+00	5	\N	2027-01-03 01:20:36.361436+00
3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	3f62c8b7-e702-4f32-b826-497cfff2410b	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	98035145-185c-4391-aec3-274827f11494	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.804917+00	2026-12-27 01:20:36.983362+00	5	\N	2027-01-03 01:20:36.821973+00
9a0d78d4-3414-4cb2-9a88-d89da436d610	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	3f62c8b7-e702-4f32-b826-497cfff2410b	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.052919+00	2026-12-27 01:20:37.163498+00	4	\N	2027-01-03 01:20:37.067022+00
fd14ff27-69ac-4090-b96c-afaeceb22fbf	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	3f62c8b7-e702-4f32-b826-497cfff2410b	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.270725+00	2026-12-27 01:20:37.417177+00	4	\N	2027-01-03 01:20:37.292034+00
ee90c6aa-1adf-49d2-9a46-811b4532db81	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	3f62c8b7-e702-4f32-b826-497cfff2410b	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.49161+00	2026-12-27 01:20:37.535251+00	2	\N	2027-01-03 01:20:37.514907+00
9f30c199-87b7-4049-a75c-81552f3fb7fe	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	3f62c8b7-e702-4f32-b826-497cfff2410b	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.617176+00	2026-12-27 01:20:37.657018+00	2	\N	\N
ba40f7cc-7274-46eb-982b-d2bd6c0004ee	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	WALLET	4000	USD	AUTOMATIC	\N	0db85067-527e-4e91-803f-b8cf6a0ad11c	bd5091d0-d41a-4702-9fcc-39b73c9ddc7a	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	\N	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.727327+00	2026-12-27 01:20:37.918282+00	3	\N	2027-01-03 01:20:37.745373+00
11aa49ec-36a6-4b8a-815a-c7c1ec4048da	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	WALLET	800	USD	MANUAL	\N	0db85067-527e-4e91-803f-b8cf6a0ad11c	8f764e39-fe8f-43da-b265-7befd1c9bdf1	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.99306+00	2026-12-27 01:20:37.99306+00	1	\N	2027-01-03 01:20:38.006104+00
fe5fcdc3-7797-4395-a5a2-1ae8b3ce8197	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	WALLET	600	USD	MANUAL	\N	0db85067-527e-4e91-803f-b8cf6a0ad11c	2d0e6056-7b84-4995-8adc-6e8ecfce5ef8	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:38.067514+00	2026-12-27 01:20:38.143859+00	2	\N	2027-01-03 01:20:38.080386+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17	7856b520-eef7-43d0-a092-8bbf0e1f407d	e18904ce-15c9-44ea-a4a6-cfed39993e41	3000	customer request	SUCCEEDED	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.681197+00	2026-12-27 01:20:36.743574+00	2026-12-27 01:20:36.716251+00
c57c3e3e-c659-4dff-905c-d994ce046e17	3f631382-48d8-4c2e-b323-232477e8467a	e18904ce-15c9-44ea-a4a6-cfed39993e41	2000	customer request	SUCCEEDED	0a737c66-d1fc-4a31-905c-d87de0980191	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:36.965168+00	2026-12-27 01:20:37.00435+00	2026-12-27 01:20:36.983362+00
a3ffcbe5-2235-406c-b097-f662a25c3970	ba40f7cc-7274-46eb-982b-d2bd6c0004ee	e18904ce-15c9-44ea-a4a6-cfed39993e41	1000	customer request	SUCCEEDED	b03cdabb-41da-4e03-9c0a-0efdb7776e13	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:37.921821+00	2026-12-27 01:20:37.942321+00	2026-12-27 01:20:37.918282+00
\.


--
-- Data for Name: payout_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_events (id, payout_id, ledger_id, merchant_id, status, occurred_at, created_at) FROM stdin;
e1bbd9e3-135f-4d02-b5a0-d4fead3a00af	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CREATED	2026-12-27 01:20:40.135198+00	2026-12-27 01:20:40.102343+00
539c733f-f2cd-4d6f-aa75-dfde67d853d4	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	SUBMITTED	2026-12-27 01:20:40.228867+00	2026-12-27 01:20:40.216896+00
bf0d714e-6765-48cd-9884-133de4ba4d95	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	RETURNED	2026-12-27 01:20:40.290462+00	2026-12-27 01:20:40.287113+00
c7b0ba5b-d4a1-4995-8190-d6849e22f01f	334770af-54b6-4948-9c10-d814c3363236	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	CREATED	2026-12-27 01:20:40.379691+00	2026-12-27 01:20:40.364118+00
48a25a13-8137-4be9-a471-a056b4732123	334770af-54b6-4948-9c10-d814c3363236	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	SUBMITTED	2026-12-27 01:20:40.428459+00	2026-12-27 01:20:40.425508+00
81ac1c6f-a0a6-4420-8442-ee226edc6e23	334770af-54b6-4948-9c10-d814c3363236	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	PAID	2026-12-27 01:20:40.468149+00	2026-12-27 01:20:40.467704+00
\.


--
-- Data for Name: payout_files; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_files (id, ledger_id, currency, payout_date, file_sequence, format_version, payout_count, total_minor, sha256, created_by_api_key_id, created_at) FROM stdin;
e78ee873-2651-3a8d-bfea-8223d0a95f36	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	2026-12-28	1	LLPAYOUT-1	1	12814	43426180f671e4cfb2e17f8f24e01eb19e6f455ecba82827f8dc6d45a43c3601	00000000-0000-0000-0000-000000000000	2026-12-27 01:20:40.228867+00
01ce0156-6dda-37c9-b916-ea12a63f0db4	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	2026-12-29	1	LLPAYOUT-1	1	12814	7d4bb29cba66efe2817136ffe211a2decedb69e2bf39bcd3e03a0b9c6e2677a2	00000000-0000-0000-0000-000000000000	2026-12-27 01:20:40.428459+00
\.


--
-- Data for Name: payout_integrity_incidents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_integrity_incidents (id, ledger_id, payout_id, operation, sql_state, detail, occurred_at, resolved_at, resolved_by_api_key_id, resolution_note) FROM stdin;
\.


--
-- Data for Name: payout_items; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_items (id, payout_id, source_transaction_id, movement, merchant_amount_minor, active, created_at, deactivated_at) FROM stdin;
da0ca96a-61c1-43f3-b206-79913ad55079	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	CAPTURE	9680	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
95f40616-6f7c-42d8-b607-f18e2aa00f22	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	REFUND	-3000	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
e0ceac5b-182b-4b51-bc59-0f163fed4f6c	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	98035145-185c-4391-aec3-274827f11494	CAPTURE	1912	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
c2e8c1cb-e351-44a4-b915-3a820f2432fe	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	0a737c66-d1fc-4a31-905c-d87de0980191	REFUND	-2000	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
05a856c6-b38c-4b34-b3e2-b92bbd657cee	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	CAPTURE	3368	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
e0215b9b-fcbb-4a13-a9d9-d0e2dbf511f3	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	FEE	-146	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
331f0304-b36e-4615-acb1-1db3e62e16d8	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	7fb7a603-29de-4162-bd7a-c00a20780373	CAPTURE	4000	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
34c1ddf6-0969-4215-b2de-4735994f80d8	13509fed-4e5e-4fa6-bbdd-c950b0c063a4	b03cdabb-41da-4e03-9c0a-0efdb7776e13	REFUND	-1000	f	2026-12-27 01:20:40.102343+00	2026-12-27 01:20:40.290462+00
a935d001-d885-416e-8d64-dfc29030083c	334770af-54b6-4948-9c10-d814c3363236	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	CAPTURE	9680	t	2026-12-27 01:20:40.364118+00	\N
51f3241d-b3a1-4376-978b-5a64bcc78a74	334770af-54b6-4948-9c10-d814c3363236	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	REFUND	-3000	t	2026-12-27 01:20:40.364118+00	\N
f4be50e2-1f35-4e81-aa07-352b6088f112	334770af-54b6-4948-9c10-d814c3363236	98035145-185c-4391-aec3-274827f11494	CAPTURE	1912	t	2026-12-27 01:20:40.364118+00	\N
edd62e66-ddb4-47f6-aaa4-753fde3dcfbb	334770af-54b6-4948-9c10-d814c3363236	0a737c66-d1fc-4a31-905c-d87de0980191	REFUND	-2000	t	2026-12-27 01:20:40.364118+00	\N
84d4267e-9e1f-4238-a7a4-6d1912c890a8	334770af-54b6-4948-9c10-d814c3363236	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	CAPTURE	3368	t	2026-12-27 01:20:40.364118+00	\N
e57b2495-7608-4f92-9986-788f62f0b433	334770af-54b6-4948-9c10-d814c3363236	c1fed3f5-0bd7-42d5-b0fe-b03732cf3c0e	FEE	-146	t	2026-12-27 01:20:40.364118+00	\N
3d2b81e0-379d-4d89-a31e-33c6a50c4220	334770af-54b6-4948-9c10-d814c3363236	7fb7a603-29de-4162-bd7a-c00a20780373	CAPTURE	4000	t	2026-12-27 01:20:40.364118+00	\N
f9d1223a-8f70-4756-a1b7-e3eb7f75ec3c	334770af-54b6-4948-9c10-d814c3363236	b03cdabb-41da-4e03-9c0a-0efdb7776e13	REFUND	-1000	t	2026-12-27 01:20:40.364118+00	\N
\.


--
-- Data for Name: payout_status_lines; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_status_lines (id, file_id, line_no, payout_id, status, amount_minor, return_reason, classification, classified_at) FROM stdin;
ef41194f-e844-4ef0-a0a7-b99cd0842e98	07e19551-e986-44e8-96d5-3f09984ecf9b	3	334770af-54b6-4948-9c10-d814c3363236	PAID	12814	\N	ALREADY_RECORDED	2026-12-27 01:20:40.96506+00
\.


--
-- Data for Name: payouts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payouts (id, ledger_id, merchant_id, currency, payout_date, expected_arrival_date, status, amount_minor, item_count, destination_token, destination_last4, payout_transaction_id, reversal_transaction_id, payout_file_id, return_reason, created_by_api_key_id, outcome_by_api_key_id, created_at, submitted_at, paid_at, returned_at, canceled_at) FROM stdin;
13509fed-4e5e-4fa6-bbdd-c950b0c063a4	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	USD	2026-12-28	2026-12-29	RETURNED	12814	8	dtok_fixturefixturefixture000	4242	7bedfad0-8ce9-497d-b5c7-55232b8def89	a150728c-2f0f-4455-9f2a-90248c430a67	e78ee873-2651-3a8d-bfea-8223d0a95f36	ACCOUNT_CLOSED	00000000-0000-0000-0000-000000000000	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:40.135198+00	2026-12-27 01:20:40.228867+00	\N	2026-12-27 01:20:40.290462+00	\N
334770af-54b6-4948-9c10-d814c3363236	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	USD	2026-12-29	2026-12-30	PAID	12814	8	dtok_fixturefixturefixture001	4242	01de40af-691c-4cc5-8c3c-1ce26a87d54e	\N	01ce0156-6dda-37c9-b916-ea12a63f0db4	\N	00000000-0000-0000-0000-000000000000	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:40.379691+00	2026-12-27 01:20:40.428459+00	2026-12-27 01:20:40.468149+00	\N	\N
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
80dd08be-055f-4253-a3f6-6aa0dc0928df	04fa8d4a-5eac-42d2-a7a9-fb62594034e3	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	0db85067-527e-4e91-803f-b8cf6a0ad11c	USD	0	2500
80dd08be-055f-4253-a3f6-6aa0dc0928df	2db53e4f-40f9-4eff-8811-9f6375dc85b3	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	6f5732e1-772e-477d-bddb-404bc3193030	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	83607fdd-c9d5-44d7-893b-5a0cf849e55f	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	858a9a38-3dd6-48db-a217-c11ee1abaa76	USD	2500	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	86734fdd-eab9-4851-8df9-15bce67c6d29	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	9753b8bf-ffb5-4d61-b415-a787685c8f25	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	a5ec966e-437f-4ed7-8a1f-f4b78a0aa127	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	bfd275ed-722e-40a1-9f85-5707b610f2e4	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	c108b79c-f5ed-4fcf-8547-9c69d539a7aa	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	c2536d4d-3d5f-46dc-9fc7-d80b819e75e0	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	defdd9c6-2b0d-4752-8785-1588ebc67380	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	f7383bb0-8ed3-4e23-9744-b0c86a79018f	USD	0	0
80dd08be-055f-4253-a3f6-6aa0dc0928df	fefd6eac-4787-4599-9212-6643ac4b6916	USD	0	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note, integration_id) FROM stdin;
0149bb5f-7b58-406f-ab85-1c7f39b2aa95	SIM-A	evt_b926ca7558fd46cbb6dc0beb105fd060	2026-12-27 01:20:36.426184+00	t	{"eventId":"evt_b926ca7558fd46cbb6dc0beb105fd060","operation":"AUTHORIZE","idempotencyKey":"pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-27T01:20:36.406374100Z"}	APPLIED	3f62c8b7-e702-4f32-b826-497cfff2410b	7856b520-eef7-43d0-a092-8bbf0e1f407d	46fcb1e0-7ef5-40db-9f64-02d8214f2235	1	\N	2026-12-27 01:20:36.426184+00	applied as the outcome of AUTHORIZE	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
30b1c187-525e-4dd1-9c1e-60f31929b707	SIM-A	evt_0bf471cebfa54400bf34f410a12970cd	2026-12-27 01:20:36.527254+00	t	{"eventId":"evt_0bf471cebfa54400bf34f410a12970cd","operation":"CAPTURE","idempotencyKey":"pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-27T01:20:36.516508700Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	7856b520-eef7-43d0-a092-8bbf0e1f407d	67f26f00-0be9-4138-82fc-02b5291b2414	1	\N	2026-12-27 01:20:36.527254+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
b5c0219a-c92b-4af7-9be2-e7822cde7932	SIM-A	evt_7c6e6c7057004bd29ec1baf0ea309d85	2026-12-27 01:20:36.719212+00	t	{"eventId":"evt_7c6e6c7057004bd29ec1baf0ea309d85","operation":"REFUND","idempotencyKey":"pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_refund_bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-27T01:20:36.711701100Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	7856b520-eef7-43d0-a092-8bbf0e1f407d	7b31f81e-0210-4c69-a7fc-88aeb8c765f7	1	\N	2026-12-27 01:20:36.719212+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
92f2f1c9-70c8-453b-bd71-422e641fdd26	SIM-A	evt_180a02e2390b40cea9917701365a6e47	2026-12-27 01:20:36.839045+00	t	{"eventId":"evt_180a02e2390b40cea9917701365a6e47","operation":"AUTHORIZE","idempotencyKey":"pay_3f631382-48d8-4c2e-b323-232477e8467a_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-27T01:20:36.832750900Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	3f631382-48d8-4c2e-b323-232477e8467a	a3c3f109-859f-494f-89dd-80f2184fa052	1	\N	2026-12-27 01:20:36.839045+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
7886435b-df56-47ba-b87d-f3b296890c01	SIM-A	evt_7b056f4e3ba84fe4a4435f7f4811c539	2026-12-27 01:20:36.881407+00	t	{"eventId":"evt_7b056f4e3ba84fe4a4435f7f4811c539","operation":"CAPTURE","idempotencyKey":"pay_3f631382-48d8-4c2e-b323-232477e8467a_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-27T01:20:36.870958600Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	3f631382-48d8-4c2e-b323-232477e8467a	e2931cfd-60d6-4710-8295-27a7907904df	1	\N	2026-12-27 01:20:36.881407+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
8c65fdde-e2d5-4e6d-a4f1-c41d434b0db6	SIM-A	evt_7fb5bdb3d3be44f2badc020b8060dfdb	2026-12-27 01:20:36.986423+00	t	{"eventId":"evt_7fb5bdb3d3be44f2badc020b8060dfdb","operation":"REFUND","idempotencyKey":"pay_3f631382-48d8-4c2e-b323-232477e8467a_refund_c57c3e3e-c659-4dff-905c-d994ce046e17_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-27T01:20:36.980183500Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	3f631382-48d8-4c2e-b323-232477e8467a	617a7360-d218-4add-913d-40ebcadc7b05	1	\N	2026-12-27 01:20:36.986423+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
ef774eb9-7b84-42dc-ae9d-604db17aaadc	SIM-A	evt_7147972af24740be8fa0781baacebaf3	2026-12-27 01:20:37.083482+00	t	{"eventId":"evt_7147972af24740be8fa0781baacebaf3","operation":"AUTHORIZE","idempotencyKey":"pay_9a0d78d4-3414-4cb2-9a88-d89da436d610_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-27T01:20:37.076538300Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	9a0d78d4-3414-4cb2-9a88-d89da436d610	6c1bbf94-aaf9-469e-9ae3-4000cae95328	1	\N	2026-12-27 01:20:37.083482+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
948b7803-3664-46b9-bd2f-a1550df23565	SIM-A	evt_a91f93dd8e8d42238da910632acc8038	2026-12-27 01:20:37.192987+00	t	{"eventId":"evt_a91f93dd8e8d42238da910632acc8038","operation":"CAPTURE","idempotencyKey":"pay_9a0d78d4-3414-4cb2-9a88-d89da436d610_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-27T01:20:37.160288500Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	9a0d78d4-3414-4cb2-9a88-d89da436d610	22b774c3-68f7-4c48-94e7-6df56ad335ce	1	\N	2026-12-27 01:20:37.192987+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
fd0043ef-4ae0-49ab-800b-cb0d327e6b62	SIM-A	evt_ed7d088829a2454790863aba2034de1c	2026-12-27 01:20:37.314329+00	t	{"eventId":"evt_ed7d088829a2454790863aba2034de1c","operation":"AUTHORIZE","idempotencyKey":"pay_fd14ff27-69ac-4090-b96c-afaeceb22fbf_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-27T01:20:37.306136200Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	fd14ff27-69ac-4090-b96c-afaeceb22fbf	1f507c82-72d2-4175-8ce4-0cff936be141	1	\N	2026-12-27 01:20:37.314329+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
96d0d6f7-023b-4839-81c3-07d6abf7cd1d	SIM-A	evt_0353840610d049b1a1547f8b96fd86dc	2026-12-27 01:20:37.420427+00	t	{"eventId":"evt_0353840610d049b1a1547f8b96fd86dc","operation":"CANCEL","idempotencyKey":"pay_fd14ff27-69ac-4090-b96c-afaeceb22fbf_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-27T01:20:37.413019600Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	fd14ff27-69ac-4090-b96c-afaeceb22fbf	6107ec06-9ca1-4be5-bb06-d9115d3d988f	1	\N	2026-12-27 01:20:37.420427+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
5c8b0b8d-ccfc-4459-ad08-6b85dee3060f	SIM-A	evt_da9884d06e9446b1b278c5cb608ac819	2026-12-27 01:20:37.539391+00	t	{"eventId":"evt_da9884d06e9446b1b278c5cb608ac819","operation":"AUTHORIZE","idempotencyKey":"pay_ee90c6aa-1adf-49d2-9a46-811b4532db81_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-27T01:20:37.529706Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	ee90c6aa-1adf-49d2-9a46-811b4532db81	34077e48-f7d4-484a-a2da-1ad253b381f7	1	\N	2026-12-27 01:20:37.539391+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
e242d6f3-eab3-4d47-a42c-faa78b587bae	SIM-A	evt_97fa9b9aefdd42d69cf74a60d24be857	2026-12-27 01:20:37.659631+00	t	{"eventId":"evt_97fa9b9aefdd42d69cf74a60d24be857","operation":"AUTHORIZE","idempotencyKey":"pay_9f30c199-87b7-4049-a75c-81552f3fb7fe_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-27T01:20:37.652738Z"}	NO_OP	3f62c8b7-e702-4f32-b826-497cfff2410b	9f30c199-87b7-4049-a75c-81552f3fb7fe	78688c61-2d18-4041-9d15-3b6876ddfaa2	1	\N	2026-12-27 01:20:37.659631+00	agrees with the recorded outcome	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
\.


--
-- Data for Name: processor_fee_schedules; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_fee_schedules (integration_id, currency, fee_bps, fee_fixed_minor, refund_fee_policy, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878	USD	150	10	NONE	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.796257+00	2026-12-27 01:20:39.796257+00
\.


--
-- Data for Name: processor_integrations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at) FROM stdin;
9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878	SIM-A	http://localhost:57757	SIM-A	t	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:35.190245+00
663e37ce-97d3-4089-ba35-2e2a0e1a4e79	SIM-B	http://localhost:57759	SIM-B	t	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:35.251744+00
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at, integration_id) FROM stdin;
3f62c8b7-e702-4f32-b826-497cfff2410b	e18904ce-15c9-44ea-a4a6-cfed39993e41	SIM-A	USD	f7383bb0-8ed3-4e23-9744-b0c86a79018f	0	t	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:35.223402+00	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878
9120d8a3-9bfc-4be4-be8b-baa0eb36b265	e18904ce-15c9-44ea-a4a6-cfed39993e41	SIM-B	USD	83607fdd-c9d5-44d7-893b-5a0cf849e55f	1	t	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:35.270149+00	663e37ce-97d3-4089-ba35-2e2a0e1a4e79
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
merchant-activity	1	\N	2026-12-27 01:20:26.557028+00
\.


--
-- Data for Name: reconciliation_breaks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_breaks (id, ledger_id, currency, file_kind, kind, file_id, line_id, subject_type, subject_id, expected_minor, actual_minor, detail, dedupe_key, status, resolution, resolution_note, adjustment_transaction_id, opened_at, resolved_at, resolved_by_api_key_id) FROM stdin;
5ccec580-3888-4d91-be0d-664fd5f48804	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	SETTLEMENT_REPORT	AMOUNT_MISMATCH	c21ac112-f017-4023-b789-80a034c5acd3	f4cf679b-fa4e-4d6b-9a6f-56b2dc12b180	SETTLEMENT_ITEM	3a249683-7406-4fd8-a203-50790add4ab7	-2000	-2177	gross differs	SR:f4cf679b-fa4e-4d6b-9a6f-56b2dc12b180	OPEN	\N	\N	\N	2026-12-27 01:20:40.700875+00	\N	\N
f4e2a75e-1d8d-4065-8a1c-d1c7288f6993	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	SETTLEMENT_REPORT	AMOUNT_MISMATCH	c21ac112-f017-4023-b789-80a034c5acd3	5d5e76cd-4522-42e0-ae76-7b445661ebdd	SETTLEMENT_ITEM	ced4edac-d6cd-4e8d-9b77-35612318a623	3500	3699	gross differs	SR:5d5e76cd-4522-42e0-ae76-7b445661ebdd	OPEN	\N	\N	\N	2026-12-27 01:20:40.719887+00	\N	\N
9474943c-c456-44a7-9314-e5925d117ec1	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	BANK_STATEMENT	CASH_BALANCE_DIFFERENCE	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	\N	BANK_CASH	\N	96725	149225	closing 96725; bank cash 49224 + first opening 100000 + unrecognized lines 1 = 149225	CASH:b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	OPEN	\N	\N	\N	2026-12-27 01:20:41.22708+00	\N	\N
ded53574-a0a3-4e7f-8cd9-dc010d884234	e18904ce-15c9-44ea-a4a6-cfed39993e41	USD	BANK_STATEMENT	UNEXPECTED_CREDIT	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	cd202e49-4395-4299-b384-7ea8ca12ffbe	STATEMENT_LINE	cd202e49-4395-4299-b384-7ea8ca12ffbe	\N	1	no matching key	BS:cd202e49-4395-4299-b384-7ea8ca12ffbe	RESOLVED	WRITTEN_OFF	credit accepted	e53e171f-7220-4cd2-8fca-c6472e8929d1	2026-12-27 01:20:41.203678+00	2026-12-27 01:20:41.449445+00	b8726818-4e3c-4374-98d2-976c750f4cb5
\.


--
-- Data for Name: reconciliation_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_events (id, ledger_id, kind, file_id, break_id, occurred_at) FROM stdin;
7e2f3d91-84b2-441d-9746-ceebe62869aa	e18904ce-15c9-44ea-a4a6-cfed39993e41	BREAK_OPENED	\N	5ccec580-3888-4d91-be0d-664fd5f48804	2026-12-27 01:20:40.700875+00
14950194-a70e-4cd8-bb02-937444e98ad3	e18904ce-15c9-44ea-a4a6-cfed39993e41	BREAK_OPENED	\N	f4e2a75e-1d8d-4065-8a1c-d1c7288f6993	2026-12-27 01:20:40.719887+00
6c1f09ce-3380-4a52-b611-3bdafd0a305d	e18904ce-15c9-44ea-a4a6-cfed39993e41	FILE_INGESTED	c21ac112-f017-4023-b789-80a034c5acd3	\N	2026-12-27 01:20:40.746401+00
cc319175-1cf4-4c54-8f26-66773ba39e87	e18904ce-15c9-44ea-a4a6-cfed39993e41	FILE_INGESTED	07e19551-e986-44e8-96d5-3f09984ecf9b	\N	2026-12-27 01:20:40.968404+00
493cb174-833f-4b28-bf80-8b793a07e063	e18904ce-15c9-44ea-a4a6-cfed39993e41	BREAK_OPENED	\N	ded53574-a0a3-4e7f-8cd9-dc010d884234	2026-12-27 01:20:41.203678+00
61f241e0-f2e1-4a9c-b03b-0f7992fad20e	e18904ce-15c9-44ea-a4a6-cfed39993e41	BREAK_OPENED	\N	9474943c-c456-44a7-9314-e5925d117ec1	2026-12-27 01:20:41.22708+00
e832ec60-ad87-4e19-9c3d-cd2fbda0b1cc	e18904ce-15c9-44ea-a4a6-cfed39993e41	FILE_INGESTED	b62309f1-6c5b-418b-a03a-fe4ab6c0bea3	\N	2026-12-27 01:20:41.234513+00
f4161565-b678-41af-b10f-a7c9d20b4b94	e18904ce-15c9-44ea-a4a6-cfed39993e41	BREAK_RESOLVED	\N	ded53574-a0a3-4e7f-8cd9-dc010d884234	2026-12-27 01:20:41.449445+00
\.


--
-- Data for Name: reconciliation_expectations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_expectations (subject_type, subject_id, ledger_id, currency, source, file_id, expected_on, expected_minor, status, break_id, created_at, updated_at) FROM stdin;
\.


--
-- Data for Name: reconciliation_settings; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_settings (ledger_id, require_reconciled_settlement, updated_at, updated_by_api_key_id) FROM stdin;
\.


--
-- Data for Name: schema_info; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.schema_info (id, baseline_version, created_at) FROM stdin;
1	1	2026-12-27 01:20:25.386837+00
\.


--
-- Data for Name: settlement_batches; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_batches (id, integration_id, ledger_id, processor_id, currency, settlement_date, status, gross_minor, fee_minor, net_minor, item_count, settlement_transaction_id, closed_by_api_key_id, created_at, closed_at) FROM stdin;
383b02a8-f92a-4264-9cba-89640c328fbd	9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878	e18904ce-15c9-44ea-a4a6-cfed39993e41	3f62c8b7-e702-4f32-b826-497cfff2410b	USD	2026-12-28	CLOSED	10500	262	10238	5	fdc6bbaf-bb43-4592-becf-f8c319d71d6e	00000000-0000-0000-0000-000000000000	2026-12-27 01:20:39.915842+00	2026-12-27 01:20:40.001484+00
\.


--
-- Data for Name: settlement_items; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_items (id, batch_id, payment_id, refund_id, source_transaction_id, kind, gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, late, created_at) FROM stdin;
33051e33-0f0d-466a-b840-c85b63844e32	383b02a8-f92a-4264-9cba-89640c328fbd	7856b520-eef7-43d0-a092-8bbf0e1f407d	\N	cbd03e6d-1c29-4b0d-9ec2-7bd01672ca14	CAPTURE	10000	160	9840	2026-12-27 01:20:36.536877+00	f	2026-12-27 01:20:39.915842+00
b77fd43a-8fc2-4907-a80d-becc82ed01fe	383b02a8-f92a-4264-9cba-89640c328fbd	\N	bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17	2b415837-f359-4f3c-bf63-07d4ee8cd1e4	REFUND	-3000	0	-3000	2026-12-27 01:20:36.727859+00	f	2026-12-27 01:20:39.915842+00
d5ccb40c-e86d-43ab-abae-5ea4866bc244	383b02a8-f92a-4264-9cba-89640c328fbd	3f631382-48d8-4c2e-b323-232477e8467a	\N	98035145-185c-4391-aec3-274827f11494	CAPTURE	2000	40	1960	2026-12-27 01:20:36.886719+00	f	2026-12-27 01:20:39.915842+00
3a249683-7406-4fd8-a203-50790add4ab7	383b02a8-f92a-4264-9cba-89640c328fbd	\N	c57c3e3e-c659-4dff-905c-d994ce046e17	0a737c66-d1fc-4a31-905c-d87de0980191	REFUND	-2000	0	-2000	2026-12-27 01:20:36.990428+00	f	2026-12-27 01:20:39.915842+00
ced4edac-d6cd-4e8d-9b77-35612318a623	383b02a8-f92a-4264-9cba-89640c328fbd	9a0d78d4-3414-4cb2-9a88-d89da436d610	\N	6ce39cf4-1101-4ac9-90f1-6886372fe1e1	CAPTURE	3500	62	3438	2026-12-27 01:20:37.17257+00	f	2026-12-27 01:20:39.915842+00
\.


--
-- Data for Name: settlement_report_lines; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_report_lines (id, file_id, line_no, settlement_date, batch_reference, processor_reference, merchant_reference, authorization_reference, operation, gross_minor, fee_minor, net_minor, currency, captured_at, classification, matched_item_id, classified_at) FROM stdin;
47c706e0-1427-4174-a1af-aaf7b0b4748a	c21ac112-f017-4023-b789-80a034c5acd3	3	2026-12-28	SIM-USD-20261228	cap_2_3063976349354e470b23771c8d7066bd	pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_capture_1	auth_2_6d66a02f36c92e87a126df22663b6d36	CAPTURE	10000	160	9840	USD	2026-12-27 01:20:36.516508+00	MATCHED	33051e33-0f0d-466a-b840-c85b63844e32	2026-12-27 01:20:40.675373+00
a6b2efdb-cfe3-44fe-a0c8-ff4e40caec66	c21ac112-f017-4023-b789-80a034c5acd3	4	2026-12-28	SIM-USD-20261228	ref_2_ab85add3fb496c2c5af2eda53cf834b7	pay_7856b520-eef7-43d0-a092-8bbf0e1f407d_refund_bd8dd24e-a5f3-4f0e-9bf7-e000a504eb17_1	auth_2_6d66a02f36c92e87a126df22663b6d36	REFUND	-3000	0	-3000	USD	2026-12-27 01:20:36.711701+00	MATCHED	b77fd43a-8fc2-4907-a80d-becc82ed01fe	2026-12-27 01:20:40.6857+00
1c6b0e4c-a7d2-4fe5-aabd-9301089c549e	c21ac112-f017-4023-b789-80a034c5acd3	5	2026-12-28	SIM-USD-20261228	cap_2_67ecc5420afcdcec880550abb82f165a	pay_3f631382-48d8-4c2e-b323-232477e8467a_capture_1	auth_2_2168382a8526dd8ba8c42c9ae85361b8	CAPTURE	2000	40	1960	USD	2026-12-27 01:20:36.870958+00	MATCHED	d5ccb40c-e86d-43ab-abae-5ea4866bc244	2026-12-27 01:20:40.691645+00
f4cf679b-fa4e-4d6b-9a6f-56b2dc12b180	c21ac112-f017-4023-b789-80a034c5acd3	6	2026-12-28	SIM-USD-20261228	ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0	pay_3f631382-48d8-4c2e-b323-232477e8467a_refund_c57c3e3e-c659-4dff-905c-d994ce046e17_1	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUND	-2177	0	-2177	USD	2026-12-27 01:20:36.980183+00	AMOUNT_MISMATCH	3a249683-7406-4fd8-a203-50790add4ab7	2026-12-27 01:20:40.69729+00
5d5e76cd-4522-42e0-ae76-7b445661ebdd	c21ac112-f017-4023-b789-80a034c5acd3	7	2026-12-28	SIM-USD-20261228	cap_2_8ec740491481b1e143562e8fbe6478e5	pay_9a0d78d4-3414-4cb2-9a88-d89da436d610_capture_1	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURE	3699	62	3637	USD	2026-12-27 01:20:37.160288+00	AMOUNT_MISMATCH	ced4edac-d6cd-4e8d-9b77-35612318a623	2026-12-27 01:20:40.717471+00
\.


--
-- Data for Name: settlement_terms; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_terms (integration_id, currency, calendar_code, cutoff_local_time, settlement_lag_business_days, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
9eafcb3b-a6f4-4aed-9aad-ccb4aa76e878	USD	FIX-UTC	23:59:00	0	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.770604+00	2026-12-27 01:20:39.770604+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
16c19b69-9dc0-45c7-a73a-326d427da9a5	e18904ce-15c9-44ea-a4a6-cfed39993e41	ON_DEMAND	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:41.48854+00	2026-12-27 01:20:41.706763+00	PASSED	repeatable read, read only	29	64	17	0	[]	[{"check": "cash_balance_difference", "detail": {"kind": "CASH_BALANCE_DIFFERENCE", "since": "2026-12-27T01:20:41.227080Z", "reason": "CLOSING_BALANCE_DIFFERS", "breakId": "9474943c-c456-44a7-9314-e5925d117ec1", "currency": "USD"}, "severity": "HIGH"}, {"check": "bank_cash_other_movements", "detail": {"reason": "BANK_CASH_MOVED_WITHOUT_STATEMENT", "currency": "USD", "accountId": "858a9a38-3dd6-48db-a217-c11ee1abaa76", "otherMinor": "52500"}, "severity": "MEDIUM"}]
\.


--
-- Data for Name: webhook_deliveries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_deliveries (id, endpoint_id, event_id, event_type, payload, status, attempt_count, cycle_attempts, redeliveries, next_attempt_at, lease_id, lease_until, last_http_status, last_error_class, created_at, completed_at, max_attempts) FROM stdin;
dda829f7-50d5-4678-962b-a62f9f6c5b3d	99345c2e-5c5b-48e0-8f19-415f05c5d2f8	3d13fe60-7a30-4938-9372-350f9b7598f0	webhook.ping	{"id":"3d13fe60-7a30-4938-9372-350f9b7598f0","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-27T01:20:39.387406Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"99345c2e-5c5b-48e0-8f19-415f05c5d2f8","merchant_id":"a71a91f8-a119-44fb-acee-cc02d6f2e0e1"}}}	PENDING	1	1	0	2026-12-27 01:21:39.037884+00	\N	\N	500	\N	2026-12-27 01:20:39.386977+00	\N	9
6edfe83b-e4e4-4a93-b990-ea4753eb4def	7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5	99538375-323c-4889-bb8a-65d61a3fc677	webhook.ping	{"id":"99538375-323c-4889-bb8a-65d61a3fc677","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-27T01:20:39.359812Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5","merchant_id":"a71a91f8-a119-44fb-acee-cc02d6f2e0e1"}}}	SUCCEEDED	1	1	0	\N	\N	\N	200	\N	2026-12-27 01:20:39.359117+00	2026-12-27 01:20:39.453848+00	9
\.


--
-- Data for Name: webhook_delivery_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id, signed_with, started_at, finished_at, http_status, latency_ms, error_class, response_excerpt) FROM stdin;
6844720f-7098-4eaa-8d4a-33063e5cdcc3	dda829f7-50d5-4678-962b-a62f9f6c5b3d	1	5a311d6e-8701-49df-adf4-39771d770886	{3672e4f8-f9b2-4ea2-8475-d942508e559d}	2026-12-27 01:20:39.393333+00	2026-12-27 01:20:39.453884+00	500	39	\N	{"received":true,"status":500}
d1bed7fb-8372-4edc-b003-8107dc24a1ec	6edfe83b-e4e4-4a93-b990-ea4753eb4def	1	9f9969eb-9bf7-4321-9169-dd0baf48417c	{2bebd5c7-5656-4a75-813c-7629b8539741,bab78dec-1438-4200-bae0-11d4cdddef1e}	2026-12-27 01:20:39.393333+00	2026-12-27 01:20:39.453848+00	200	39	\N	{"received":true,"status":200}
\.


--
-- Data for Name: webhook_endpoints; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_endpoints (id, ledger_id, merchant_id, url, enabled_events, status, disabled_reason, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	http://127.0.0.1:57919/ok	{payment.captured,refund.succeeded}	ENABLED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.276739+00	2026-12-27 01:20:39.276739+00
99345c2e-5c5b-48e0-8f19-415f05c5d2f8	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	http://127.0.0.1:57919/retry	{payment.refunded}	ENABLED	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.328297+00	2026-12-27 01:20:39.328297+00
d9a9238c-6d49-4197-b020-e08f4542d36a	e18904ce-15c9-44ea-a4a6-cfed39993e41	a71a91f8-a119-44fb-acee-cc02d6f2e0e1	http://127.0.0.1:57919/off	{payment.canceled}	DISABLED	MANUAL	b8726818-4e3c-4374-98d2-976c750f4cb5	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.345383+00	2026-12-27 01:20:39.679809+00
\.


--
-- Data for Name: webhook_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_idempotency_keys (api_key_id, idempotency_key, operation, request_fingerprint, resource_id, response_status, response_body, response_location, created_at, completed_at) FROM stdin;
b8726818-4e3c-4374-98d2-976c750f4cb5	21e74c5d-fdab-40dd-b3bb-cbefc8a49552	CREATE_ENDPOINT	\\x9e543061d303db5a1cb62bb13f672aa2c87b2e38149eea606c35b02e1810f1ed	7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5	201	{"endpoint":{"id":"7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5","merchantId":"a71a91f8-a119-44fb-acee-cc02d6f2e0e1","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","url":"http://127.0.0.1:57919/ok","enabledEvents":["payment.captured","refund.succeeded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"bab78dec-1438-4200-bae0-11d4cdddef1e","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T01:20:39.276739Z"}],"createdAt":"2026-12-27T01:20:39.276739Z","updatedAt":"2026-12-27T01:20:39.276739Z"},"secret":null}	/v1/webhook-endpoints/7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5	2026-12-27 01:20:39.276739+00	2026-12-27 01:20:39.276739+00
b8726818-4e3c-4374-98d2-976c750f4cb5	62c9d405-cddf-4b5f-b5bb-66321cd24e34	ROTATE_SECRET	\\x26d20ce3b3d0944236fce314c9887539cb040590f07330354baa2bc07b340428	2bebd5c7-5656-4a75-813c-7629b8539741	201	{"endpointId":"7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5","secretId":"2bebd5c7-5656-4a75-813c-7629b8539741","secrets":[{"id":"2bebd5c7-5656-4a75-813c-7629b8539741","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T01:20:39.307986Z"},{"id":"bab78dec-1438-4200-bae0-11d4cdddef1e","status":"RETIRING","retiresAt":"2026-12-28T01:20:39.307986Z","createdAt":"2026-12-27T01:20:39.276739Z"}],"secret":null}	/v1/webhook-endpoints/7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5	2026-12-27 01:20:39.307986+00	2026-12-27 01:20:39.307986+00
b8726818-4e3c-4374-98d2-976c750f4cb5	82914d7a-7270-45c1-8021-1de2680b1e16	CREATE_ENDPOINT	\\x9c0220d2f1ae3333e0709e01a844b245365fac1d8d2c137b84883993bef407e4	99345c2e-5c5b-48e0-8f19-415f05c5d2f8	201	{"endpoint":{"id":"99345c2e-5c5b-48e0-8f19-415f05c5d2f8","merchantId":"a71a91f8-a119-44fb-acee-cc02d6f2e0e1","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","url":"http://127.0.0.1:57919/retry","enabledEvents":["payment.refunded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"3672e4f8-f9b2-4ea2-8475-d942508e559d","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T01:20:39.328297Z"}],"createdAt":"2026-12-27T01:20:39.328297Z","updatedAt":"2026-12-27T01:20:39.328297Z"},"secret":null}	/v1/webhook-endpoints/99345c2e-5c5b-48e0-8f19-415f05c5d2f8	2026-12-27 01:20:39.328297+00	2026-12-27 01:20:39.328297+00
b8726818-4e3c-4374-98d2-976c750f4cb5	4232ec88-08d0-456d-b690-a60b19a3e12a	CREATE_ENDPOINT	\\xa14eb4c8aa5cfb9182a5972a2fa575c962d9d3af4f6a15399430f51700863813	d9a9238c-6d49-4197-b020-e08f4542d36a	201	{"endpoint":{"id":"d9a9238c-6d49-4197-b020-e08f4542d36a","merchantId":"a71a91f8-a119-44fb-acee-cc02d6f2e0e1","ledgerId":"e18904ce-15c9-44ea-a4a6-cfed39993e41","url":"http://127.0.0.1:57919/off","enabledEvents":["payment.canceled"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"02f10dfe-f05c-4fdb-9c60-b996b5fcf594","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T01:20:39.345383Z"}],"createdAt":"2026-12-27T01:20:39.345383Z","updatedAt":"2026-12-27T01:20:39.345383Z"},"secret":null}	/v1/webhook-endpoints/d9a9238c-6d49-4197-b020-e08f4542d36a	2026-12-27 01:20:39.345383+00	2026-12-27 01:20:39.345383+00
\.


--
-- Data for Name: webhook_secrets; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_secrets (id, endpoint_id, key_id, nonce, secret_ciphertext, status, retires_at, created_by_api_key_id, created_at) FROM stdin;
bab78dec-1438-4200-bae0-11d4cdddef1e	7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5	test	\\x8496f8d39d35b5979f0c26c8	\\x31e784d4feb8d2bd7b9b6eee0cef96a8f9a73a29afbf66e319f2e571e1fc37f6c3dbbf3aa7cce7c18b6cd2af465d9a5420a15b2a7ad403fa4d64c9a191342bc077	RETIRING	2026-12-28 01:20:39.307986+00	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.276739+00
2bebd5c7-5656-4a75-813c-7629b8539741	7e1b1a83-5a26-4f7a-9d3b-50de9d7eaab5	test	\\x5b05f68d72db48468342ab13	\\xba1a84c93481ff548b1f0d1ce2adae1311212c3f0b4868a5381e0208d16d8bed32769c3d88a5bc4dc40dcb4b2cf3e900e0ac5ebcbc4b2d703fdb41de8cb6f1047b	ACTIVE	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.307986+00
3672e4f8-f9b2-4ea2-8475-d942508e559d	99345c2e-5c5b-48e0-8f19-415f05c5d2f8	test	\\x09c5997fd1831241bec59c12	\\xe4d6c418fdb27cbb8f41c54bebfa3db1029eb4965ef0b6271bc7953d63b065891f08fe3971c036949f89b84838e842c8e99807babbd89b9178eff721f5af7eafc0	ACTIVE	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.328297+00
02f10dfe-f05c-4fdb-9c60-b996b5fcf594	d9a9238c-6d49-4197-b020-e08f4542d36a	test	\\x690e069af2145f4dd2aa9730	\\x687d9b60414293fb305552259fa25a0b93e2d0383e4ecea76f915dadb41215238eb1f09863a984f5bf8880f74df6e5ff2d911d30731521b597a941ac94ce8a7a63	ACTIVE	\N	b8726818-4e3c-4374-98d2-976c750f4cb5	2026-12-27 01:20:39.345383+00
\.


--
-- Name: batch_job_execution_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_job_execution_seq', 4, true);


--
-- Name: batch_job_instance_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_job_instance_seq', 4, true);


--
-- Name: batch_step_execution_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_step_execution_seq', 8, true);


--
-- Name: ledger_transactions_booking_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.ledger_transactions_booking_seq_seq', 29, true);


--
-- Name: outbox_events_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.outbox_events_seq_seq', 79, true);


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
-- Name: bank_statement_lines bank_statement_lines_line_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.bank_statement_lines
    ADD CONSTRAINT bank_statement_lines_line_key UNIQUE (file_id, line_no);


--
-- Name: bank_statement_lines bank_statement_lines_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.bank_statement_lines
    ADD CONSTRAINT bank_statement_lines_pkey PRIMARY KEY (id);


--
-- Name: bank_statement_lines bank_statement_lines_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.bank_statement_lines
    ADD CONSTRAINT bank_statement_lines_transaction_key UNIQUE (transaction_id);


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
-- Name: inbound_files inbound_files_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.inbound_files
    ADD CONSTRAINT inbound_files_pkey PRIMARY KEY (id);


--
-- Name: inbound_files inbound_files_sha256_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.inbound_files
    ADD CONSTRAINT inbound_files_sha256_key UNIQUE (sha256);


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
-- Name: payout_integrity_incidents payout_integrity_incidents_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_integrity_incidents
    ADD CONSTRAINT payout_integrity_incidents_pkey PRIMARY KEY (id);


--
-- Name: payout_items payout_items_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_items
    ADD CONSTRAINT payout_items_pkey PRIMARY KEY (id);


--
-- Name: payout_status_lines payout_status_lines_line_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_status_lines
    ADD CONSTRAINT payout_status_lines_line_key UNIQUE (file_id, line_no);


--
-- Name: payout_status_lines payout_status_lines_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_status_lines
    ADD CONSTRAINT payout_status_lines_pkey PRIMARY KEY (id);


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
-- Name: reconciliation_breaks reconciliation_breaks_adjustment_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_adjustment_key UNIQUE (adjustment_transaction_id);


--
-- Name: reconciliation_breaks reconciliation_breaks_dedupe_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_dedupe_key UNIQUE (dedupe_key);


--
-- Name: reconciliation_breaks reconciliation_breaks_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_pkey PRIMARY KEY (id);


--
-- Name: reconciliation_events reconciliation_events_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_events
    ADD CONSTRAINT reconciliation_events_pkey PRIMARY KEY (id);


--
-- Name: reconciliation_expectations reconciliation_expectations_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_expectations
    ADD CONSTRAINT reconciliation_expectations_pkey PRIMARY KEY (subject_type, subject_id);


--
-- Name: reconciliation_settings reconciliation_settings_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_settings
    ADD CONSTRAINT reconciliation_settings_pkey PRIMARY KEY (ledger_id);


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
-- Name: settlement_report_lines settlement_report_lines_line_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_report_lines
    ADD CONSTRAINT settlement_report_lines_line_key UNIQUE (file_id, line_no);


--
-- Name: settlement_report_lines settlement_report_lines_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_report_lines
    ADD CONSTRAINT settlement_report_lines_pkey PRIMARY KEY (id);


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
-- Name: bank_statement_lines_bank_reference; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX bank_statement_lines_bank_reference ON ledger.bank_statement_lines USING btree (bank_reference);


--
-- Name: bank_statement_lines_one_clearance_per_payout; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX bank_statement_lines_one_clearance_per_payout ON ledger.bank_statement_lines USING btree (matched_payout_id) WHERE (matched_payout_id IS NOT NULL);


--
-- Name: bank_statement_lines_one_deposit_per_batch; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX bank_statement_lines_one_deposit_per_batch ON ledger.bank_statement_lines USING btree (matched_batch_id) WHERE (matched_batch_id IS NOT NULL);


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
-- Name: inbound_files_kind_date; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX inbound_files_kind_date ON ledger.inbound_files USING btree (ledger_id, kind, source, currency, business_date);


--
-- Name: inbound_files_ledger_received; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX inbound_files_ledger_received ON ledger.inbound_files USING btree (ledger_id, received_at, id);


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
-- Name: payout_integrity_incidents_open; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payout_integrity_incidents_open ON ledger.payout_integrity_incidents USING btree (ledger_id, occurred_at) WHERE (resolved_at IS NULL);


--
-- Name: payout_items_one_active_per_source; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX payout_items_one_active_per_source ON ledger.payout_items USING btree (source_transaction_id) WHERE active;


--
-- Name: payout_items_payout_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX payout_items_payout_idx ON ledger.payout_items USING btree (payout_id, id);


--
-- Name: payout_status_lines_one_per_payout; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX payout_status_lines_one_per_payout ON ledger.payout_status_lines USING btree (file_id, payout_id) WHERE (classification = ANY (ARRAY['APPLIED'::text, 'ALREADY_RECORDED'::text, 'AMOUNT_MISMATCH'::text, 'OUTCOME_CONFLICT'::text]));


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
-- Name: reconciliation_breaks_ledger_opened; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX reconciliation_breaks_ledger_opened ON ledger.reconciliation_breaks USING btree (ledger_id, opened_at, id);


--
-- Name: reconciliation_breaks_open; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX reconciliation_breaks_open ON ledger.reconciliation_breaks USING btree (ledger_id, currency, kind) WHERE (status = 'OPEN'::text);


--
-- Name: reconciliation_breaks_subject; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX reconciliation_breaks_subject ON ledger.reconciliation_breaks USING btree (subject_id);


--
-- Name: reconciliation_events_one_per_break_transition; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX reconciliation_events_one_per_break_transition ON ledger.reconciliation_events USING btree (break_id, kind) WHERE (break_id IS NOT NULL);


--
-- Name: reconciliation_events_one_per_file; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX reconciliation_events_one_per_file ON ledger.reconciliation_events USING btree (file_id) WHERE (kind = 'FILE_INGESTED'::text);


--
-- Name: reconciliation_expectations_pending; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX reconciliation_expectations_pending ON ledger.reconciliation_expectations USING btree (ledger_id, subject_type, source, currency, expected_on) WHERE (status = 'PENDING'::text);


--
-- Name: settlement_batches_ledger_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX settlement_batches_ledger_idx ON ledger.settlement_batches USING btree (ledger_id, settlement_date, id);


--
-- Name: settlement_items_batch_idx; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX settlement_items_batch_idx ON ledger.settlement_items USING btree (batch_id, id);


--
-- Name: settlement_report_lines_one_per_item; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX settlement_report_lines_one_per_item ON ledger.settlement_report_lines USING btree (matched_item_id) WHERE (matched_item_id IS NOT NULL);


--
-- Name: settlement_report_lines_reference; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX settlement_report_lines_reference ON ledger.settlement_report_lines USING btree (merchant_reference);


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
-- Name: bank_statement_lines bank_statement_lines_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER bank_statement_lines_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.bank_statement_lines FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line('classification', 'matched_batch_id', 'matched_payout_id', 'transaction_id', 'late', 'classified_at');


--
-- Name: bank_statement_lines bank_statement_lines_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER bank_statement_lines_no_truncate BEFORE TRUNCATE ON ledger.bank_statement_lines FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: bank_statement_lines bank_statement_lines_transaction_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER bank_statement_lines_transaction_consistent AFTER UPDATE OF transaction_id ON ledger.bank_statement_lines DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_bank_transaction_row();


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
-- Name: inbound_files inbound_files_event_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER inbound_files_event_recorded AFTER UPDATE OF status ON ledger.inbound_files DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_reconciliation_event();


--
-- Name: inbound_files inbound_files_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER inbound_files_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.inbound_files FOR EACH ROW EXECUTE FUNCTION ledger.guard_inbound_file();


--
-- Name: inbound_files inbound_files_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER inbound_files_no_truncate BEFORE TRUNCATE ON ledger.inbound_files FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: ledger_transactions ledger_transactions_bank_line_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_bank_line_recorded AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = ANY (ARRAY['BANK_DEPOSIT'::text, 'PAYOUT_CLEARED'::text, 'BANK_FEE'::text]))) EXECUTE FUNCTION ledger.check_bank_transaction_row();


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
-- Name: payout_integrity_incidents payout_integrity_incidents_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_integrity_incidents_guarded BEFORE DELETE OR UPDATE ON ledger.payout_integrity_incidents FOR EACH ROW EXECUTE FUNCTION ledger.guard_payout_integrity_incident();


--
-- Name: payout_integrity_incidents payout_integrity_incidents_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_integrity_incidents_no_truncate BEFORE TRUNCATE ON ledger.payout_integrity_incidents FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: payout_status_lines payout_status_lines_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_status_lines_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.payout_status_lines FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line('classification', 'classified_at');


--
-- Name: payout_status_lines payout_status_lines_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER payout_status_lines_no_truncate BEFORE TRUNCATE ON ledger.payout_status_lines FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: reconciliation_breaks reconciliation_breaks_event_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER reconciliation_breaks_event_recorded AFTER INSERT OR UPDATE OF status ON ledger.reconciliation_breaks DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_reconciliation_event();


--
-- Name: reconciliation_breaks reconciliation_breaks_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_breaks_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.reconciliation_breaks FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_break();


--
-- Name: reconciliation_breaks reconciliation_breaks_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_breaks_no_truncate BEFORE TRUNCATE ON ledger.reconciliation_breaks FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: reconciliation_breaks reconciliation_breaks_write_off_checked; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER reconciliation_breaks_write_off_checked AFTER UPDATE OF adjustment_transaction_id ON ledger.reconciliation_breaks DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_break_write_off();


--
-- Name: reconciliation_events reconciliation_events_immutable; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_events_immutable BEFORE DELETE OR UPDATE ON ledger.reconciliation_events FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();


--
-- Name: reconciliation_events reconciliation_events_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_events_no_truncate BEFORE TRUNCATE ON ledger.reconciliation_events FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: reconciliation_events reconciliation_events_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER reconciliation_events_outbox_complete AFTER INSERT ON ledger.reconciliation_events DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('reconciliation_events');


--
-- Name: reconciliation_expectations reconciliation_expectations_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_expectations_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.reconciliation_expectations FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_expectation();


--
-- Name: reconciliation_expectations reconciliation_expectations_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_expectations_no_truncate BEFORE TRUNCATE ON ledger.reconciliation_expectations FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: reconciliation_settings reconciliation_settings_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_settings_guarded BEFORE DELETE OR UPDATE ON ledger.reconciliation_settings FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();


--
-- Name: reconciliation_settings reconciliation_settings_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_settings_no_truncate BEFORE TRUNCATE ON ledger.reconciliation_settings FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: settlement_report_lines settlement_report_lines_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_report_lines_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.settlement_report_lines FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line('classification', 'matched_item_id', 'classified_at');


--
-- Name: settlement_report_lines settlement_report_lines_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER settlement_report_lines_no_truncate BEFORE TRUNCATE ON ledger.settlement_report_lines FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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
-- Name: bank_statement_lines bank_statement_lines_file_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.bank_statement_lines
    ADD CONSTRAINT bank_statement_lines_file_id_fkey FOREIGN KEY (file_id) REFERENCES ledger.inbound_files(id);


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
-- Name: inbound_files inbound_files_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.inbound_files
    ADD CONSTRAINT inbound_files_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: inbound_files inbound_files_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.inbound_files
    ADD CONSTRAINT inbound_files_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: inbound_files inbound_files_received_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.inbound_files
    ADD CONSTRAINT inbound_files_received_by_api_key_id_fkey FOREIGN KEY (received_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: merchant_payout_settings merchant_payout_settings_destination_invalidated_by_payout_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.merchant_payout_settings
    ADD CONSTRAINT merchant_payout_settings_destination_invalidated_by_payout_fkey FOREIGN KEY (destination_invalidated_by_payout_id) REFERENCES ledger.payouts(id);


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
-- Name: payout_integrity_incidents payout_integrity_incidents_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_integrity_incidents
    ADD CONSTRAINT payout_integrity_incidents_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: payout_integrity_incidents payout_integrity_incidents_resolved_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_integrity_incidents
    ADD CONSTRAINT payout_integrity_incidents_resolved_by_api_key_id_fkey FOREIGN KEY (resolved_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: payout_status_lines payout_status_lines_file_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.payout_status_lines
    ADD CONSTRAINT payout_status_lines_file_id_fkey FOREIGN KEY (file_id) REFERENCES ledger.inbound_files(id);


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
-- Name: reconciliation_breaks reconciliation_breaks_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: reconciliation_breaks reconciliation_breaks_file_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_file_id_fkey FOREIGN KEY (file_id) REFERENCES ledger.inbound_files(id);


--
-- Name: reconciliation_breaks reconciliation_breaks_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: reconciliation_breaks reconciliation_breaks_resolved_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_resolved_by_api_key_id_fkey FOREIGN KEY (resolved_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: reconciliation_events reconciliation_events_break_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_events
    ADD CONSTRAINT reconciliation_events_break_id_fkey FOREIGN KEY (break_id) REFERENCES ledger.reconciliation_breaks(id);


--
-- Name: reconciliation_events reconciliation_events_file_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_events
    ADD CONSTRAINT reconciliation_events_file_id_fkey FOREIGN KEY (file_id) REFERENCES ledger.inbound_files(id);


--
-- Name: reconciliation_events reconciliation_events_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_events
    ADD CONSTRAINT reconciliation_events_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: reconciliation_expectations reconciliation_expectations_break_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_expectations
    ADD CONSTRAINT reconciliation_expectations_break_id_fkey FOREIGN KEY (break_id) REFERENCES ledger.reconciliation_breaks(id);


--
-- Name: reconciliation_expectations reconciliation_expectations_currency_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_expectations
    ADD CONSTRAINT reconciliation_expectations_currency_fkey FOREIGN KEY (currency) REFERENCES ledger.currencies(code);


--
-- Name: reconciliation_expectations reconciliation_expectations_file_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_expectations
    ADD CONSTRAINT reconciliation_expectations_file_id_fkey FOREIGN KEY (file_id) REFERENCES ledger.inbound_files(id);


--
-- Name: reconciliation_expectations reconciliation_expectations_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_expectations
    ADD CONSTRAINT reconciliation_expectations_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: reconciliation_settings reconciliation_settings_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_settings
    ADD CONSTRAINT reconciliation_settings_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: reconciliation_settings reconciliation_settings_updated_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_settings
    ADD CONSTRAINT reconciliation_settings_updated_by_api_key_id_fkey FOREIGN KEY (updated_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: settlement_report_lines settlement_report_lines_file_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.settlement_report_lines
    ADD CONSTRAINT settlement_report_lines_file_id_fkey FOREIGN KEY (file_id) REFERENCES ledger.inbound_files(id);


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
-- Name: FUNCTION check_bank_transaction(p_transaction_id uuid); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_bank_transaction(p_transaction_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION ledger.check_bank_transaction(p_transaction_id uuid) TO ledgerline_app;


--
-- Name: FUNCTION check_bank_transaction_row(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_bank_transaction_row() FROM PUBLIC;


--
-- Name: FUNCTION check_break_write_off(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_break_write_off() FROM PUBLIC;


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
-- Name: FUNCTION check_reconciliation_event(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_reconciliation_event() FROM PUBLIC;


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
-- Name: FUNCTION guard_inbound_file(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_inbound_file() FROM PUBLIC;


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
-- Name: FUNCTION guard_payout_integrity_incident(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_payout_integrity_incident() FROM PUBLIC;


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
-- Name: FUNCTION guard_reconciliation_break(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_reconciliation_break() FROM PUBLIC;


--
-- Name: FUNCTION guard_reconciliation_expectation(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_reconciliation_expectation() FROM PUBLIC;


--
-- Name: FUNCTION guard_reconciliation_record(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_reconciliation_record() FROM PUBLIC;


--
-- Name: FUNCTION guard_settlement_batch(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_settlement_batch() FROM PUBLIC;


--
-- Name: FUNCTION guard_settlement_reference(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_settlement_reference() FROM PUBLIC;


--
-- Name: FUNCTION guard_staged_line(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_staged_line() FROM PUBLIC;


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
-- Name: TABLE accounts_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.accounts_view TO ledgerline_app;


--
-- Name: TABLE api_keys; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.api_keys TO ledgerline_app;


--
-- Name: TABLE balance_rebuilds; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.balance_rebuilds TO ledgerline_app;


--
-- Name: TABLE bank_statement_lines; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.bank_statement_lines TO ledgerline_app;


--
-- Name: COLUMN bank_statement_lines.classification; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(classification) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


--
-- Name: COLUMN bank_statement_lines.matched_batch_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(matched_batch_id) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


--
-- Name: COLUMN bank_statement_lines.matched_payout_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(matched_payout_id) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


--
-- Name: COLUMN bank_statement_lines.transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(transaction_id) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


--
-- Name: COLUMN bank_statement_lines.late; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(late) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


--
-- Name: COLUMN bank_statement_lines.classified_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(classified_at) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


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
-- Name: TABLE cleared_payouts_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.cleared_payouts_view TO ledgerline_app;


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
-- Name: TABLE entries_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.entries_view TO ledgerline_app;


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
-- Name: TABLE holds_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.holds_view TO ledgerline_app;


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
-- Name: TABLE inbound_files; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.currency; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(currency) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.business_date; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(business_date) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.format_version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(format_version) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.line_count; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(line_count) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.total_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(total_minor) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.reference; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(reference) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.payout_file_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(payout_file_id) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.opening_balance_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(opening_balance_minor) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.closing_balance_minor; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(closing_balance_minor) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.reject_reason; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(reject_reason) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.reject_detail; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(reject_detail) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.parsed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(parsed_at) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.reconciled_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(reconciled_at) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: COLUMN inbound_files.rejected_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(rejected_at) ON TABLE ledger.inbound_files TO ledgerline_app;


--
-- Name: TABLE ledger_transactions; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.ledger_transactions TO ledgerline_app;


--
-- Name: SEQUENCE ledger_transactions_booking_seq_seq; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,USAGE ON SEQUENCE ledger.ledger_transactions_booking_seq_seq TO ledgerline_app;


--
-- Name: TABLE ledger_transactions_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.ledger_transactions_view TO ledgerline_app;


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
-- Name: COLUMN merchant_payout_settings.destination_status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(destination_status) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.destination_invalidated_by_payout_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(destination_invalidated_by_payout_id) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


--
-- Name: COLUMN merchant_payout_settings.destination_invalidated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(destination_invalidated_at) ON TABLE ledger.merchant_payout_settings TO ledgerline_app;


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
-- Name: TABLE payment_intents_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.payment_intents_view TO ledgerline_app;


--
-- Name: TABLE payment_refunds_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.payment_refunds_view TO ledgerline_app;


--
-- Name: TABLE payout_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payout_events TO ledgerline_app;


--
-- Name: TABLE payout_files; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payout_files TO ledgerline_app;


--
-- Name: TABLE payout_files_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.payout_files_view TO ledgerline_app;


--
-- Name: TABLE payout_integrity_incidents; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payout_integrity_incidents TO ledgerline_app;


--
-- Name: COLUMN payout_integrity_incidents.resolved_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resolved_at) ON TABLE ledger.payout_integrity_incidents TO ledgerline_app;


--
-- Name: COLUMN payout_integrity_incidents.resolved_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resolved_by_api_key_id) ON TABLE ledger.payout_integrity_incidents TO ledgerline_app;


--
-- Name: COLUMN payout_integrity_incidents.resolution_note; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resolution_note) ON TABLE ledger.payout_integrity_incidents TO ledgerline_app;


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
-- Name: TABLE payout_status_lines; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.payout_status_lines TO ledgerline_app;


--
-- Name: COLUMN payout_status_lines.classification; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(classification) ON TABLE ledger.payout_status_lines TO ledgerline_app;


--
-- Name: COLUMN payout_status_lines.classified_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(classified_at) ON TABLE ledger.payout_status_lines TO ledgerline_app;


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
-- Name: TABLE payouts_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.payouts_view TO ledgerline_app;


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
-- Name: TABLE processor_integrations_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.processor_integrations_view TO ledgerline_app;


--
-- Name: TABLE processor_operation_keys_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.processor_operation_keys_view TO ledgerline_app;


--
-- Name: TABLE processors; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.processors TO ledgerline_app;


--
-- Name: TABLE processors_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.processors_view TO ledgerline_app;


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
-- Name: TABLE reconciliation_breaks; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: COLUMN reconciliation_breaks.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: COLUMN reconciliation_breaks.resolution; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resolution) ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: COLUMN reconciliation_breaks.resolution_note; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resolution_note) ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: COLUMN reconciliation_breaks.adjustment_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(adjustment_transaction_id) ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: COLUMN reconciliation_breaks.resolved_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resolved_at) ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: COLUMN reconciliation_breaks.resolved_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(resolved_by_api_key_id) ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: TABLE reconciliation_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.reconciliation_events TO ledgerline_app;


--
-- Name: TABLE reconciliation_expectations; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.reconciliation_expectations TO ledgerline_app;


--
-- Name: COLUMN reconciliation_expectations.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.reconciliation_expectations TO ledgerline_app;


--
-- Name: COLUMN reconciliation_expectations.break_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(break_id) ON TABLE ledger.reconciliation_expectations TO ledgerline_app;


--
-- Name: COLUMN reconciliation_expectations.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.reconciliation_expectations TO ledgerline_app;


--
-- Name: TABLE reconciliation_settings; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.reconciliation_settings TO ledgerline_app;


--
-- Name: COLUMN reconciliation_settings.require_reconciled_settlement; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(require_reconciled_settlement) ON TABLE ledger.reconciliation_settings TO ledgerline_app;


--
-- Name: COLUMN reconciliation_settings.updated_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_at) ON TABLE ledger.reconciliation_settings TO ledgerline_app;


--
-- Name: COLUMN reconciliation_settings.updated_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(updated_by_api_key_id) ON TABLE ledger.reconciliation_settings TO ledgerline_app;


--
-- Name: TABLE reconciliation_settings_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.reconciliation_settings_view TO ledgerline_app;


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
-- Name: TABLE settlement_batches_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.settlement_batches_view TO ledgerline_app;


--
-- Name: TABLE settlement_deposits_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.settlement_deposits_view TO ledgerline_app;


--
-- Name: TABLE settlement_items_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.settlement_items_view TO ledgerline_app;


--
-- Name: TABLE settlement_report_lines; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.settlement_report_lines TO ledgerline_app;


--
-- Name: COLUMN settlement_report_lines.classification; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(classification) ON TABLE ledger.settlement_report_lines TO ledgerline_app;


--
-- Name: COLUMN settlement_report_lines.matched_item_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(matched_item_id) ON TABLE ledger.settlement_report_lines TO ledgerline_app;


--
-- Name: COLUMN settlement_report_lines.classified_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(classified_at) ON TABLE ledger.settlement_report_lines TO ledgerline_app;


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

\unrestrict EOpVvE7GbLQsC7aBc3e6TnShWB7sCJR25KV97IaGbCqHZY2IyJITI4qv7KUl2Mq

