--
-- PostgreSQL database dump
--

\restrict XzkpF5yjn7bhcjsPP5gAubNhxHGG4Kf1UvP6nfgIKcwI7d8U0QkXSNyfBZ9nkv7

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
-- Name: check_ambiguous_break_candidates(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_ambiguous_break_candidates() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM ledger.reconciliation_match_candidates c
                   WHERE c.break_id = NEW.id) THEN
        RAISE EXCEPTION 'AMBIGUOUS_MATCH break % has no stored candidate', NEW.id
            USING ERRCODE = 'LL160';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_ambiguous_break_candidates() OWNER TO ledgerline_owner;

--
-- Name: check_approval_event(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_approval_event() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    wanted text;
BEGIN
    wanted := CASE WHEN NEW.status = 'EXECUTED' THEN 'APPROVED' ELSE NEW.status END;
    IF NOT EXISTS (SELECT 1 FROM ledger.approval_events e
                   WHERE e.approval_request_id = NEW.id AND e.status = wanted) THEN
        RAISE EXCEPTION 'approval request % is % without its event', NEW.id, NEW.status
            USING ERRCODE = 'LL162';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_approval_event() OWNER TO ledgerline_owner;

--
-- Name: check_approval_request(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_approval_request() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    r record;
BEGIN
    SELECT * INTO r FROM ledger.approval_requests WHERE id = NEW.id;
    IF r.status = 'APPROVED' THEN
        RAISE EXCEPTION 'approval request % was approved without being executed', r.id
            USING ERRCODE = 'LL171';
    END IF;
    IF r.status = 'EXECUTED' AND r.action IN ('ADJUSTMENT', 'WRITE_OFF') AND NOT EXISTS (
        SELECT 1 FROM ledger.ledger_transactions_view t
        WHERE t.id = r.executed_transaction_id AND t.approval_request_id = r.id
          AND t.ledger_id = r.ledger_id AND t.kind = 'ADJUSTMENT' AND t.status = 'POSTED') THEN
        RAISE EXCEPTION 'approval request % names transaction %, which is not its adjustment',
            r.id, r.executed_transaction_id USING ERRCODE = 'LL171';
    END IF;
    IF r.status = 'EXECUTED' AND r.action = 'WRITE_OFF' AND NOT EXISTS (
        SELECT 1 FROM ledger.approved_resolutions_view b
        WHERE b.break_id = r.break_id AND b.resolution = 'WRITTEN_OFF'
          AND b.approval_request_id = r.id
          AND b.adjustment_transaction_id = r.executed_transaction_id) THEN
        RAISE EXCEPTION 'approval request % executed without writing off break %', r.id, r.break_id
            USING ERRCODE = 'LL171';
    END IF;
    IF r.status = 'EXECUTED' AND r.action = 'MANUAL_MATCH' AND NOT EXISTS (
        SELECT 1 FROM ledger.approved_resolutions_view b
        WHERE b.break_id = r.break_id AND b.resolution = 'MATCHED_MANUALLY'
          AND b.approval_request_id = r.id AND b.line_id = r.executed_match_id
          AND b.line_manual_approval_id = r.id
          AND b.line_transaction_id = r.executed_transaction_id) THEN
        RAISE EXCEPTION 'approval request % executed without matching the line of break %', r.id,
            r.break_id USING ERRCODE = 'LL171';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_approval_request() OWNER TO ledgerline_owner;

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
-- Name: check_break_approval(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_break_approval() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.resolution = 'WRITTEN_OFF' AND NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.approval_request_id AND r.action = 'WRITE_OFF' AND r.status = 'EXECUTED'
          AND r.break_id = NEW.id AND r.ledger_id = NEW.ledger_id
          AND r.executed_transaction_id = NEW.adjustment_transaction_id) THEN
        RAISE EXCEPTION 'break % is written off without an executed write-off approval', NEW.id
            USING ERRCODE = 'LL170';
    END IF;
    IF NEW.resolution = 'MATCHED_MANUALLY' AND NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.approval_request_id AND r.action = 'MANUAL_MATCH'
          AND r.status = 'EXECUTED' AND r.break_id = NEW.id AND r.ledger_id = NEW.ledger_id
          AND r.executed_match_id = NEW.line_id) THEN
        RAISE EXCEPTION 'break % is matched manually without an executed manual-match approval',
            NEW.id USING ERRCODE = 'LL170';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_break_approval() OWNER TO ledgerline_owner;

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
-- Name: check_manual_match_line(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_manual_match_line() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.manual_approval_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.manual_approval_id AND r.action = 'MANUAL_MATCH'
          AND r.status = 'EXECUTED' AND r.executed_match_id = NEW.id
          AND r.executed_transaction_id = NEW.transaction_id) THEN
        RAISE EXCEPTION 'statement line % is matched manually without an executed approval', NEW.id
            USING ERRCODE = 'LL170';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_manual_match_line() OWNER TO ledgerline_owner;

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
-- Name: check_protected_adjustment(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.check_protected_adjustment() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
    IF NEW.approval_request_id IS NULL AND NOT EXISTS (
        SELECT 1 FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id
        WHERE e.transaction_id = NEW.id
          AND (a.system_role IN ('BANK_CASH', 'SETTLEMENT_CLEARING', 'PAYOUTS_IN_TRANSIT')
               OR EXISTS (SELECT 1 FROM ledger.merchants_view m
                          WHERE m.payable_account_id = a.id))) THEN
        RETURN NULL;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM ledger.approval_requests_view r
        WHERE r.id = NEW.approval_request_id AND r.ledger_id = NEW.ledger_id
          AND r.action IN ('ADJUSTMENT', 'WRITE_OFF') AND r.status = 'EXECUTED'
          AND r.executed_transaction_id = NEW.id) THEN
        RAISE EXCEPTION 'adjustment % of a protected account is not the effect of an executed approval',
            NEW.id USING ERRCODE = 'LL170';
    END IF;
    RETURN NULL;
END;
$$;


ALTER FUNCTION ledger.check_protected_adjustment() OWNER TO ledgerline_owner;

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
-- Name: guard_approval_request(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_approval_request() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    mutable text[] := ARRAY['status', 'decided_by_api_key_id', 'decided_at', 'decision_note',
                            'executed_transaction_id', 'executed_match_id', 'executed_at'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'approval requests are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL171';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'PROPOSED' THEN
            RAISE EXCEPTION 'an approval request is created PROPOSED' USING ERRCODE = 'LL171';
        END IF;
        RETURN NEW;
    END IF;
    IF (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
        RAISE EXCEPTION 'approval request %: only its decision and execution change', OLD.id
            USING ERRCODE = 'LL171';
    END IF;
    IF OLD.status = 'PROPOSED' AND NEW.status IN ('APPROVED', 'REJECTED')
       AND NEW.decided_at < OLD.expires_at AND NEW.executed_at IS NULL THEN
        RETURN NEW;
    END IF;
    IF OLD.status = 'PROPOSED' AND NEW.status = 'EXPIRED' AND NEW.decided_at >= OLD.expires_at THEN
        RETURN NEW;
    END IF;
    IF OLD.status = 'APPROVED' AND NEW.status = 'EXECUTED'
       AND NEW.decided_at = OLD.decided_at
       AND NEW.decided_by_api_key_id = OLD.decided_by_api_key_id
       AND NEW.decision_note IS NOT DISTINCT FROM OLD.decision_note THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'approval request %: % -> % is not allowed', OLD.id, OLD.status, NEW.status
        USING ERRCODE = 'LL171';
END;
$$;


ALTER FUNCTION ledger.guard_approval_request() OWNER TO ledgerline_owner;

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
-- Name: guard_match_candidate(); Type: FUNCTION; Schema: ledger; Owner: ledgerline_owner
--

CREATE FUNCTION ledger.guard_match_candidate() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
DECLARE
    brk ledger.reconciliation_breaks%ROWTYPE;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        RAISE EXCEPTION 'match candidates are retained unchanged; % rejected', TG_OP
            USING ERRCODE = 'LL160';
    END IF;
    SELECT * INTO brk FROM ledger.reconciliation_breaks WHERE id = NEW.break_id;
    IF brk.kind IS DISTINCT FROM 'AMBIGUOUS_MATCH' OR brk.status <> 'OPEN'
       OR brk.rule_set_version <> NEW.rule_set_version THEN
        RAISE EXCEPTION 'candidate %: break % is not an open AMBIGUOUS_MATCH break of rule set %',
            NEW.id, NEW.break_id, NEW.rule_set_version USING ERRCODE = 'LL160';
    END IF;
    IF (SELECT count(DISTINCT s) FROM unnest(NEW.subject_ids) s) <> cardinality(NEW.subject_ids)
    THEN
        RAISE EXCEPTION 'candidate %: subjects repeat', NEW.id USING ERRCODE = 'LL160';
    END IF;
    RETURN NEW;
END;
$$;


ALTER FUNCTION ledger.guard_match_candidate() OWNER TO ledgerline_owner;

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
DECLARE
    mutable text[] := ARRAY['status', 'resolution', 'resolution_note', 'adjustment_transaction_id',
                            'resolved_at', 'resolved_by_api_key_id', 'approval_request_id'];
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'reconciliation breaks are retained; delete of % rejected', OLD.id
            USING ERRCODE = 'LL160';
    END IF;
    IF TG_OP = 'INSERT' THEN
        IF NEW.status <> 'OPEN' OR NEW.approval_request_id IS NOT NULL THEN
            RAISE EXCEPTION 'a break is opened OPEN' USING ERRCODE = 'LL160';
        END IF;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'OPEN' OR NEW.status <> 'RESOLVED'
       OR (to_jsonb(NEW) - mutable) IS DISTINCT FROM (to_jsonb(OLD) - mutable) THEN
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
    IF TG_TABLE_NAME = 'bank_statement_lines' THEN
        IF to_jsonb(OLD) ->> 'classification' = 'AMBIGUOUS_MATCH'
           AND to_jsonb(OLD) ->> 'manual_approval_id' IS NULL
           AND to_jsonb(NEW) ->> 'manual_approval_id' IS NOT NULL
           AND to_jsonb(NEW) ->> 'classification' IN ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED')
           AND file_status = 'RECONCILED'
           AND (to_jsonb(NEW) - mutable - 'manual_approval_id')
               IS NOT DISTINCT FROM (to_jsonb(OLD) - mutable - 'manual_approval_id') THEN
            RETURN NEW;
        END IF;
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
    ELSIF source = 'approval_events' THEN
        aggregate := NEW.approval_request_id;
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
        WHEN 'approval_events' THEN EXISTS (
            SELECT 1 FROM ledger.approval_events e
            WHERE e.id = NEW.source_id AND e.approval_request_id = NEW.aggregate_id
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
    CONSTRAINT api_keys_scopes_valid CHECK (((cardinality(scopes) > 0) AND (scopes <@ ARRAY['ledger:read'::text, 'ledger:post'::text, 'ledger:admin'::text, 'ledger:approve'::text]))),
    CONSTRAINT api_keys_secret_hash_sha256 CHECK ((octet_length(secret_hash) = 32))
);


ALTER TABLE ledger.api_keys OWNER TO ledgerline_owner;

--
-- Name: COLUMN api_keys.secret_hash; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.api_keys.secret_hash IS 'SHA-256 of the random secret part of the token. The token itself is never stored.';


--
-- Name: approval_events; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.approval_events (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    approval_request_id uuid NOT NULL,
    kind text NOT NULL,
    status text NOT NULL,
    occurred_at timestamp with time zone NOT NULL,
    CONSTRAINT approval_events_kind CHECK ((kind = ANY (ARRAY['APPROVAL_REQUESTED'::text, 'APPROVAL_DECIDED'::text]))),
    CONSTRAINT approval_events_status CHECK ((((kind = 'APPROVAL_REQUESTED'::text) AND (status = 'PROPOSED'::text)) OR ((kind = 'APPROVAL_DECIDED'::text) AND (status = ANY (ARRAY['APPROVED'::text, 'REJECTED'::text, 'EXPIRED'::text])))))
);


ALTER TABLE ledger.approval_events OWNER TO ledgerline_owner;

--
-- Name: approval_policy; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.approval_policy (
    id smallint NOT NULL,
    protected_from timestamp with time zone NOT NULL,
    CONSTRAINT approval_policy_id_check CHECK ((id = 1))
);


ALTER TABLE ledger.approval_policy OWNER TO ledgerline_owner;

--
-- Name: approval_policy_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.approval_policy_view AS
 SELECT protected_from
   FROM ledger.approval_policy p;


ALTER VIEW ledger.approval_policy_view OWNER TO ledgerline_owner;

--
-- Name: VIEW approval_policy_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.approval_policy_view IS 'Published by the approvals module: when protected adjustments began to require an approval.';


--
-- Name: approval_requests; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.approval_requests (
    id uuid NOT NULL,
    ledger_id uuid NOT NULL,
    action text NOT NULL,
    payload jsonb NOT NULL,
    reason text NOT NULL,
    break_id uuid,
    candidate_id uuid,
    rule_set_version text,
    requested_by_api_key_id uuid NOT NULL,
    status text DEFAULT 'PROPOSED'::text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    decided_by_api_key_id uuid,
    decided_at timestamp with time zone,
    decision_note text,
    executed_transaction_id uuid,
    executed_match_id uuid,
    executed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT approval_requests_action CHECK ((action = ANY (ARRAY['ADJUSTMENT'::text, 'WRITE_OFF'::text, 'MANUAL_MATCH'::text]))),
    CONSTRAINT approval_requests_decided CHECK ((((status = 'PROPOSED'::text) AND (decided_at IS NULL) AND (decided_by_api_key_id IS NULL) AND (decision_note IS NULL)) OR ((status = 'EXPIRED'::text) AND (decided_at IS NOT NULL) AND (decided_by_api_key_id IS NULL)) OR ((status = ANY (ARRAY['APPROVED'::text, 'REJECTED'::text, 'EXECUTED'::text])) AND (decided_at IS NOT NULL) AND (decided_by_api_key_id IS NOT NULL)))),
    CONSTRAINT approval_requests_executed CHECK ((((status = 'EXECUTED'::text) = (executed_at IS NOT NULL)) AND ((status = 'EXECUTED'::text) OR ((executed_transaction_id IS NULL) AND (executed_match_id IS NULL))) AND ((status <> 'EXECUTED'::text) OR (executed_transaction_id IS NOT NULL)) AND ((status <> 'EXECUTED'::text) OR ((executed_match_id IS NOT NULL) = (action = 'MANUAL_MATCH'::text))))),
    CONSTRAINT approval_requests_expiry CHECK ((expires_at > created_at)),
    CONSTRAINT approval_requests_note CHECK (((decision_note IS NULL) OR ((length(decision_note) >= 1) AND (length(decision_note) <= 500)))),
    CONSTRAINT approval_requests_payload CHECK (((jsonb_typeof(payload) = 'object'::text) AND (octet_length((payload)::text) <= 16384))),
    CONSTRAINT approval_requests_reason CHECK (((length(reason) >= 1) AND (length(reason) <= 500))),
    CONSTRAINT approval_requests_rule_set_version CHECK ((((rule_set_version IS NOT NULL) = (action = 'MANUAL_MATCH'::text)) AND (rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'::text))),
    CONSTRAINT approval_requests_separation CHECK (((decided_by_api_key_id IS NULL) OR (decided_by_api_key_id <> requested_by_api_key_id))),
    CONSTRAINT approval_requests_status CHECK ((status = ANY (ARRAY['PROPOSED'::text, 'APPROVED'::text, 'REJECTED'::text, 'EXPIRED'::text, 'EXECUTED'::text]))),
    CONSTRAINT approval_requests_subject CHECK ((((action = 'ADJUSTMENT'::text) AND (break_id IS NULL) AND (candidate_id IS NULL)) OR ((action = 'WRITE_OFF'::text) AND (break_id IS NOT NULL) AND (candidate_id IS NULL)) OR ((action = 'MANUAL_MATCH'::text) AND (break_id IS NOT NULL) AND (candidate_id IS NOT NULL))))
);


ALTER TABLE ledger.approval_requests OWNER TO ledgerline_owner;

--
-- Name: approval_requests_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.approval_requests_view AS
 SELECT id,
    ledger_id,
    action,
    status,
    break_id,
    candidate_id,
    requested_by_api_key_id,
    decided_by_api_key_id,
    executed_transaction_id,
    executed_match_id
   FROM ledger.approval_requests r;


ALTER VIEW ledger.approval_requests_view OWNER TO ledgerline_owner;

--
-- Name: VIEW approval_requests_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.approval_requests_view IS 'Published by the approvals module: request identity, action, status, subject and effect.';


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
    rule_set_version text,
    manual_approval_id uuid,
    CONSTRAINT bank_statement_lines_amount CHECK ((amount_minor <> 0)),
    CONSTRAINT bank_statement_lines_classification CHECK (((classification IS NULL) OR (classification = ANY (ARRAY['DEPOSIT_MATCHED'::text, 'PAYOUT_MATCHED'::text, 'FEE_MATCHED'::text, 'DEPOSIT_AMOUNT_MISMATCH'::text, 'DEPOSIT_SPLIT'::text, 'PAYOUT_AMOUNT_MISMATCH'::text, 'PAYOUT_NOT_PAID'::text, 'UNEXPECTED_CREDIT'::text, 'UNEXPECTED_DEBIT'::text, 'UNEXPLAINED_FEE'::text, 'DUPLICATE_LINE'::text, 'AMBIGUOUS_MATCH'::text])))),
    CONSTRAINT bank_statement_lines_classified CHECK (((classification IS NULL) = (classified_at IS NULL))),
    CONSTRAINT bank_statement_lines_deposit CHECK (((matched_batch_id IS NOT NULL) = COALESCE((classification = 'DEPOSIT_MATCHED'::text), false))),
    CONSTRAINT bank_statement_lines_late CHECK (((NOT late) OR (classification = 'DEPOSIT_MATCHED'::text))),
    CONSTRAINT bank_statement_lines_line_no CHECK ((line_no > 0)),
    CONSTRAINT bank_statement_lines_manual_match CHECK (((manual_approval_id IS NULL) OR (classification = ANY (ARRAY['DEPOSIT_MATCHED'::text, 'PAYOUT_MATCHED'::text])))),
    CONSTRAINT bank_statement_lines_payout CHECK (((matched_payout_id IS NOT NULL) = COALESCE((classification = 'PAYOUT_MATCHED'::text), false))),
    CONSTRAINT bank_statement_lines_posted CHECK (((transaction_id IS NOT NULL) = COALESCE((classification = ANY (ARRAY['DEPOSIT_MATCHED'::text, 'PAYOUT_MATCHED'::text, 'FEE_MATCHED'::text])), false))),
    CONSTRAINT bank_statement_lines_rule_set CHECK ((((classification IS NULL) = (rule_set_version IS NULL)) AND (rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'::text))),
    CONSTRAINT bank_statement_lines_texts CHECK ((((length(bank_reference) >= 1) AND (length(bank_reference) <= 64)) AND (length(description) <= 140) AND (length(counterparty_reference) <= 64)))
);


ALTER TABLE ledger.bank_statement_lines OWNER TO ledgerline_owner;

--
-- Name: COLUMN bank_statement_lines.rule_set_version; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.bank_statement_lines.rule_set_version IS 'The reconciliation rule set that classified the line; NULL while unclassified.';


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
    rule_set_version text NOT NULL,
    approval_request_id uuid,
    CONSTRAINT reconciliation_breaks_ambiguous CHECK (((kind <> 'AMBIGUOUS_MATCH'::text) OR ((subject_type = ANY (ARRAY['STATEMENT_LINE'::text, 'REPORT_LINE'::text])) AND (line_id IS NOT NULL) AND (subject_id = line_id)))),
    CONSTRAINT reconciliation_breaks_auto_timing CHECK (((resolution IS DISTINCT FROM 'AUTO_TIMING'::text) OR (kind = 'TIMING'::text))),
    CONSTRAINT reconciliation_breaks_dedupe_length CHECK (((length(dedupe_key) >= 1) AND (length(dedupe_key) <= 200))),
    CONSTRAINT reconciliation_breaks_detail CHECK (((detail IS NULL) OR (length(detail) <= 500))),
    CONSTRAINT reconciliation_breaks_file_kind CHECK ((file_kind = ANY (ARRAY['SETTLEMENT_REPORT'::text, 'PAYOUT_STATUS'::text, 'BANK_STATEMENT'::text]))),
    CONSTRAINT reconciliation_breaks_kind CHECK ((((file_kind = 'SETTLEMENT_REPORT'::text) AND (kind = ANY (ARRAY['MISSING_IN_REPORT'::text, 'UNEXPECTED_IN_REPORT'::text, 'DUPLICATE_IN_REPORT'::text, 'AMOUNT_MISMATCH'::text, 'FEE_MISMATCH'::text, 'CURRENCY_MISMATCH'::text, 'TIMING'::text, 'AMBIGUOUS_MATCH'::text]))) OR ((file_kind = 'PAYOUT_STATUS'::text) AND (kind = ANY (ARRAY['AMOUNT_MISMATCH'::text, 'MISSING_IN_STATUS'::text, 'UNEXPECTED_IN_STATUS'::text, 'DUPLICATE_IN_STATUS'::text, 'OUTCOME_CONFLICT'::text]))) OR ((file_kind = 'BANK_STATEMENT'::text) AND (kind = ANY (ARRAY['MISSING_DEPOSIT'::text, 'DEPOSIT_AMOUNT_MISMATCH'::text, 'DEPOSIT_SPLIT'::text, 'MISSING_PAYOUT_DEBIT'::text, 'PAYOUT_AMOUNT_MISMATCH'::text, 'PAYOUT_NOT_PAID'::text, 'UNEXPECTED_CREDIT'::text, 'UNEXPECTED_DEBIT'::text, 'UNEXPLAINED_FEE'::text, 'DUPLICATE_LINE'::text, 'CASH_BALANCE_DIFFERENCE'::text, 'AMBIGUOUS_MATCH'::text]))))),
    CONSTRAINT reconciliation_breaks_matched_manually CHECK (((resolution IS DISTINCT FROM 'MATCHED_MANUALLY'::text) OR ((kind = 'AMBIGUOUS_MATCH'::text) AND (file_kind = 'BANK_STATEMENT'::text)))),
    CONSTRAINT reconciliation_breaks_note CHECK (((resolution_note IS NULL) OR ((length(resolution_note) >= 1) AND (length(resolution_note) <= 500)))),
    CONSTRAINT reconciliation_breaks_resolution CHECK (((resolution IS NULL) OR (resolution = ANY (ARRAY['AUTO_TIMING'::text, 'MATCHED_LATER'::text, 'WRITTEN_OFF'::text, 'EXTERNAL_FIX'::text, 'FALSE_POSITIVE'::text, 'MATCHED_MANUALLY'::text])))),
    CONSTRAINT reconciliation_breaks_resolved CHECK (((status = 'OPEN'::text) = ((resolution IS NULL) AND (resolved_at IS NULL) AND (resolved_by_api_key_id IS NULL) AND (resolution_note IS NULL)))),
    CONSTRAINT reconciliation_breaks_rule_set_version_check CHECK ((rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'::text)),
    CONSTRAINT reconciliation_breaks_status CHECK ((status = ANY (ARRAY['OPEN'::text, 'RESOLVED'::text]))),
    CONSTRAINT reconciliation_breaks_subject_type CHECK ((subject_type = ANY (ARRAY['SETTLEMENT_ITEM'::text, 'REPORT_LINE'::text, 'PAYOUT'::text, 'STATUS_LINE'::text, 'SETTLEMENT_BATCH'::text, 'STATEMENT_LINE'::text, 'BANK_CASH'::text]))),
    CONSTRAINT reconciliation_breaks_write_off CHECK (((NOT (resolution IS DISTINCT FROM 'WRITTEN_OFF'::text)) = (adjustment_transaction_id IS NOT NULL))),
    CONSTRAINT reconciliation_breaks_write_off_cash CHECK (((resolution IS DISTINCT FROM 'WRITTEN_OFF'::text) OR (file_kind = 'BANK_STATEMENT'::text)))
);


ALTER TABLE ledger.reconciliation_breaks OWNER TO ledgerline_owner;

--
-- Name: COLUMN reconciliation_breaks.rule_set_version; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.reconciliation_breaks.rule_set_version IS 'The reconciliation rule set that opened the break; immutable.';


--
-- Name: approved_resolutions_view; Type: VIEW; Schema: ledger; Owner: ledgerline_owner
--

CREATE VIEW ledger.approved_resolutions_view AS
 SELECT b.id AS break_id,
    b.ledger_id,
    b.resolution,
    b.approval_request_id,
    b.adjustment_transaction_id,
    b.line_id,
    l.manual_approval_id AS line_manual_approval_id,
    l.transaction_id AS line_transaction_id
   FROM (ledger.reconciliation_breaks b
     LEFT JOIN ledger.bank_statement_lines l ON ((l.id = b.line_id)))
  WHERE (b.approval_request_id IS NOT NULL);


ALTER VIEW ledger.approved_resolutions_view OWNER TO ledgerline_owner;

--
-- Name: VIEW approved_resolutions_view; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON VIEW ledger.approved_resolutions_view IS 'Published by the reconciliation module: breaks resolved through an approval, with the line a manual match classified.';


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
    CONSTRAINT idempotency_keys_completion_consistent CHECK ((((completed_at IS NULL) AND (transaction_id IS NULL) AND (response_status IS NULL) AND (response_body IS NULL) AND (resource_type IS NULL) AND (resource_id IS NULL) AND (response_location IS NULL)) OR ((completed_at IS NOT NULL) AND (response_status IS NOT NULL) AND (response_body IS NOT NULL) AND (resource_type IS NOT NULL) AND (resource_id IS NOT NULL) AND (response_location IS NOT NULL) AND ((transaction_id IS NOT NULL) OR (operation = ANY (ARRAY['RELEASE_HOLD'::text, 'PROPOSE_APPROVAL'::text, 'DECIDE_APPROVAL'::text])))))),
    CONSTRAINT idempotency_keys_fingerprint_sha256 CHECK ((octet_length(request_fingerprint) = 32)),
    CONSTRAINT idempotency_keys_key_format CHECK ((idempotency_key ~ '^[\x21-\x7E]{1,255}$'::text)),
    CONSTRAINT idempotency_keys_location_relative CHECK (((response_location IS NULL) OR (response_location ~ '^/v1/[A-Za-z0-9/_-]+$'::text))),
    CONSTRAINT idempotency_keys_operation_valid CHECK ((operation = ANY (ARRAY['POST_TRANSACTION'::text, 'REVERSE_TRANSACTION'::text, 'AUTHORIZE_HOLD'::text, 'CAPTURE_HOLD'::text, 'RELEASE_HOLD'::text, 'CONVERT_FX'::text, 'PROPOSE_APPROVAL'::text, 'DECIDE_APPROVAL'::text]))),
    CONSTRAINT idempotency_keys_resource_type_valid CHECK (((resource_type IS NULL) OR (resource_type = ANY (ARRAY['TRANSACTION'::text, 'HOLD'::text, 'FX_CONVERSION'::text, 'APPROVAL_REQUEST'::text])))),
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
    approval_request_id uuid,
    CONSTRAINT ledger_transactions_adjustment_link CHECK (((adjusts_transaction_id IS NULL) OR (kind = 'ADJUSTMENT'::text))),
    CONSTRAINT ledger_transactions_adjustment_reason CHECK (((kind <> 'ADJUSTMENT'::text) OR ((reason IS NOT NULL) AND (length(btrim(reason)) > 0)))),
    CONSTRAINT ledger_transactions_approval_kind CHECK (((approval_request_id IS NULL) OR (kind = 'ADJUSTMENT'::text))),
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
    effective_at,
    created_at,
    approval_request_id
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
    CONSTRAINT outbox_events_kind CHECK ((((((((((((((((((aggregate_type = 'LEDGER_TRANSACTION'::text) AND (source_table = 'ledger_transactions'::text) AND (topic = 'ledgerline.ledger.transactions'::text) AND (event_type = 'LedgerTransactionPosted'::text)) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'PaymentStatusChanged'::text))) OR ((aggregate_type = 'PAYMENT'::text) AND (source_table = 'payment_events'::text) AND (topic = 'ledgerline.payments'::text) AND (event_type = 'RefundStatusChanged'::text))) OR ((aggregate_type = 'FX_CONVERSION'::text) AND (source_table = 'fx_conversions'::text) AND (topic = 'ledgerline.fx'::text) AND (event_type = 'FxConversionExecuted'::text))) OR ((aggregate_type = 'ACCOUNTING_PERIOD'::text) AND (source_table = 'accounting_periods'::text) AND (topic = 'ledgerline.periods'::text) AND (event_type = 'AccountingPeriodClosed'::text))) OR ((aggregate_type = 'SETTLEMENT_BATCH'::text) AND (source_table = 'settlement_batches'::text) AND (topic = 'ledgerline.settlement'::text) AND (event_type = 'SettlementBatchClosed'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutCreated'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutSubmitted'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutPaid'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutReturned'::text))) OR ((aggregate_type = 'PAYOUT'::text) AND (source_table = 'payout_events'::text) AND (topic = 'ledgerline.payouts'::text) AND (event_type = 'PayoutCanceled'::text))) OR ((aggregate_type = 'INBOUND_FILE'::text) AND (source_table = 'reconciliation_events'::text) AND (topic = 'ledgerline.reconciliation'::text) AND (event_type = 'InboundFileIngested'::text))) OR ((aggregate_type = 'RECONCILIATION_BREAK'::text) AND (source_table = 'reconciliation_events'::text) AND (topic = 'ledgerline.reconciliation'::text) AND (event_type = 'ReconciliationBreakOpened'::text))) OR ((aggregate_type = 'RECONCILIATION_BREAK'::text) AND (source_table = 'reconciliation_events'::text) AND (topic = 'ledgerline.reconciliation'::text) AND (event_type = 'ReconciliationBreakResolved'::text))) OR ((aggregate_type = 'APPROVAL_REQUEST'::text) AND (source_table = 'approval_events'::text) AND (topic = 'ledgerline.approvals'::text) AND (event_type = 'ApprovalRequested'::text))) OR ((aggregate_type = 'APPROVAL_REQUEST'::text) AND (source_table = 'approval_events'::text) AND (topic = 'ledgerline.approvals'::text) AND (event_type = 'ApprovalDecided'::text)))),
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
    rule_set_version text,
    CONSTRAINT payout_status_lines_amount CHECK ((amount_minor >= 0)),
    CONSTRAINT payout_status_lines_classification CHECK (((classification IS NULL) OR (classification = ANY (ARRAY['APPLIED'::text, 'ALREADY_RECORDED'::text, 'AMOUNT_MISMATCH'::text, 'UNEXPECTED_IN_STATUS'::text, 'DUPLICATE_IN_STATUS'::text, 'OUTCOME_CONFLICT'::text])))),
    CONSTRAINT payout_status_lines_classified CHECK (((classification IS NULL) = (classified_at IS NULL))),
    CONSTRAINT payout_status_lines_line_no CHECK ((line_no > 0)),
    CONSTRAINT payout_status_lines_reason CHECK ((((status = 'RETURNED'::text) = (return_reason IS NOT NULL)) AND ((return_reason IS NULL) OR (return_reason = ANY (ARRAY['ACCOUNT_CLOSED'::text, 'INVALID_DESTINATION'::text, 'DESTINATION_FROZEN'::text, 'OTHER'::text]))))),
    CONSTRAINT payout_status_lines_rule_set CHECK ((((classification IS NULL) = (rule_set_version IS NULL)) AND (rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'::text))),
    CONSTRAINT payout_status_lines_status CHECK ((status = ANY (ARRAY['PAID'::text, 'RETURNED'::text])))
);


ALTER TABLE ledger.payout_status_lines OWNER TO ledgerline_owner;

--
-- Name: COLUMN payout_status_lines.rule_set_version; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.payout_status_lines.rule_set_version IS 'The reconciliation rule set that classified the line; NULL while unclassified.';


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
    rule_set_version text NOT NULL,
    CONSTRAINT reconciliation_expectations_break CHECK (((status = 'BREAK'::text) = (break_id IS NOT NULL))),
    CONSTRAINT reconciliation_expectations_rule_set_version_check CHECK ((rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'::text)),
    CONSTRAINT reconciliation_expectations_status CHECK ((status = ANY (ARRAY['PENDING'::text, 'BREAK'::text, 'CLEARED'::text]))),
    CONSTRAINT reconciliation_expectations_subject_type CHECK ((subject_type = ANY (ARRAY['SETTLEMENT_ITEM'::text, 'BATCH_DEPOSIT'::text, 'PAYOUT_DEBIT'::text])))
);


ALTER TABLE ledger.reconciliation_expectations OWNER TO ledgerline_owner;

--
-- Name: COLUMN reconciliation_expectations.rule_set_version; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.reconciliation_expectations.rule_set_version IS 'The reconciliation rule set that recorded the expectation; immutable.';


--
-- Name: reconciliation_match_candidates; Type: TABLE; Schema: ledger; Owner: ledgerline_owner
--

CREATE TABLE ledger.reconciliation_match_candidates (
    id uuid NOT NULL,
    break_id uuid NOT NULL,
    rank smallint NOT NULL,
    pass text NOT NULL,
    subject_type text NOT NULL,
    subject_ids uuid[] NOT NULL,
    amount_minor bigint NOT NULL,
    score jsonb NOT NULL,
    rule_set_version text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT reconciliation_match_candidates_pass CHECK ((pass = ANY (ARRAY['COMPOSITE'::text, 'MANY_TO_ONE'::text]))),
    CONSTRAINT reconciliation_match_candidates_rank CHECK (((rank >= 1) AND (rank <= 100))),
    CONSTRAINT reconciliation_match_candidates_rule_set_version CHECK ((rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'::text)),
    CONSTRAINT reconciliation_match_candidates_score CHECK ((jsonb_typeof(score) = 'object'::text)),
    CONSTRAINT reconciliation_match_candidates_subject_type CHECK ((subject_type = ANY (ARRAY['SETTLEMENT_ITEM'::text, 'SETTLEMENT_BATCH'::text, 'PAYOUT'::text]))),
    CONSTRAINT reconciliation_match_candidates_subjects CHECK ((((cardinality(subject_ids) >= 1) AND (cardinality(subject_ids) <= 3)) AND (array_position(subject_ids, NULL::uuid) IS NULL) AND ((pass = 'COMPOSITE'::text) = (cardinality(subject_ids) = 1))))
);


ALTER TABLE ledger.reconciliation_match_candidates OWNER TO ledgerline_owner;

--
-- Name: TABLE reconciliation_match_candidates; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON TABLE ledger.reconciliation_match_candidates IS 'Candidates of an AMBIGUOUS_MATCH break, ranked; append-only.';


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
    rule_set_version text,
    CONSTRAINT settlement_report_lines_classification CHECK (((classification IS NULL) OR (classification = ANY (ARRAY['MATCHED'::text, 'UNEXPECTED_IN_REPORT'::text, 'DUPLICATE_IN_REPORT'::text, 'AMOUNT_MISMATCH'::text, 'FEE_MISMATCH'::text, 'CURRENCY_MISMATCH'::text, 'TIMING'::text, 'AMBIGUOUS_MATCH'::text])))),
    CONSTRAINT settlement_report_lines_classified CHECK (((classification IS NULL) = (classified_at IS NULL))),
    CONSTRAINT settlement_report_lines_currency CHECK ((currency ~ '^[A-Z]{3}$'::text)),
    CONSTRAINT settlement_report_lines_line_no CHECK ((line_no > 0)),
    CONSTRAINT settlement_report_lines_match CHECK (((matched_item_id IS NOT NULL) = COALESCE((classification = ANY (ARRAY['MATCHED'::text, 'AMOUNT_MISMATCH'::text, 'FEE_MISMATCH'::text, 'CURRENCY_MISMATCH'::text, 'TIMING'::text])), false))),
    CONSTRAINT settlement_report_lines_net CHECK ((net_minor = (gross_minor - fee_minor))),
    CONSTRAINT settlement_report_lines_operation CHECK ((operation = ANY (ARRAY['CAPTURE'::text, 'REFUND'::text]))),
    CONSTRAINT settlement_report_lines_rule_set CHECK ((((classification IS NULL) = (rule_set_version IS NULL)) AND (rule_set_version ~ '^[a-z0-9][a-z0-9.-]{0,31}$'::text))),
    CONSTRAINT settlement_report_lines_texts CHECK ((((length(batch_reference) >= 1) AND (length(batch_reference) <= 128)) AND ((length(processor_reference) >= 1) AND (length(processor_reference) <= 128)) AND ((length(merchant_reference) >= 1) AND (length(merchant_reference) <= 255)) AND ((length(authorization_reference) >= 1) AND (length(authorization_reference) <= 128))))
);


ALTER TABLE ledger.settlement_report_lines OWNER TO ledgerline_owner;

--
-- Name: COLUMN settlement_report_lines.rule_set_version; Type: COMMENT; Schema: ledger; Owner: ledgerline_owner
--

COMMENT ON COLUMN ledger.settlement_report_lines.rule_set_version IS 'The reconciliation rule set that classified the line; NULL while unclassified.';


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
1	3	1	2026-12-27 13:06:33.319222	2026-12-27 13:06:33.338591	2026-12-27 13:06:33.499509	COMPLETED	COMPLETED		2026-12-27 13:06:33.503162
2	3	2	2026-12-27 13:06:33.925697	2026-12-27 13:06:33.931736	2026-12-27 13:06:34.069204	COMPLETED	COMPLETED		2026-12-27 13:06:34.072929
3	3	3	2026-12-27 13:06:34.16968	2026-12-27 13:06:34.172976	2026-12-27 13:06:34.243334	COMPLETED	COMPLETED		2026-12-27 13:06:34.246548
4	3	4	2026-12-27 13:06:34.306396	2026-12-27 13:06:34.312506	2026-12-27 13:06:34.501546	COMPLETED	COMPLETED		2026-12-27 13:06:34.504146
5	3	5	2026-12-27 13:06:34.724996	2026-12-27 13:06:34.729227	2026-12-27 13:06:34.869775	COMPLETED	COMPLETED		2026-12-27 13:06:34.87291
\.


--
-- Data for Name: batch_job_execution_context; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_execution_context (job_execution_id, short_context, serialized_context) FROM stdin;
1	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
2	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
3	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
4	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
5	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAABdAANYmF0Y2gudmVyc2lvbnQABTYuMC43eA==	\N
\.


--
-- Data for Name: batch_job_execution_params; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_execution_params (job_execution_id, parameter_name, parameter_type, parameter_value, identifying) FROM stdin;
1	ledger	java.lang.String	b8d499ec-541b-4798-b1e4-ddc98812df1a	Y
1	principal	java.lang.String	00000000-0000-0000-0000-000000000000	N
1	integration	java.lang.String	SIM-A	Y
1	currency	java.lang.String	USD	Y
1	settlementDate	java.time.LocalDate	2026-12-28	Y
2	file	java.lang.String	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	Y
3	file	java.lang.String	287b5666-59ba-42f2-9773-8b6985c51f31	Y
4	file	java.lang.String	f9d4e081-03a3-4c83-9dfb-9ea117385576	Y
5	file	java.lang.String	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	Y
\.


--
-- Data for Name: batch_job_instance; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_job_instance (job_instance_id, version, job_name, job_key) FROM stdin;
1	0	settlementAssignmentJob	e3b0efdd0f212e20386e9aa352969f19
2	0	inboundFileJob	c95bf4181cd1e62a3a2cb6de44be618a
3	0	inboundFileJob	dfe0a8dbb9a443a832515ca59803bb4f
4	0	inboundFileJob	bef68279f6c0dc687c7b2f770ae322cf
5	0	inboundFileJob	724b8e85e086e3c498d583921d19577f
\.


--
-- Data for Name: batch_step_execution; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution (step_execution_id, version, step_name, job_execution_id, create_time, start_time, end_time, status, commit_count, read_count, filter_count, write_count, read_skip_count, write_skip_count, process_skip_count, rollback_count, exit_code, exit_message, last_updated) FROM stdin;
8	4	reconcileFileStep	4	2026-12-27 13:06:34.431016	2026-12-27 13:06:34.43378	2026-12-27 13:06:34.49369	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:34.497363
1	4	assignItemsStep	1	2026-12-27 13:06:33.351184	2026-12-27 13:06:33.355953	2026-12-27 13:06:33.411001	COMPLETED	1	5	0	5	0	0	0	0	COMPLETED		2026-12-27 13:06:33.417606
9	4	parseFileStep	5	2026-12-27 13:06:34.73833	2026-12-27 13:06:34.7427	2026-12-27 13:06:34.759713	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:34.76505
2	4	closeBatchStep	1	2026-12-27 13:06:33.428176	2026-12-27 13:06:33.431367	2026-12-27 13:06:33.487257	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:33.492575
3	4	parseFileStep	2	2026-12-27 13:06:33.939639	2026-12-27 13:06:33.942788	2026-12-27 13:06:33.968114	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:33.972331
10	4	reconcileFileStep	5	2026-12-27 13:06:34.777284	2026-12-27 13:06:34.7805	2026-12-27 13:06:34.860648	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:34.864951
4	4	reconcileFileStep	2	2026-12-27 13:06:33.982278	2026-12-27 13:06:33.985412	2026-12-27 13:06:34.057527	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:34.063405
5	4	parseFileStep	3	2026-12-27 13:06:34.179266	2026-12-27 13:06:34.181894	2026-12-27 13:06:34.196209	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:34.200425
6	4	reconcileFileStep	3	2026-12-27 13:06:34.21201	2026-12-27 13:06:34.214606	2026-12-27 13:06:34.234411	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:34.238621
7	4	parseFileStep	4	2026-12-27 13:06:34.319255	2026-12-27 13:06:34.321826	2026-12-27 13:06:34.417766	COMPLETED	1	0	0	0	0	0	0	0	COMPLETED		2026-12-27 13:06:34.421015
\.


--
-- Data for Name: batch_step_execution_context; Type: TABLE DATA; Schema: batch; Owner: ledgerline_owner
--

COPY batch.batch_step_execution_context (step_execution_id, short_context, serialized_context) FROM stdin;
9	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMDZjOTh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
1	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAAEdAAcc2V0dGxlYWJsZS5sYXN0VHJhbnNhY3Rpb25JZHQAJDU5OWEwZGViLWM3MjMtNGU2Yi04MzMyLTVjNGFlZmEwZjBhZHQAGXNldHRsZWFibGUubGFzdFJlY29yZGVkQXR0ABsyMDI2LTEyLTI3VDE4OjA2OjMwLjgzNjk1N1p0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAOm9yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLml0ZW0uQ2h1bmtPcmllbnRlZFN0ZXB4	\N
6	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMTQ3Zjh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
2	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGdjb20ubGVkZ2VybGluZS5zZXR0bGVtZW50LmFwcGxpY2F0aW9uLlNldHRsZW1lbnRKb2JDb25maWd1cmF0aW9uJFNldHRsZW1lbnRDbG9zZVRhc2tsZXQkJFNwcmluZ0NHTElCJCQwdAANYmF0Y2gudmVyc2lvbnQABTYuMC43dAAOYmF0Y2guc3RlcFR5cGV0ADdvcmcuc3ByaW5nZnJhbWV3b3JrLmJhdGNoLmNvcmUuc3RlcC50YXNrbGV0LlRhc2tsZXRTdGVweA==	\N
3	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMDZjOTh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
7	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMDZjOTh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
4	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMTQ3Zjh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
10	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMTQ3Zjh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
5	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMDZjOTh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
8	rO0ABXNyABFqYXZhLnV0aWwuSGFzaE1hcAUH2sHDFmDRAwACRgAKbG9hZEZhY3RvckkACXRocmVzaG9sZHhwP0AAAAAAAAx3CAAAABAAAAADdAARYmF0Y2gudGFza2xldFR5cGV0AGNjb20ubGVkZ2VybGluZS5yZWNvbmNpbGlhdGlvbi5hcHBsaWNhdGlvbi5SZWNvbmNpbGlhdGlvbkpvYkNvbmZpZ3VyYXRpb24kJExhbWJkYS8weDAwMDAwMjE3MDFhMTQ3Zjh0AA1iYXRjaC52ZXJzaW9udAAFNi4wLjd0AA5iYXRjaC5zdGVwVHlwZXQAN29yZy5zcHJpbmdmcmFtZXdvcmsuYmF0Y2guY29yZS5zdGVwLnRhc2tsZXQuVGFza2xldFN0ZXB4	\N
\.


--
-- Data for Name: account_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.account_balances (account_id, normal_balance, allow_negative, posted_debits, posted_credits, pending_debits, pending_credits, version, updated_at) FROM stdin;
5a93dd0b-5c80-4a62-8a2d-5c8a563cbee8	DEBIT	t	0	0	0	0	0	2026-12-27 18:06:28.420548+00
7c27b471-2061-441a-9e50-36553711f213	DEBIT	t	0	0	0	0	0	2026-12-27 18:06:28.761188+00
bbea8371-a57d-4e15-8396-32d7b9b0d267	DEBIT	t	15500	15500	0	0	6	2026-12-27 18:06:33.440744+00
dfa2323b-bdeb-4983-bf0a-b2cf388ab418	CREDIT	t	31774	31774	0	800	16	2026-12-27 18:06:33.74624+00
fa1eddaf-fd6e-4040-81bd-e835c0269156	DEBIT	t	10	0	0	0	1	2026-12-27 18:06:29.196946+00
cfcdd58a-525e-431c-841d-27e6c74e4606	DEBIT	t	10238	10238	0	0	2	2026-12-27 18:06:34.621257+00
76ec2a26-9ef9-4b19-a1f9-5c79890ecef1	CREDIT	f	25628	25628	0	0	4	2026-12-27 18:06:34.785292+00
30b0feba-fd40-4e4b-bdf4-3a95b8f58355	DEBIT	t	700	0	0	0	1	2026-12-27 18:06:34.785292+00
72ba73c2-8403-4c9d-835a-261af76bb88d	CREDIT	t	0	11	0	0	2	2026-12-27 18:06:34.984361+00
2a3487ea-d37c-4424-a238-9e26c7b66c54	DEBIT	t	66739	17514	0	0	8	2026-12-27 18:06:34.984361+00
ca8d0609-9a2e-463f-84c8-5b49a2879314	CREDIT	t	0	900	0	300	6	2026-12-27 18:06:29.510094+00
09674b4f-227b-4bf0-8a17-b2fc1a3c0d25	CREDIT	f	0	1084	0	0	1	2026-12-27 18:06:29.770699+00
f50d46db-9750-4437-ba0e-bf189f93b0c9	DEBIT	t	0	1000	0	0	1	2026-12-27 18:06:29.770699+00
e758a7a2-f1da-4711-b294-bc63ff6ea7da	DEBIT	t	1084	0	0	0	1	2026-12-27 18:06:29.770699+00
fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	CREDIT	t	0	686	0	0	4	2026-12-27 18:06:31.242816+00
d650a269-df85-44a9-9696-9603c1c36c67	CREDIT	f	9900	57500	1100	0	18	2026-12-27 18:06:31.549145+00
9d220a4b-d345-44bd-b3ca-e1a315fa8162	DEBIT	t	262	0	0	0	1	2026-12-27 18:06:33.440744+00
\.


--
-- Data for Name: accounting_periods; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounting_periods (id, ledger_id, starts_at, ends_at, status, created_at, closed_at, closed_by_api_key_id) FROM stdin;
bfa32b12-679d-49e7-a3f3-571bbec353f7	b8d499ec-541b-4798-b1e4-ddc98812df1a	2026-12-01 00:00:00+00	2027-01-01 00:00:00+00	OPEN	2026-12-27 18:06:28.420548+00	\N	\N
17dbdec4-f647-4bd2-b796-ce15e19d9c4d	b8d499ec-541b-4798-b1e4-ddc98812df1a	2027-01-01 00:00:00+00	2027-02-01 00:00:00+00	OPEN	2026-12-27 18:06:28.420548+00	\N	\N
39f09a75-367c-4d5e-872e-3646e834c6e4	b8d499ec-541b-4798-b1e4-ddc98812df1a	2026-11-01 00:00:00+00	2026-12-01 00:00:00+00	CLOSED	2026-12-27 18:06:29.557085+00	2026-12-27 18:06:29.633098+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8
\.


--
-- Data for Name: accounts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency, allow_negative, created_at, system_role) FROM stdin;
2a3487ea-d37c-4424-a238-9e26c7b66c54	b8d499ec-541b-4798-b1e4-ddc98812df1a	BANK_CASH	Cash at settlement bank	ASSET	DEBIT	USD	t	2026-12-27 18:06:28.420548+00	BANK_CASH
5a93dd0b-5c80-4a62-8a2d-5c8a563cbee8	b8d499ec-541b-4798-b1e4-ddc98812df1a	PROCESSOR_RECEIVABLE	Receivable from card processor	ASSET	DEBIT	USD	t	2026-12-27 18:06:28.420548+00	\N
cfcdd58a-525e-431c-841d-27e6c74e4606	b8d499ec-541b-4798-b1e4-ddc98812df1a	SETTLEMENT_CLEARING	Settlement clearing	ASSET	DEBIT	USD	t	2026-12-27 18:06:28.420548+00	SETTLEMENT_CLEARING
ca8d0609-9a2e-463f-84c8-5b49a2879314	b8d499ec-541b-4798-b1e4-ddc98812df1a	MERCHANT_PAYABLE	Payable to merchants	LIABILITY	CREDIT	USD	t	2026-12-27 18:06:28.420548+00	\N
d650a269-df85-44a9-9696-9603c1c36c67	b8d499ec-541b-4798-b1e4-ddc98812df1a	CUSTOMER_WALLETS	Customer wallet balances	LIABILITY	CREDIT	USD	f	2026-12-27 18:06:28.420548+00	\N
fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	b8d499ec-541b-4798-b1e4-ddc98812df1a	FEE_REVENUE	Processing fee revenue	REVENUE	CREDIT	USD	t	2026-12-27 18:06:28.420548+00	FEE_REVENUE
f50d46db-9750-4437-ba0e-bf189f93b0c9	b8d499ec-541b-4798-b1e4-ddc98812df1a	FX_POSITION_USD	FX position USD	ASSET	DEBIT	USD	t	2026-12-27 18:06:28.420548+00	FX_POSITION
72ba73c2-8403-4c9d-835a-261af76bb88d	b8d499ec-541b-4798-b1e4-ddc98812df1a	SUSPENSE	Suspense for unmatched items	LIABILITY	CREDIT	USD	t	2026-12-27 18:06:28.420548+00	\N
fa1eddaf-fd6e-4040-81bd-e835c0269156	b8d499ec-541b-4798-b1e4-ddc98812df1a	WRITE_OFF_EXPENSE	Write-off expense	EXPENSE	DEBIT	USD	t	2026-12-27 18:06:28.420548+00	\N
9d220a4b-d345-44bd-b3ca-e1a315fa8162	b8d499ec-541b-4798-b1e4-ddc98812df1a	PROCESSOR_FEE_EXPENSE	Processor fee expense	EXPENSE	DEBIT	USD	t	2026-12-27 18:06:28.420548+00	PROCESSOR_FEE_EXPENSE
76ec2a26-9ef9-4b19-a1f9-5c79890ecef1	b8d499ec-541b-4798-b1e4-ddc98812df1a	PAYOUTS_IN_TRANSIT	Merchant payouts in transit	LIABILITY	CREDIT	USD	f	2026-12-27 18:06:28.420548+00	PAYOUTS_IN_TRANSIT
30b0feba-fd40-4e4b-bdf4-3a95b8f58355	b8d499ec-541b-4798-b1e4-ddc98812df1a	BANK_FEE_EXPENSE	Bank fee expense	EXPENSE	DEBIT	USD	t	2026-12-27 18:06:28.420548+00	BANK_FEE_EXPENSE
dfa2323b-bdeb-4983-bf0a-b2cf388ab418	b8d499ec-541b-4798-b1e4-ddc98812df1a	MERCHANT_PAYABLE_M1	Merchant payable M1	LIABILITY	CREDIT	USD	t	2026-12-27 18:06:28.563524+00	\N
bbea8371-a57d-4e15-8396-32d7b9b0d267	b8d499ec-541b-4798-b1e4-ddc98812df1a	PROCESSOR_RECEIVABLE_SIM-A	Processor receivable SIM-A	ASSET	DEBIT	USD	t	2026-12-27 18:06:28.711729+00	\N
7c27b471-2061-441a-9e50-36553711f213	b8d499ec-541b-4798-b1e4-ddc98812df1a	PROCESSOR_RECEIVABLE_SIM-B	Processor receivable SIM-B	ASSET	DEBIT	USD	t	2026-12-27 18:06:28.761188+00	\N
09674b4f-227b-4bf0-8a17-b2fc1a3c0d25	b8d499ec-541b-4798-b1e4-ddc98812df1a	EUR_WALLET	EUR wallet	LIABILITY	CREDIT	EUR	f	2026-12-27 18:06:29.716602+00	\N
e758a7a2-f1da-4711-b294-bc63ff6ea7da	b8d499ec-541b-4798-b1e4-ddc98812df1a	FX_POSITION_EUR	FX position EUR	ASSET	DEBIT	EUR	t	2026-12-27 18:06:29.736489+00	FX_POSITION
\.


--
-- Data for Name: api_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.api_keys (id, name, secret_hash, scopes, ledger_id, created_at, revoked_at) FROM stdin;
00000000-0000-0000-0000-000000000000	system: pre-attribution backfill	\\x0000000000000000000000000000000000000000000000000000000000000000	{ledger:read}	\N	2026-12-27 18:06:19.453905+00	2026-12-27 18:06:19.453905+00
eaf5a179-d889-42e5-a0cb-2012ca071fd8	test-e1db2889-2692-49d5-a163-4eb38ab53f26	\\x5af2fe9bb34ce5127632324c3ac6f57bb513670bac87029a84e17d8ba8d9250f	{ledger:admin,ledger:post,ledger:read}	\N	2026-12-27 18:06:28.064038+00	\N
3523cfa9-3082-4ee7-8687-a519731b38ab	test-6bdd6881-532f-4843-be19-b3e1563dd1fb	\\xdf987bc47975975564bd0b6b4717a71505b85aa68b07a8f480b333b922653bbc	{ledger:approve,ledger:read}	\N	2026-12-27 18:06:34.60243+00	\N
b9c09416-b610-4eb5-a90d-dceec671f592	test-3200e931-b951-450f-b17a-91afbb9a5b72	\\x8f96ab6812fd2bab22271a517cbe2fbdea5f61a90483fa7e0d5ad01cee935fd3	{ledger:approve,ledger:read}	\N	2026-12-27 18:06:34.972399+00	\N
\.


--
-- Data for Name: approval_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.approval_events (id, ledger_id, approval_request_id, kind, status, occurred_at) FROM stdin;
a9681e02-9b07-4d91-a845-5098ed4dd991	b8d499ec-541b-4798-b1e4-ddc98812df1a	7c5d7460-92dd-4e71-8165-642468a32b8f	APPROVAL_REQUESTED	PROPOSED	2026-12-27 18:06:34.567638+00
f9faa15b-a93e-471d-a2cd-6190a72406be	b8d499ec-541b-4798-b1e4-ddc98812df1a	7c5d7460-92dd-4e71-8165-642468a32b8f	APPROVAL_DECIDED	APPROVED	2026-12-27 18:06:34.624404+00
6de7ffb6-bc1a-46d8-ab52-60431171dd68	b8d499ec-541b-4798-b1e4-ddc98812df1a	009dcadb-d0ca-44c7-8d59-e149684e7495	APPROVAL_REQUESTED	PROPOSED	2026-12-27 18:06:34.949055+00
ca5951e4-acdb-409c-a486-4782d3eec685	b8d499ec-541b-4798-b1e4-ddc98812df1a	009dcadb-d0ca-44c7-8d59-e149684e7495	APPROVAL_DECIDED	APPROVED	2026-12-27 18:06:34.986823+00
060597e9-94ec-469c-b6fd-300da3bdbec9	b8d499ec-541b-4798-b1e4-ddc98812df1a	73701424-0b03-4d4d-a351-e5c999bae6bc	APPROVAL_REQUESTED	PROPOSED	2026-12-27 18:06:35.065134+00
\.


--
-- Data for Name: approval_policy; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.approval_policy (id, protected_from) FROM stdin;
1	2026-12-27 18:06:20.942393+00
\.


--
-- Data for Name: approval_requests; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.approval_requests (id, ledger_id, action, payload, reason, break_id, candidate_id, rule_set_version, requested_by_api_key_id, status, expires_at, decided_by_api_key_id, decided_at, decision_note, executed_transaction_id, executed_match_id, executed_at, created_at) FROM stdin;
7c5d7460-92dd-4e71-8165-642468a32b8f	b8d499ec-541b-4798-b1e4-ddc98812df1a	MANUAL_MATCH	{"pass": "COMPOSITE", "score": {"amount": "EXACT", "subjects": 1, "pool_limit": 12, "max_subjects": 3, "integration_matched": false, "window_business_days": 2, "reverse_candidate_lines": 2, "date_distance_business_days": 0}, "break_id": "56643cda-b1a1-4e82-849a-89b58f90cd66", "currency": "USD", "subject_ids": ["66b8ace1-ef44-4c1b-9392-53694bed5636"], "amount_minor": 10238, "candidate_id": "73ab37dd-ee77-49c0-9b51-a244b48532c8", "subject_type": "SETTLEMENT_BATCH", "candidate_rank": 1, "rule_set_version": "recon-2"}	deposit identified	56643cda-b1a1-4e82-849a-89b58f90cd66	73ab37dd-ee77-49c0-9b51-a244b48532c8	recon-2	eaf5a179-d889-42e5-a0cb-2012ca071fd8	EXECUTED	2026-12-30 18:06:34.567638+00	3523cfa9-3082-4ee7-8687-a519731b38ab	2026-12-27 18:06:34.624404+00	matches the batch	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	c6640be8-5352-4813-a02d-0867335b473e	2026-12-27 18:06:34.624404+00	2026-12-27 18:06:34.567638+00
009dcadb-d0ca-44c7-8d59-e149684e7495	b8d499ec-541b-4798-b1e4-ddc98812df1a	WRITE_OFF	{"break_id": "2e7d82c6-322c-4c56-ab6b-181e9110768b", "adjustment": {"entries": [{"currency": "USD", "direction": "DEBIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 1}, {"currency": "USD", "direction": "CREDIT", "account_id": "72ba73c2-8403-4c9d-835a-261af76bb88d", "amount_minor": 1}], "description": "unidentified bank credit", "adjusts_transaction_id": "d5cafcb0-21b1-4c38-90e2-1debcf49a4b8"}}	unidentified bank credit	2e7d82c6-322c-4c56-ab6b-181e9110768b	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	EXECUTED	2026-12-30 18:06:34.949055+00	b9c09416-b610-4eb5-a90d-dceec671f592	2026-12-27 18:06:34.986823+00	credit accepted	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	\N	2026-12-27 18:06:34.986823+00	2026-12-27 18:06:34.949055+00
73701424-0b03-4d4d-a351-e5c999bae6bc	b8d499ec-541b-4798-b1e4-ddc98812df1a	ADJUSTMENT	{"adjustment": {"entries": [{"currency": "USD", "direction": "DEBIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 2}, {"currency": "USD", "direction": "CREDIT", "account_id": "72ba73c2-8403-4c9d-835a-261af76bb88d", "amount_minor": 2}], "description": "pending bank correction"}}	pending bank correction	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	PROPOSED	2026-12-30 18:06:35.065134+00	\N	\N	\N	\N	\N	\N	2026-12-27 18:06:35.065134+00
\.


--
-- Data for Name: balance_rebuilds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.balance_rebuilds (id, ledger_id, mode, requested_by_api_key_id, started_at, finished_at, accounts_checked, differences, repaired_accounts) FROM stdin;
\.


--
-- Data for Name: bank_statement_lines; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.bank_statement_lines (id, file_id, line_no, value_date, bank_reference, description, amount_minor, counterparty_reference, classification, matched_batch_id, matched_payout_id, transaction_id, late, classified_at, rule_set_version, manual_approval_id) FROM stdin;
d394fce5-1c20-4e74-8afc-50f0f53729bb	f9d4e081-03a3-4c83-9dfb-9ea117385576	2	2026-12-28	FIX-1	TRANSFER	10238	REF-UNKNOWN	AMBIGUOUS_MATCH	\N	\N	\N	f	2026-12-27 18:06:34.468598+00	recon-2	\N
c6640be8-5352-4813-a02d-0867335b473e	f9d4e081-03a3-4c83-9dfb-9ea117385576	1	2026-12-28	FIX-0	SETTLEMENT	10238		DEPOSIT_MATCHED	66b8ace1-ef44-4c1b-9392-53694bed5636	\N	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	f	2026-12-27 18:06:34.651345+00	recon-2	7c5d7460-92dd-4e71-8165-642468a32b8f
1f4e3249-6d94-4fc3-839c-cb861133a1f7	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	3	2026-12-27	FIX-2	PAYOUT	-12814	PAYOUT:d9e0115a-2ef8-4965-978f-7fd1f803f160	PAYOUT_MATCHED	\N	d9e0115a-2ef8-4965-978f-7fd1f803f160	55ca2424-86cb-4c01-88b3-d64dfb7d8884	f	2026-12-27 18:06:34.806047+00	recon-2	\N
7562fe39-b6d5-452c-a7bf-6faca5b72cc4	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	4	2026-12-27	FIX-3	SERVICE CHARGE	-700	FEE	FEE_MATCHED	\N	\N	252253f2-0ad6-4ce3-a5fc-05cdee8bc50f	f	2026-12-27 18:06:34.821998+00	recon-2	\N
c795eeec-e3f8-44b5-a3aa-1363521fb35d	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	5	2026-12-27	FIX-4	INTEREST	1	REF-FIXTURE	UNEXPECTED_CREDIT	\N	\N	\N	f	2026-12-27 18:06:34.827906+00	recon-2	\N
\.


--
-- Data for Name: business_calendars; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.business_calendars (code, time_zone, created_by_api_key_id, created_at) FROM stdin;
FIX-UTC	UTC	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.151547+00
\.


--
-- Data for Name: calendar_holidays; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.calendar_holidays (calendar_code, holiday_date, name, created_by_api_key_id, created_at) FROM stdin;
FIX-UTC	2027-12-27	Fixture holiday	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.229557+00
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
9dada95f-4ffe-4f20-9525-2ecc50991243	aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	DEBIT	50000	POSTED	2026-12-27 18:06:28.885858+00	1	2026-12-27 18:06:28.870902+00
f58ce147-9bdd-43be-9fa0-748e8a9cdd21	aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	CREDIT	50000	POSTED	2026-12-27 18:06:28.885858+00	1	2026-12-27 18:06:28.870902+00
e0f3230a-1c6a-46a1-9e67-1d2b0cd4e453	8145e6e5-75a7-4452-8755-02b5d43ca912	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	DEBIT	4000	POSTED	2026-12-27 18:06:29.077526+00	2	2026-12-27 18:06:29.071513+00
1e39c9c2-a44c-4759-b39b-29a2931fc379	8145e6e5-75a7-4452-8755-02b5d43ca912	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	CREDIT	4000	POSTED	2026-12-27 18:06:29.077526+00	2	2026-12-27 18:06:29.071513+00
33dfded8-0521-4f5c-b1fd-c1fcddd6779c	00861da5-6f0e-4415-8b4e-717793cef991	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	CREDIT	4000	POSTED	2026-12-27 18:06:29.142495+00	3	2026-12-27 18:06:29.13093+00
b72f73b0-b253-469d-b4f4-16064b2ad4a8	00861da5-6f0e-4415-8b4e-717793cef991	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	4000	POSTED	2026-12-27 18:06:29.142495+00	3	2026-12-27 18:06:29.13093+00
6710b3a0-fd4f-4875-b33a-3d3716d2787b	7c2de829-90cd-478e-8d51-5652ae0fe34a	b8d499ec-541b-4798-b1e4-ddc98812df1a	fa1eddaf-fd6e-4040-81bd-e835c0269156	USD	DEBIT	10	POSTED	2026-12-27 18:06:29.206704+00	1	2026-12-27 18:06:29.196946+00
e64e4346-6a2d-40b7-b69e-66a581e19a04	7c2de829-90cd-478e-8d51-5652ae0fe34a	b8d499ec-541b-4798-b1e4-ddc98812df1a	72ba73c2-8403-4c9d-835a-261af76bb88d	USD	CREDIT	10	POSTED	2026-12-27 18:06:29.206704+00	1	2026-12-27 18:06:29.196946+00
b122f2dd-6abf-4ba2-9918-15fd41d4db15	174f283b-a5c3-4713-9ac2-68266ee838da	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	1200	DISCARDED	2026-12-27 18:06:29.267394+00	4	2026-12-27 18:06:29.260353+00
1d18d846-459c-4ab3-8409-674523a442cc	174f283b-a5c3-4713-9ac2-68266ee838da	b8d499ec-541b-4798-b1e4-ddc98812df1a	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	CREDIT	1200	DISCARDED	2026-12-27 18:06:29.267394+00	1	2026-12-27 18:06:29.260353+00
c5d7e96f-a8fc-4cbd-94c4-c090cccba65a	7e749959-a4a8-4150-b5dd-ad718fcb6c05	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	900	POSTED	2026-12-27 18:06:29.341199+00	6	2026-12-27 18:06:29.335472+00
92e7b966-b7d4-444e-a44f-86fb99f98857	7e749959-a4a8-4150-b5dd-ad718fcb6c05	b8d499ec-541b-4798-b1e4-ddc98812df1a	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	CREDIT	900	POSTED	2026-12-27 18:06:29.341199+00	3	2026-12-27 18:06:29.335472+00
934bcd1a-16ec-4e07-a3db-45655deb396c	87cb2484-7659-4e37-9909-b298191f96b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	700	DISCARDED	2026-12-27 18:06:29.427252+00	7	2026-12-27 18:06:29.421436+00
e9a2841b-e005-44db-bba6-1c425a28adc0	87cb2484-7659-4e37-9909-b298191f96b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	CREDIT	700	DISCARDED	2026-12-27 18:06:29.427252+00	4	2026-12-27 18:06:29.421436+00
063e5aba-baf5-40bb-9677-c26d1fbfa7fc	f55ab203-13b4-4e40-b06a-6c4895b428b5	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	300	PENDING	2026-12-27 18:06:29.515543+00	9	2026-12-27 18:06:29.510094+00
29e2c8d6-67de-4e3f-b1e5-b3f4a9385ac7	f55ab203-13b4-4e40-b06a-6c4895b428b5	b8d499ec-541b-4798-b1e4-ddc98812df1a	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	CREDIT	300	PENDING	2026-12-27 18:06:29.515543+00	6	2026-12-27 18:06:29.510094+00
836c8c78-9492-4e46-8918-259fbdc8d9d1	773bf949-fe7d-4a4d-bdab-83b562e82a58	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	DEBIT	2500	POSTED	2026-11-11 00:00:00+00	4	2026-12-27 18:06:29.587296+00
512c9cab-c37a-45c3-abcc-3f705669546c	773bf949-fe7d-4a4d-bdab-83b562e82a58	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	CREDIT	2500	POSTED	2026-11-11 00:00:00+00	10	2026-12-27 18:06:29.587296+00
3d211f7f-a146-4f95-9c65-14c66207ac19	f640ef84-218b-4f6d-b755-da5290d0f3c2	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	1000	POSTED	2026-12-27 18:06:29.788579+00	11	2026-12-27 18:06:29.770699+00
c126b78a-17d2-40b7-8391-506e64c2237e	f640ef84-218b-4f6d-b755-da5290d0f3c2	b8d499ec-541b-4798-b1e4-ddc98812df1a	f50d46db-9750-4437-ba0e-bf189f93b0c9	USD	CREDIT	1000	POSTED	2026-12-27 18:06:29.788579+00	1	2026-12-27 18:06:29.770699+00
a849de5c-ba73-4816-a845-9089d09555bf	f640ef84-218b-4f6d-b755-da5290d0f3c2	b8d499ec-541b-4798-b1e4-ddc98812df1a	e758a7a2-f1da-4711-b294-bc63ff6ea7da	EUR	DEBIT	1084	POSTED	2026-12-27 18:06:29.788579+00	1	2026-12-27 18:06:29.770699+00
89f239a0-d47e-41b6-9de9-8c16e8719629	f640ef84-218b-4f6d-b755-da5290d0f3c2	b8d499ec-541b-4798-b1e4-ddc98812df1a	09674b4f-227b-4bf0-8a17-b2fc1a3c0d25	EUR	CREDIT	1084	POSTED	2026-12-27 18:06:29.788579+00	1	2026-12-27 18:06:29.770699+00
192e92eb-fb90-43e8-9c6f-ec89cda6c2c5	2df4c47a-6a4a-470c-a5af-8df34712d94a	b8d499ec-541b-4798-b1e4-ddc98812df1a	bbea8371-a57d-4e15-8396-32d7b9b0d267	USD	DEBIT	10000	POSTED	2026-12-27 18:06:30.124375+00	1	2026-12-27 18:06:30.108158+00
6a08aa35-f492-4a81-bea4-9375edaf64ba	2df4c47a-6a4a-470c-a5af-8df34712d94a	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	9680	POSTED	2026-12-27 18:06:30.124375+00	1	2026-12-27 18:06:30.108158+00
fc5e7bab-0a3c-42c7-90de-0263d36e475d	2df4c47a-6a4a-470c-a5af-8df34712d94a	b8d499ec-541b-4798-b1e4-ddc98812df1a	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	USD	CREDIT	320	POSTED	2026-12-27 18:06:30.124375+00	1	2026-12-27 18:06:30.108158+00
755bd9d5-86c9-4ab4-a55c-7679c201b85d	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	DEBIT	3000	POSTED	2026-12-27 18:06:30.365958+00	2	2026-12-27 18:06:30.351474+00
d0c4de7d-653e-436f-b5be-96cc6a4fb092	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	b8d499ec-541b-4798-b1e4-ddc98812df1a	bbea8371-a57d-4e15-8396-32d7b9b0d267	USD	CREDIT	3000	POSTED	2026-12-27 18:06:30.365958+00	2	2026-12-27 18:06:30.351474+00
42d61265-561b-4852-8d67-2d4f448fcdc8	09ce5205-91d4-48e4-ae92-a203eee0fda0	b8d499ec-541b-4798-b1e4-ddc98812df1a	bbea8371-a57d-4e15-8396-32d7b9b0d267	USD	DEBIT	2000	POSTED	2026-12-27 18:06:30.551911+00	3	2026-12-27 18:06:30.544687+00
f551f62e-20f2-4dca-bed7-f60064e358d2	09ce5205-91d4-48e4-ae92-a203eee0fda0	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	1912	POSTED	2026-12-27 18:06:30.551911+00	3	2026-12-27 18:06:30.544687+00
d5462ee7-c402-44f4-9a65-779d97ed451e	09ce5205-91d4-48e4-ae92-a203eee0fda0	b8d499ec-541b-4798-b1e4-ddc98812df1a	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	USD	CREDIT	88	POSTED	2026-12-27 18:06:30.551911+00	2	2026-12-27 18:06:30.544687+00
156a416b-1a10-493e-8a9b-ccd7468867c0	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	DEBIT	2000	POSTED	2026-12-27 18:06:30.661276+00	4	2026-12-27 18:06:30.654624+00
4b11d418-2a78-4e89-baac-54fe581b7557	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	b8d499ec-541b-4798-b1e4-ddc98812df1a	bbea8371-a57d-4e15-8396-32d7b9b0d267	USD	CREDIT	2000	POSTED	2026-12-27 18:06:30.661276+00	4	2026-12-27 18:06:30.654624+00
6bce8850-f5ac-4a36-8476-32d60b06617a	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	b8d499ec-541b-4798-b1e4-ddc98812df1a	bbea8371-a57d-4e15-8396-32d7b9b0d267	USD	DEBIT	3500	POSTED	2026-12-27 18:06:30.836957+00	5	2026-12-27 18:06:30.830017+00
4ca16ebe-dd03-4e52-acff-541133b66ab2	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	3368	POSTED	2026-12-27 18:06:30.836957+00	5	2026-12-27 18:06:30.830017+00
b9a6d234-53d9-4858-9ed1-8b22bedc32a9	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	b8d499ec-541b-4798-b1e4-ddc98812df1a	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	USD	CREDIT	132	POSTED	2026-12-27 18:06:30.836957+00	3	2026-12-27 18:06:30.830017+00
6ff9fe19-f55c-4157-bfe8-cef53dbf8271	4c28770c-56c4-41f8-a8c7-f0362843c248	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	4000	DISCARDED	2026-12-27 18:06:31.216941+00	12	2026-12-27 18:06:31.201859+00
c38205f0-3529-4209-8ac9-990eb36be3c9	4c28770c-56c4-41f8-a8c7-f0362843c248	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	4000	DISCARDED	2026-12-27 18:06:31.216941+00	6	2026-12-27 18:06:31.201859+00
57e70907-4c8e-4357-a12f-64d956206e88	17ab38ab-2912-4992-a872-1b128b451834	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	4000	POSTED	2026-12-27 18:06:31.252468+00	14	2026-12-27 18:06:31.242816+00
b0df6230-53c4-420d-bae7-6b9dd5dd00d6	17ab38ab-2912-4992-a872-1b128b451834	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	4000	POSTED	2026-12-27 18:06:31.252468+00	8	2026-12-27 18:06:31.242816+00
430234fe-387b-4604-a8a0-78b1a5c746e5	05a7c235-6f96-41a0-998c-d844cd6e05a5	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	DEBIT	146	POSTED	2026-12-27 18:06:31.246054+00	9	2026-12-27 18:06:31.242816+00
4b08713d-4eeb-4e7a-a954-caa1de1edaef	05a7c235-6f96-41a0-998c-d844cd6e05a5	b8d499ec-541b-4798-b1e4-ddc98812df1a	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	USD	CREDIT	146	POSTED	2026-12-27 18:06:31.246054+00	4	2026-12-27 18:06:31.242816+00
9129eda3-3223-48cc-b2a2-f3d6631c7d35	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	DEBIT	1000	POSTED	2026-12-27 18:06:31.356949+00	10	2026-12-27 18:06:31.350563+00
64f0b42c-9968-45ed-ab9c-1684be401d5b	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	CREDIT	1000	POSTED	2026-12-27 18:06:31.356949+00	15	2026-12-27 18:06:31.350563+00
301cab49-ad39-4c66-bcb7-b94c6a8ae11d	ffb7dcce-7431-4df7-bda1-d2dfbc147ea6	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	800	PENDING	2026-12-27 18:06:31.427852+00	16	2026-12-27 18:06:31.416008+00
43207951-9d6a-49e3-8f26-88401ba3e776	ffb7dcce-7431-4df7-bda1-d2dfbc147ea6	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	800	PENDING	2026-12-27 18:06:31.427852+00	11	2026-12-27 18:06:31.416008+00
b5ff7c91-d14b-4a23-801f-50b3f725f7bb	38e4516d-d63d-4de8-8cfc-ff6db7b27e71	b8d499ec-541b-4798-b1e4-ddc98812df1a	d650a269-df85-44a9-9696-9603c1c36c67	USD	DEBIT	600	DISCARDED	2026-12-27 18:06:31.495066+00	17	2026-12-27 18:06:31.480656+00
ba8dfca0-44d8-48c5-8e6a-d022e06c0445	38e4516d-d63d-4de8-8cfc-ff6db7b27e71	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	600	DISCARDED	2026-12-27 18:06:31.495066+00	12	2026-12-27 18:06:31.480656+00
b3d9589b-1c48-4d04-abca-fa6274f2edc2	c37410ad-4ab0-4c66-951e-691afb3aa889	b8d499ec-541b-4798-b1e4-ddc98812df1a	bbea8371-a57d-4e15-8396-32d7b9b0d267	USD	CREDIT	10500	POSTED	2026-12-27 18:06:33.456568+00	6	2026-12-27 18:06:33.440744+00
7e5fc001-6f9d-47af-92db-738ab2a4e1dc	c37410ad-4ab0-4c66-951e-691afb3aa889	b8d499ec-541b-4798-b1e4-ddc98812df1a	cfcdd58a-525e-431c-841d-27e6c74e4606	USD	DEBIT	10238	POSTED	2026-12-27 18:06:33.456568+00	1	2026-12-27 18:06:33.440744+00
ba3fa456-81bd-455a-a28f-400e3d05ecf3	c37410ad-4ab0-4c66-951e-691afb3aa889	b8d499ec-541b-4798-b1e4-ddc98812df1a	9d220a4b-d345-44bd-b3ca-e1a315fa8162	USD	DEBIT	262	POSTED	2026-12-27 18:06:33.456568+00	1	2026-12-27 18:06:33.440744+00
1bc4dabe-4b16-4f78-a48e-1b394a426019	0ae76d0b-4010-4cda-a919-c3966c855d3c	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	DEBIT	12814	POSTED	2026-12-27 18:06:33.576505+00	14	2026-12-27 18:06:33.551229+00
a7083c4f-e1cc-4912-b8c8-034a941d396a	0ae76d0b-4010-4cda-a919-c3966c855d3c	b8d499ec-541b-4798-b1e4-ddc98812df1a	76ec2a26-9ef9-4b19-a1f9-5c79890ecef1	USD	CREDIT	12814	POSTED	2026-12-27 18:06:33.576505+00	1	2026-12-27 18:06:33.551229+00
96681c55-4dd8-458e-90fd-ce8081e82251	3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	CREDIT	12814	POSTED	2026-12-27 18:06:33.696816+00	15	2026-12-27 18:06:33.693869+00
401c0c1f-5796-45a2-a946-10ffa96ec70f	3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70	b8d499ec-541b-4798-b1e4-ddc98812df1a	76ec2a26-9ef9-4b19-a1f9-5c79890ecef1	USD	DEBIT	12814	POSTED	2026-12-27 18:06:33.696816+00	2	2026-12-27 18:06:33.693869+00
455cafd9-1471-4ecb-836f-1357d45f6674	51814651-ac28-43ee-8201-d7fc9f77ea74	b8d499ec-541b-4798-b1e4-ddc98812df1a	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	DEBIT	12814	POSTED	2026-12-27 18:06:33.757498+00	16	2026-12-27 18:06:33.74624+00
ddc6a87a-1773-4edb-8aee-fcb66d54297b	51814651-ac28-43ee-8201-d7fc9f77ea74	b8d499ec-541b-4798-b1e4-ddc98812df1a	76ec2a26-9ef9-4b19-a1f9-5c79890ecef1	USD	CREDIT	12814	POSTED	2026-12-27 18:06:33.757498+00	3	2026-12-27 18:06:33.74624+00
b8228838-1039-44a6-b89b-3f83107d85e1	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	DEBIT	10238	POSTED	2026-12-27 18:06:34.637219+00	5	2026-12-27 18:06:34.621257+00
b37282a3-f9fa-4596-8fef-1987c21fb6e6	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	b8d499ec-541b-4798-b1e4-ddc98812df1a	cfcdd58a-525e-431c-841d-27e6c74e4606	USD	CREDIT	10238	POSTED	2026-12-27 18:06:34.637219+00	2	2026-12-27 18:06:34.621257+00
8a5205dd-65be-489f-8713-8ba123fa634a	55ca2424-86cb-4c01-88b3-d64dfb7d8884	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	CREDIT	12814	POSTED	2026-12-27 18:06:34.792724+00	6	2026-12-27 18:06:34.785292+00
a415db90-990a-4105-b83d-56141b9aeca8	55ca2424-86cb-4c01-88b3-d64dfb7d8884	b8d499ec-541b-4798-b1e4-ddc98812df1a	76ec2a26-9ef9-4b19-a1f9-5c79890ecef1	USD	DEBIT	12814	POSTED	2026-12-27 18:06:34.792724+00	4	2026-12-27 18:06:34.785292+00
6bf52f02-4503-495a-8b21-7eb1de649b0c	252253f2-0ad6-4ce3-a5fc-05cdee8bc50f	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	CREDIT	700	POSTED	2026-12-27 18:06:34.810861+00	7	2026-12-27 18:06:34.785292+00
b999a42c-6be6-4662-8204-80502e8c8d1a	252253f2-0ad6-4ce3-a5fc-05cdee8bc50f	b8d499ec-541b-4798-b1e4-ddc98812df1a	30b0feba-fd40-4e4b-bdf4-3a95b8f58355	USD	DEBIT	700	POSTED	2026-12-27 18:06:34.810861+00	1	2026-12-27 18:06:34.785292+00
f4457391-c182-4814-9990-2e4080e4faf3	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	b8d499ec-541b-4798-b1e4-ddc98812df1a	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	DEBIT	1	POSTED	2026-12-27 18:06:34.99182+00	8	2026-12-27 18:06:34.984361+00
84dc1f5b-c5fc-4235-9904-10bc924b4322	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	b8d499ec-541b-4798-b1e4-ddc98812df1a	72ba73c2-8403-4c9d-835a-261af76bb88d	USD	CREDIT	1	POSTED	2026-12-27 18:06:34.99182+00	2	2026-12-27 18:06:34.984361+00
\.


--
-- Data for Name: flyway_schema_history; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.flyway_schema_history (installed_rank, version, description, type, script, checksum, installed_by, installed_on, execution_time, success) FROM stdin;
1	1	baseline	SQL	V1__baseline.sql	-1581842047	ledgerline_owner	2026-12-27 13:06:19.210714	14	t
2	2	currencies	SQL	V2__currencies.sql	888328164	ledgerline_owner	2026-12-27 13:06:19.26561	23	t
3	3	ledger core schema	SQL	V3__ledger_core_schema.sql	1729117137	ledgerline_owner	2026-12-27 13:06:19.31301	43	t
4	4	ledger invariant triggers	SQL	V4__ledger_invariant_triggers.sql	523109897	ledgerline_owner	2026-12-27 13:06:19.380938	23	t
5	5	balance update column privileges	SQL	V5__balance_update_column_privileges.sql	-1528840867	ledgerline_owner	2026-12-27 13:06:19.425206	6	t
6	6	api keys and transaction attribution	SQL	V6__api_keys_and_transaction_attribution.sql	1423383258	ledgerline_owner	2026-12-27 13:06:19.445688	18	t
7	7	idempotency keys	SQL	V7__idempotency_keys.sql	192880773	ledgerline_owner	2026-12-27 13:06:19.480751	22	t
8	8	verification runs	SQL	V8__verification_runs.sql	2121290022	ledgerline_owner	2026-12-27 13:06:19.518889	11	t
9	9	transaction kinds reversals adjustments	SQL	V9__transaction_kinds_reversals_adjustments.sql	1528941142	ledgerline_owner	2026-12-27 13:06:19.543333	18	t
10	10	accounting periods	SQL	V10__accounting_periods.sql	2096136917	ledgerline_owner	2026-12-27 13:06:19.578326	70	t
11	11	holds	SQL	V11__holds.sql	1907377833	ledgerline_owner	2026-12-27 13:06:19.666858	47	t
12	12	idempotency operations	SQL	V12__idempotency_operations.sql	-1157217646	ledgerline_owner	2026-12-27 13:06:19.740527	13	t
13	13	hold capture limit	SQL	V13__hold_capture_limit.sql	552262677	ledgerline_owner	2026-12-27 13:06:19.769616	4	t
14	14	fx conversions	SQL	V14__fx_conversions.sql	1942469188	ledgerline_owner	2026-12-27 13:06:19.787201	33	t
15	15	payments	SQL	V15__payments.sql	67285933	ledgerline_owner	2026-12-27 13:06:19.83871	86	t
16	16	balance rebuilds	SQL	V16__balance_rebuilds.sql	-1687422275	ledgerline_owner	2026-12-27 13:06:19.952664	13	t
17	17	authorization fencing	SQL	V17__authorization_fencing.sql	286928514	ledgerline_owner	2026-12-27 13:06:19.979639	16	t
18	18	payment refunds	SQL	V18__payment_refunds.sql	-1092913406	ledgerline_owner	2026-12-27 13:06:20.009515	50	t
19	19	processor callbacks	SQL	V19__processor_callbacks.sql	-1852154898	ledgerline_owner	2026-12-27 13:06:20.080757	22	t
20	20	authorization expiry	SQL	V20__authorization_expiry.sql	-1016324883	ledgerline_owner	2026-12-27 13:06:20.1157	27	t
21	21	processor integrations	SQL	V21__processor_integrations.sql	1628882992	ledgerline_owner	2026-12-27 13:06:20.158579	29	t
22	22	transactional outbox	SQL	V22__transactional_outbox.sql	1325958976	ledgerline_owner	2026-12-27 13:06:20.202051	28	t
23	23	event consumers	SQL	V23__event_consumers.sql	-848130060	ledgerline_owner	2026-12-27 13:06:20.243063	49	t
24	24	merchant webhooks	SQL	V24__merchant_webhooks.sql	-1999924359	ledgerline_owner	2026-12-27 13:06:20.307824	64	t
25	25	webhook attempt cap	SQL	V25__webhook_attempt_cap.sql	-140314948	ledgerline_owner	2026-12-27 13:06:20.40311	12	t
26	26	settlement	SQL	V26__settlement.sql	383661700	ledgerline_owner	2026-12-27 13:06:20.426169	86	t
27	27	merchant payouts	SQL	V27__merchant_payouts.sql	-293533510	ledgerline_owner	2026-12-27 13:06:20.533692	93	t
28	28	payout destination status	SQL	V28__payout_destination_status.sql	-334419274	ledgerline_owner	2026-12-27 13:06:20.647633	9	t
29	29	payout integrity incidents	SQL	V29__payout_integrity_incidents.sql	-1529588337	ledgerline_owner	2026-12-27 13:06:20.667201	9	t
30	30	module read views	SQL	V30__module_read_views.sql	-306303557	ledgerline_owner	2026-12-27 13:06:20.687833	18	t
31	31	reconciliation	SQL	V31__reconciliation.sql	-1890208807	ledgerline_owner	2026-12-27 13:06:20.717464	121	t
32	32	reconciliation rule set version	SQL	V32__reconciliation_rule_set_version.sql	258948709	ledgerline_owner	2026-12-27 13:06:20.865915	26	t
33	33	reconciliation match candidates	SQL	V33__reconciliation_match_candidates.sql	-531893060	ledgerline_owner	2026-12-27 13:06:20.903532	18	t
34	34	maker checker approvals	SQL	V34__maker_checker_approvals.sql	-1610221383	ledgerline_owner	2026-12-27 13:06:20.933264	69	t
\.


--
-- Data for Name: fx_conversions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency, target_currency, source_amount_minor, target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference, created_by_api_key_id, created_at) FROM stdin;
f467c086-74c4-4758-9236-32a928f74c68	b8d499ec-541b-4798-b1e4-ddc98812df1a	f640ef84-218b-4f6d-b755-da5290d0f3c2	d650a269-df85-44a9-9696-9603c1c36c67	09674b4f-227b-4bf0-8a17-b2fc1a3c0d25	USD	EUR	1000	1084	1.0845	1084.5000	HALF_EVEN	0.5000	treasury-desk	quote-upgrade	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:29.770699+00
\.


--
-- Data for Name: holds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id, currency, authorized_amount_minor, state, captured_amount_minor, capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id, created_at, closed_at, managed_by) FROM stdin;
785ef51d-2bed-428d-b4ed-ce826b0afa30	b8d499ec-541b-4798-b1e4-ddc98812df1a	174f283b-a5c3-4713-9ac2-68266ee838da	d650a269-df85-44a9-9696-9603c1c36c67	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	1200	CAPTURED	900	7e749959-a4a8-4150-b5dd-ad718fcb6c05	2026-12-28 18:06:29.234363+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:29.260353+00	2026-12-27 18:06:29.335472+00	\N
dbe1ccd6-64cb-4e46-92fb-ebec1d669a87	b8d499ec-541b-4798-b1e4-ddc98812df1a	87cb2484-7659-4e37-9909-b298191f96b0	d650a269-df85-44a9-9696-9603c1c36c67	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	700	RELEASED	\N	\N	2026-12-28 18:06:29.404493+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:29.421436+00	2026-12-27 18:06:29.476465+00	\N
2b535c63-5537-4fc5-b32d-58ef4104d20a	b8d499ec-541b-4798-b1e4-ddc98812df1a	f55ab203-13b4-4e40-b06a-6c4895b428b5	d650a269-df85-44a9-9696-9603c1c36c67	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	300	AUTHORIZED	\N	\N	2026-12-28 18:06:29.494469+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	2026-12-27 18:06:29.510094+00	\N	\N
fec6f3e1-b6ec-41d8-8269-44c65bc95167	b8d499ec-541b-4798-b1e4-ddc98812df1a	4c28770c-56c4-41f8-a8c7-f0362843c248	d650a269-df85-44a9-9696-9603c1c36c67	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	4000	CAPTURED	4000	17ab38ab-2912-4992-a872-1b128b451834	2027-01-03 18:06:31.214291+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.201859+00	2026-12-27 18:06:31.242816+00	PAYMENTS
3ffc2beb-137f-4ccd-a029-bdaefbc4ca2b	b8d499ec-541b-4798-b1e4-ddc98812df1a	ffb7dcce-7431-4df7-bda1-d2dfbc147ea6	d650a269-df85-44a9-9696-9603c1c36c67	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	800	AUTHORIZED	\N	\N	2027-01-03 18:06:31.426272+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	2026-12-27 18:06:31.416008+00	\N	PAYMENTS
74d882f3-7dd6-4c4b-8b5a-cebbcce15ec4	b8d499ec-541b-4798-b1e4-ddc98812df1a	38e4516d-d63d-4de8-8cfc-ff6db7b27e71	d650a269-df85-44a9-9696-9603c1c36c67	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	600	RELEASED	\N	\N	2027-01-03 18:06:31.492927+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.480656+00	2026-12-27 18:06:31.549145+00	PAYMENTS
\.


--
-- Data for Name: idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id, request_fingerprint, transaction_id, response_status, response_body, created_at, completed_at, operation, resource_type, resource_id, response_location) FROM stdin;
eaf5a179-d889-42e5-a0cb-2012ca071fd8	7c7a2e17-1431-4b45-97be-4b049ef04774	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x327666b7f3c37305bef1cfc11c3a8745cea00350c672f363f13e5d8821a72c33	aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	201	{"id":"aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T18:06:28.885858Z","createdAt":"2026-12-27T18:06:28.870902Z","bookingSeq":1,"createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8","accountId":"2a3487ea-d37c-4424-a238-9e26c7b66c54","direction":"DEBIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T18:06:28.885858Z"},{"transactionId":"aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8","accountId":"d650a269-df85-44a9-9696-9603c1c36c67","direction":"CREDIT","amount":{"amount":"500.00","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T18:06:28.885858Z"}]}	2026-12-27 18:06:28.870902+00	2026-12-27 18:06:28.870902+00	POST_TRANSACTION	TRANSACTION	aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	/v1/transactions/aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8
eaf5a179-d889-42e5-a0cb-2012ca071fd8	f53576fa-76b1-42b2-8167-b8283d085fd1	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\xfe33667724d78808d4c6a0ff73e899769201d738f9f671d4f25ef4505e63a286	8145e6e5-75a7-4452-8755-02b5d43ca912	201	{"id":"8145e6e5-75a7-4452-8755-02b5d43ca912","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T18:06:29.077526Z","createdAt":"2026-12-27T18:06:29.071513Z","bookingSeq":2,"createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"8145e6e5-75a7-4452-8755-02b5d43ca912","accountId":"2a3487ea-d37c-4424-a238-9e26c7b66c54","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-27T18:06:29.077526Z"},{"transactionId":"8145e6e5-75a7-4452-8755-02b5d43ca912","accountId":"d650a269-df85-44a9-9696-9603c1c36c67","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":2,"effectiveAt":"2026-12-27T18:06:29.077526Z"}]}	2026-12-27 18:06:29.071513+00	2026-12-27 18:06:29.071513+00	POST_TRANSACTION	TRANSACTION	8145e6e5-75a7-4452-8755-02b5d43ca912	/v1/transactions/8145e6e5-75a7-4452-8755-02b5d43ca912
eaf5a179-d889-42e5-a0cb-2012ca071fd8	a74fbcef-9298-456e-ba2c-c07b08e60fe3	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\xeaf408e131d5d0772ab3279edb3237826bf663125fda90a5b2b463851ae1dd55	00861da5-6f0e-4415-8b4e-717793cef991	201	{"id":"00861da5-6f0e-4415-8b4e-717793cef991","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","status":"POSTED","kind":"REVERSAL","description":"Reversal of 8145e6e5-75a7-4452-8755-02b5d43ca912","externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T18:06:29.142495Z","createdAt":"2026-12-27T18:06:29.130930Z","bookingSeq":3,"createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","reversesTransactionId":"8145e6e5-75a7-4452-8755-02b5d43ca912","adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"00861da5-6f0e-4415-8b4e-717793cef991","accountId":"2a3487ea-d37c-4424-a238-9e26c7b66c54","direction":"CREDIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-27T18:06:29.142495Z"},{"transactionId":"00861da5-6f0e-4415-8b4e-717793cef991","accountId":"d650a269-df85-44a9-9696-9603c1c36c67","direction":"DEBIT","amount":{"amount":"40.00","currency":"USD"},"status":"POSTED","accountVersion":3,"effectiveAt":"2026-12-27T18:06:29.142495Z"}]}	2026-12-27 18:06:29.13093+00	2026-12-27 18:06:29.13093+00	REVERSE_TRANSACTION	TRANSACTION	00861da5-6f0e-4415-8b4e-717793cef991	/v1/transactions/00861da5-6f0e-4415-8b4e-717793cef991
eaf5a179-d889-42e5-a0cb-2012ca071fd8	99d0804c-7ef0-4cd0-8cad-fb058c7bdf70	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\xd0c9900917c0bb7269f5ec249eb2dd3d99355a5a48ee6affc9d99e8d00a88c17	7c2de829-90cd-478e-8d51-5652ae0fe34a	201	{"id":"7c2de829-90cd-478e-8d51-5652ae0fe34a","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","status":"POSTED","kind":"ADJUSTMENT","description":null,"externalReference":null,"metadata":null,"effectiveAt":"2026-12-27T18:06:29.206704Z","createdAt":"2026-12-27T18:06:29.196946Z","bookingSeq":4,"createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","reversesTransactionId":null,"adjustsTransactionId":"8145e6e5-75a7-4452-8755-02b5d43ca912","reason":"bank fee correction","entries":[{"transactionId":"7c2de829-90cd-478e-8d51-5652ae0fe34a","accountId":"72ba73c2-8403-4c9d-835a-261af76bb88d","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T18:06:29.206704Z"},{"transactionId":"7c2de829-90cd-478e-8d51-5652ae0fe34a","accountId":"fa1eddaf-fd6e-4040-81bd-e835c0269156","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"},"status":"POSTED","accountVersion":1,"effectiveAt":"2026-12-27T18:06:29.206704Z"}]}	2026-12-27 18:06:29.196946+00	2026-12-27 18:06:29.196946+00	POST_TRANSACTION	TRANSACTION	7c2de829-90cd-478e-8d51-5652ae0fe34a	/v1/transactions/7c2de829-90cd-478e-8d51-5652ae0fe34a
eaf5a179-d889-42e5-a0cb-2012ca071fd8	316703cf-58eb-4424-8226-040dfe3c25ce	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\xe3e6ed79157b5a7062e8438d2c5c86151d7dfbce4c70c690e8550f2db1ae5607	174f283b-a5c3-4713-9ac2-68266ee838da	201	{"id":"785ef51d-2bed-428d-b4ed-ce826b0afa30","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","state":"AUTHORIZED","sourceAccountId":"d650a269-df85-44a9-9696-9603c1c36c67","destinationAccountId":"ca8d0609-9a2e-463f-84c8-5b49a2879314","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"174f283b-a5c3-4713-9ac2-68266ee838da","captureTransactionId":null,"expiresAt":"2026-12-28T18:06:29.234363Z","createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","closedBy":null,"createdAt":"2026-12-27T18:06:29.260353Z","closedAt":null}	2026-12-27 18:06:29.260353+00	2026-12-27 18:06:29.260353+00	AUTHORIZE_HOLD	HOLD	785ef51d-2bed-428d-b4ed-ce826b0afa30	/v1/holds/785ef51d-2bed-428d-b4ed-ce826b0afa30
eaf5a179-d889-42e5-a0cb-2012ca071fd8	5b94a0be-8f99-4b4d-9761-2abda71a2320	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x16c7be5ff45bda1b1895de324e41478cda12ec4e926636141a59fce03e66245f	7e749959-a4a8-4150-b5dd-ad718fcb6c05	200	{"id":"785ef51d-2bed-428d-b4ed-ce826b0afa30","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","state":"CAPTURED","sourceAccountId":"d650a269-df85-44a9-9696-9603c1c36c67","destinationAccountId":"ca8d0609-9a2e-463f-84c8-5b49a2879314","authorizedAmount":{"amount":"12.00","currency":"USD"},"capturedAmount":{"amount":"9.00","currency":"USD"},"authorizationTransactionId":"174f283b-a5c3-4713-9ac2-68266ee838da","captureTransactionId":"7e749959-a4a8-4150-b5dd-ad718fcb6c05","expiresAt":"2026-12-28T18:06:29.234363Z","createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","closedBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","createdAt":"2026-12-27T18:06:29.260353Z","closedAt":"2026-12-27T18:06:29.335472Z"}	2026-12-27 18:06:29.335472+00	2026-12-27 18:06:29.335472+00	CAPTURE_HOLD	HOLD	785ef51d-2bed-428d-b4ed-ce826b0afa30	/v1/holds/785ef51d-2bed-428d-b4ed-ce826b0afa30
eaf5a179-d889-42e5-a0cb-2012ca071fd8	ada583c0-67e0-4f53-a1bf-d1cc18a9792e	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\xda4afbdddfff243f33d916665e31de2819a5f846099f3b56c2b70a9222200d82	87cb2484-7659-4e37-9909-b298191f96b0	201	{"id":"dbe1ccd6-64cb-4e46-92fb-ebec1d669a87","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","state":"AUTHORIZED","sourceAccountId":"d650a269-df85-44a9-9696-9603c1c36c67","destinationAccountId":"ca8d0609-9a2e-463f-84c8-5b49a2879314","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"87cb2484-7659-4e37-9909-b298191f96b0","captureTransactionId":null,"expiresAt":"2026-12-28T18:06:29.404493Z","createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","closedBy":null,"createdAt":"2026-12-27T18:06:29.421436Z","closedAt":null}	2026-12-27 18:06:29.421436+00	2026-12-27 18:06:29.421436+00	AUTHORIZE_HOLD	HOLD	dbe1ccd6-64cb-4e46-92fb-ebec1d669a87	/v1/holds/dbe1ccd6-64cb-4e46-92fb-ebec1d669a87
eaf5a179-d889-42e5-a0cb-2012ca071fd8	34a0b9d6-d541-4ad6-99d6-66e006522778	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x3f54c725939b24d7e71b082c28297b7fd9c20d7eab6469ecd23853669e2965c1	\N	200	{"id":"dbe1ccd6-64cb-4e46-92fb-ebec1d669a87","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","state":"RELEASED","sourceAccountId":"d650a269-df85-44a9-9696-9603c1c36c67","destinationAccountId":"ca8d0609-9a2e-463f-84c8-5b49a2879314","authorizedAmount":{"amount":"7.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"87cb2484-7659-4e37-9909-b298191f96b0","captureTransactionId":null,"expiresAt":"2026-12-28T18:06:29.404493Z","createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","closedBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","createdAt":"2026-12-27T18:06:29.421436Z","closedAt":"2026-12-27T18:06:29.476465Z"}	2026-12-27 18:06:29.476465+00	2026-12-27 18:06:29.476465+00	RELEASE_HOLD	HOLD	dbe1ccd6-64cb-4e46-92fb-ebec1d669a87	/v1/holds/dbe1ccd6-64cb-4e46-92fb-ebec1d669a87
eaf5a179-d889-42e5-a0cb-2012ca071fd8	93bc1661-5fc1-45b6-99b0-562c69ffea3c	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x555c04174e71bf9557f6a30445dbb56f5181f19e562e63e574097d2911f7c36e	f55ab203-13b4-4e40-b06a-6c4895b428b5	201	{"id":"2b535c63-5537-4fc5-b32d-58ef4104d20a","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","state":"AUTHORIZED","sourceAccountId":"d650a269-df85-44a9-9696-9603c1c36c67","destinationAccountId":"ca8d0609-9a2e-463f-84c8-5b49a2879314","authorizedAmount":{"amount":"3.00","currency":"USD"},"capturedAmount":null,"authorizationTransactionId":"f55ab203-13b4-4e40-b06a-6c4895b428b5","captureTransactionId":null,"expiresAt":"2026-12-28T18:06:29.494469Z","createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","closedBy":null,"createdAt":"2026-12-27T18:06:29.510094Z","closedAt":null}	2026-12-27 18:06:29.510094+00	2026-12-27 18:06:29.510094+00	AUTHORIZE_HOLD	HOLD	2b535c63-5537-4fc5-b32d-58ef4104d20a	/v1/holds/2b535c63-5537-4fc5-b32d-58ef4104d20a
eaf5a179-d889-42e5-a0cb-2012ca071fd8	113e7a1b-0a2b-485c-a997-d9657ce3f858	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x8a92bdddbf4beca58324b812334a98f0b3146dedbdb850af229730205129cf8b	773bf949-fe7d-4a4d-bdab-83b562e82a58	201	{"id":"773bf949-fe7d-4a4d-bdab-83b562e82a58","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","status":"POSTED","kind":"STANDARD","description":"transfer","externalReference":null,"metadata":null,"effectiveAt":"2026-11-11T00:00:00Z","createdAt":"2026-12-27T18:06:29.587296Z","bookingSeq":9,"createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","reversesTransactionId":null,"adjustsTransactionId":null,"reason":null,"entries":[{"transactionId":"773bf949-fe7d-4a4d-bdab-83b562e82a58","accountId":"2a3487ea-d37c-4424-a238-9e26c7b66c54","direction":"DEBIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":4,"effectiveAt":"2026-11-11T00:00:00Z"},{"transactionId":"773bf949-fe7d-4a4d-bdab-83b562e82a58","accountId":"d650a269-df85-44a9-9696-9603c1c36c67","direction":"CREDIT","amount":{"amount":"25.00","currency":"USD"},"status":"POSTED","accountVersion":10,"effectiveAt":"2026-11-11T00:00:00Z"}]}	2026-12-27 18:06:29.587296+00	2026-12-27 18:06:29.587296+00	POST_TRANSACTION	TRANSACTION	773bf949-fe7d-4a4d-bdab-83b562e82a58	/v1/transactions/773bf949-fe7d-4a4d-bdab-83b562e82a58
eaf5a179-d889-42e5-a0cb-2012ca071fd8	3bb966b7-d3a6-4325-9073-e53ce8425dc9	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x1eba1de79e086be1d87ff2f1f80614480b6a8f301aa6319acc1f3c8193e6aa85	f640ef84-218b-4f6d-b755-da5290d0f3c2	201	{"id":"f467c086-74c4-4758-9236-32a928f74c68","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","transactionId":"f640ef84-218b-4f6d-b755-da5290d0f3c2","sourceAccountId":"d650a269-df85-44a9-9696-9603c1c36c67","targetAccountId":"09674b4f-227b-4bf0-8a17-b2fc1a3c0d25","sourceAmount":{"amount":"10.00","currency":"USD"},"targetAmount":{"amount":"10.84","currency":"EUR"},"rate":"1.0845","unroundedTargetMinor":"1084.5","roundingMode":"HALF_EVEN","residualMinor":"0.5","rateSource":"treasury-desk","quoteReference":"quote-upgrade","createdBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","createdAt":"2026-12-27T18:06:29.770699Z"}	2026-12-27 18:06:29.770699+00	2026-12-27 18:06:29.770699+00	CONVERT_FX	FX_CONVERSION	f467c086-74c4-4758-9236-32a928f74c68	/v1/fx-conversions/f467c086-74c4-4758-9236-32a928f74c68
eaf5a179-d889-42e5-a0cb-2012ca071fd8	66dbd386-c4e8-42cc-b812-7e89288ded72	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x7fe9564a230f07bbee11dfe89a1cdc16fe5603c606023eb81fc26f66b4b5b11a	\N	201	{"id":"7c5d7460-92dd-4e71-8165-642468a32b8f","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","action":"MANUAL_MATCH","status":"PROPOSED","reason":"deposit identified","breakId":"56643cda-b1a1-4e82-849a-89b58f90cd66","candidateId":"73ab37dd-ee77-49c0-9b51-a244b48532c8","ruleSetVersion":"recon-2","adjustment":null,"manualMatch":{"candidateId":"73ab37dd-ee77-49c0-9b51-a244b48532c8","candidateRank":1,"pass":"COMPOSITE","subjectType":"SETTLEMENT_BATCH","subjectIds":["66b8ace1-ef44-4c1b-9392-53694bed5636"],"amount":{"amount":"102.38","currency":"USD"}},"requestedBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","expiresAt":"2026-12-30T18:06:34.567638Z","decidedBy":null,"decidedAt":null,"decisionNote":null,"executedTransactionId":null,"executedMatchId":null,"executedAt":null,"createdAt":"2026-12-27T18:06:34.567638Z"}	2026-12-27 18:06:34.564987+00	2026-12-27 18:06:34.564987+00	PROPOSE_APPROVAL	APPROVAL_REQUEST	7c5d7460-92dd-4e71-8165-642468a32b8f	/v1/approval-requests/7c5d7460-92dd-4e71-8165-642468a32b8f
3523cfa9-3082-4ee7-8687-a519731b38ab	d1749755-b41d-404b-9ebd-2e8dda573893	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x90943581b07260ad057c778ca35cc8ae1d4532d6100fdf7a5a7aad32671528a2	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	200	{"id":"7c5d7460-92dd-4e71-8165-642468a32b8f","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","action":"MANUAL_MATCH","status":"EXECUTED","reason":"deposit identified","breakId":"56643cda-b1a1-4e82-849a-89b58f90cd66","candidateId":"73ab37dd-ee77-49c0-9b51-a244b48532c8","ruleSetVersion":"recon-2","adjustment":null,"manualMatch":{"candidateId":"73ab37dd-ee77-49c0-9b51-a244b48532c8","candidateRank":1,"pass":"COMPOSITE","subjectType":"SETTLEMENT_BATCH","subjectIds":["66b8ace1-ef44-4c1b-9392-53694bed5636"],"amount":{"amount":"102.38","currency":"USD"}},"requestedBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","expiresAt":"2026-12-30T18:06:34.567638Z","decidedBy":"3523cfa9-3082-4ee7-8687-a519731b38ab","decidedAt":"2026-12-27T18:06:34.624404Z","decisionNote":"matches the batch","executedTransactionId":"d5cafcb0-21b1-4c38-90e2-1debcf49a4b8","executedMatchId":"c6640be8-5352-4813-a02d-0867335b473e","executedAt":"2026-12-27T18:06:34.624404Z","createdAt":"2026-12-27T18:06:34.567638Z"}	2026-12-27 18:06:34.621257+00	2026-12-27 18:06:34.621257+00	DECIDE_APPROVAL	APPROVAL_REQUEST	7c5d7460-92dd-4e71-8165-642468a32b8f	/v1/approval-requests/7c5d7460-92dd-4e71-8165-642468a32b8f
eaf5a179-d889-42e5-a0cb-2012ca071fd8	fcda2f6c-a5b7-4e54-90d1-d2578c80ba6e	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x6cf3a38b9c663488523519ea89dd70d14aac8d0650a72fddb608ec8463ebd660	\N	201	{"id":"73701424-0b03-4d4d-a351-e5c999bae6bc","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","action":"ADJUSTMENT","status":"PROPOSED","reason":"pending bank correction","breakId":null,"candidateId":null,"ruleSetVersion":null,"adjustment":{"description":"pending bank correction","effectiveAt":null,"externalReference":null,"adjustsTransactionId":null,"entries":[{"accountId":"2a3487ea-d37c-4424-a238-9e26c7b66c54","direction":"DEBIT","amount":{"amount":"0.02","currency":"USD"}},{"accountId":"72ba73c2-8403-4c9d-835a-261af76bb88d","direction":"CREDIT","amount":{"amount":"0.02","currency":"USD"}}]},"manualMatch":null,"requestedBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","expiresAt":"2026-12-30T18:06:35.065134Z","decidedBy":null,"decidedAt":null,"decisionNote":null,"executedTransactionId":null,"executedMatchId":null,"executedAt":null,"createdAt":"2026-12-27T18:06:35.065134Z"}	2026-12-27 18:06:35.062963+00	2026-12-27 18:06:35.062963+00	PROPOSE_APPROVAL	APPROVAL_REQUEST	73701424-0b03-4d4d-a351-e5c999bae6bc	/v1/approval-requests/73701424-0b03-4d4d-a351-e5c999bae6bc
eaf5a179-d889-42e5-a0cb-2012ca071fd8	51811d17-fb23-4be1-9576-1fc4c8ef50f7	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\x781f16d86d4e991bfcb462a1fb3a4a55d9af04bf34547547838c3d0436d45aa9	\N	201	{"id":"009dcadb-d0ca-44c7-8d59-e149684e7495","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","action":"WRITE_OFF","status":"PROPOSED","reason":"unidentified bank credit","breakId":"2e7d82c6-322c-4c56-ab6b-181e9110768b","candidateId":null,"ruleSetVersion":null,"adjustment":{"description":"unidentified bank credit","effectiveAt":null,"externalReference":null,"adjustsTransactionId":"d5cafcb0-21b1-4c38-90e2-1debcf49a4b8","entries":[{"accountId":"2a3487ea-d37c-4424-a238-9e26c7b66c54","direction":"DEBIT","amount":{"amount":"0.01","currency":"USD"}},{"accountId":"72ba73c2-8403-4c9d-835a-261af76bb88d","direction":"CREDIT","amount":{"amount":"0.01","currency":"USD"}}]},"manualMatch":null,"requestedBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","expiresAt":"2026-12-30T18:06:34.949055Z","decidedBy":null,"decidedAt":null,"decisionNote":null,"executedTransactionId":null,"executedMatchId":null,"executedAt":null,"createdAt":"2026-12-27T18:06:34.949055Z"}	2026-12-27 18:06:34.947034+00	2026-12-27 18:06:34.947034+00	PROPOSE_APPROVAL	APPROVAL_REQUEST	009dcadb-d0ca-44c7-8d59-e149684e7495	/v1/approval-requests/009dcadb-d0ca-44c7-8d59-e149684e7495
b9c09416-b610-4eb5-a90d-dceec671f592	0549b9a1-ec57-40d7-957b-df0e2494ef46	b8d499ec-541b-4798-b1e4-ddc98812df1a	\\xf6f17f4105f07b967b8f93ed19fc1ca38e118aca9f3a7802b40d8c4c8d40032f	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	200	{"id":"009dcadb-d0ca-44c7-8d59-e149684e7495","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","action":"WRITE_OFF","status":"EXECUTED","reason":"unidentified bank credit","breakId":"2e7d82c6-322c-4c56-ab6b-181e9110768b","candidateId":null,"ruleSetVersion":null,"adjustment":{"description":"unidentified bank credit","effectiveAt":null,"externalReference":null,"adjustsTransactionId":"d5cafcb0-21b1-4c38-90e2-1debcf49a4b8","entries":[{"accountId":"2a3487ea-d37c-4424-a238-9e26c7b66c54","direction":"DEBIT","amount":{"amount":"0.01","currency":"USD"}},{"accountId":"72ba73c2-8403-4c9d-835a-261af76bb88d","direction":"CREDIT","amount":{"amount":"0.01","currency":"USD"}}]},"manualMatch":null,"requestedBy":"eaf5a179-d889-42e5-a0cb-2012ca071fd8","expiresAt":"2026-12-30T18:06:34.949055Z","decidedBy":"b9c09416-b610-4eb5-a90d-dceec671f592","decidedAt":"2026-12-27T18:06:34.986823Z","decisionNote":"credit accepted","executedTransactionId":"1b92b73d-0fee-4c55-bd1b-3484c75f2aff","executedMatchId":null,"executedAt":"2026-12-27T18:06:34.986823Z","createdAt":"2026-12-27T18:06:34.949055Z"}	2026-12-27 18:06:34.984361+00	2026-12-27 18:06:34.984361+00	DECIDE_APPROVAL	APPROVAL_REQUEST	009dcadb-d0ca-44c7-8d59-e149684e7495	/v1/approval-requests/009dcadb-d0ca-44c7-8d59-e149684e7495
\.


--
-- Data for Name: inbound_files; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.inbound_files (id, kind, source, ledger_id, currency, business_date, format_version, sha256, file_name, size_bytes, content, line_count, total_minor, reference, payout_file_id, opening_balance_minor, closing_balance_minor, status, reject_reason, reject_detail, received_at, received_by_api_key_id, parsed_at, reconciled_at, rejected_at) FROM stdin;
5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	SETTLEMENT_REPORT	SIM-A	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	2026-12-28	1	a1a071ba7d37cdf9ca0e642651a43b6e3e3960f78c9fadb3a45aac113004b24c	settlement_report.csv	1365	\\x482c312c323032362d31322d32382c5553442c53494d2d5553442d32303236313232380a7265636f72645f747970652c736574746c656d656e745f646174652c62617463685f7265666572656e63652c70726f636573736f725f7265666572656e63652c6d65726368616e745f7265666572656e63652c617574686f72697a6174696f6e5f7265666572656e63652c6f7065726174696f6e2c67726f73735f6d696e6f722c6665655f6d696e6f722c6e65745f6d696e6f722c63757272656e63792c63617074757265645f61740a442c323032362d31322d32382c53494d2d5553442d32303236313232382c6361705f325f33303633393736333439333534653437306232333737316338643730363662642c7061795f32653031633035612d613262312d343764392d613037662d3262316363393331393062305f636170747572655f312c617574685f325f36643636613032663336633932653837613132366466323236363362366433362c434150545552452c31303030302c3136302c393834302c5553442c323032362d31322d32375431383a30363a33302e3130343038395a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c7265665f325f61623835616464336662343936633263356166326564613533636638333462372c7061795f32653031633035612d613262312d343764392d613037662d3262316363393331393062305f726566756e645f30336337396564382d623362372d346365312d616266322d6337623835383137656161355f312c617574685f325f36643636613032663336633932653837613132366466323236363362366433362c524546554e442c2d333030302c302c2d333030302c5553442c323032362d31322d32375431383a30363a33302e3334363330355a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c6361705f325f36376563633534323061666364636563383830353530616262383266313635612c7061795f39383335346566372d653062362d343734322d613362652d6537393363616333653038395f636170747572655f312c617574685f325f32313638333832613835323664643862613863343263396165383533363162382c434150545552452c323030302c34302c313936302c5553442c323032362d31322d32375431383a30363a33302e3534313338365a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c7265665f325f66653037623063376337356563316665353861613634316439646335373363302c7061795f39383335346566372d653062362d343734322d613362652d6537393363616333653038395f726566756e645f37333236613430622d643961382d343365662d616261392d3264353261313537346463395f312c617574685f325f32313638333832613835323664643862613863343263396165383533363162382c524546554e442c2d323030302c302c2d323030302c5553442c323032362d31322d32375431383a30363a33302e3635313439375a0a442c323032362d31322d32382c53494d2d5553442d32303236313232382c6361705f325f38656337343034393134383162316531343335363265386662653634373865352c7061795f39653331613838392d623634302d346263632d393765352d6366623631386664656638645f636170747572655f312c617574685f325f35323039666661393462366536643031656239386261323430356139633463652c434150545552452c333537372c36322c333531352c5553442c323032362d31322d32375431383a30363a33302e3832363830305a0a542c352c31303537372c3236322c31303331350a	5	10315	SIM-USD-20261228	\N	\N	\N	RECONCILED	\N	\N	2026-12-27 18:06:33.900064+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.95031+00	2026-12-27 18:06:34.042839+00	\N
287b5666-59ba-42f2-9773-8b6985c51f31	PAYOUT_STATUS	SIMBANK	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	2026-12-29	LLPAYOUTSTATUS-1	52ad357ad907270fff32c469b5b7d6b9920dc63c0f5b83d5288394e3d2060304	payout_status.csv	270	\\x482c4c4c5041594f55545354415455532d312c33363664343966642d353832632d333761612d623436642d6262346631613737316662632c323032362d31322d32392c5553442c42414e4b5245462d464958545552450a7265636f72645f747970652c7061796f75745f69642c7374617475732c616d6f756e742c72657475726e5f726561736f6e0a442c64396530313135612d326566382d343936352d393738662d3766643166383033663136302c504149442c3132382e31342c0a542c312c3132382e31342c302e30302c373665393364323266666136383464646262373535643234663531306135656134376165313837633166373439633730663937373661363834626634373337300a	1	12814	BANKREF-FIXTURE	366d49fd-582c-37aa-b46d-bb4f1a771fbc	\N	\N	RECONCILED	\N	\N	2026-12-27 18:06:34.157237+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:34.186162+00	2026-12-27 18:06:34.2247+00	\N
f9d4e081-03a3-4c83-9dfb-9ea117385576	BANK_STATEMENT	SIMBANK	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	2026-12-27	camt.053.001.08	be036c960f56e54c1adb6a1032123f908f3e39e2d2d79dde28921db15ebb8a06	bank_statement.csv	2328	\\x3c3f786d6c2076657273696f6e3d22312e302220656e636f64696e673d225554462d38223f3e0a3c446f63756d656e7420786d6c6e733d2275726e3a69736f3a7374643a69736f3a32303032323a746563683a7873643a63616d742e3035332e3030312e3038223e0a20203c426b546f4373746d7253746d743e0a202020203c4772704864723e0a2020202020203c4d736749643e4d53472d4143432d312d32303236313232373c2f4d736749643e0a2020202020203c4372654474546d3e323032362d31322d32375432333a35393a35395a3c2f4372654474546d3e0a202020203c2f4772704864723e0a202020203c53746d743e0a2020202020203c49643e53544d542d4143432d312d32303236313232373c2f49643e0a2020202020203c4372654474546d3e323032362d31322d32375432333a35393a35395a3c2f4372654474546d3e0a2020202020203c416363743e0a20202020202020203c49643e0a202020202020202020203c4f7468723e0a2020202020202020202020203c49643e4143432d313c2f49643e0a202020202020202020203c2f4f7468723e0a20202020202020203c2f49643e0a20202020202020203c4363793e5553443c2f4363793e0a2020202020203c2f416363743e0a2020202020203c42616c3e0a20202020202020203c54703e0a202020202020202020203c43644f7250727472793e0a2020202020202020202020203c43643e4f5042443c2f43643e0a202020202020202020203c2f43644f7250727472793e0a20202020202020203c2f54703e0a20202020202020203c416d74204363793d22555344223e313030302e30303c2f416d743e0a20202020202020203c436474446274496e643e435244543c2f436474446274496e643e0a20202020202020203c44743e0a202020202020202020203c44743e323032362d31322d32373c2f44743e0a20202020202020203c2f44743e0a2020202020203c2f42616c3e0a2020202020203c42616c3e0a20202020202020203c54703e0a202020202020202020203c43644f7250727472793e0a2020202020202020202020203c43643e434c42443c2f43643e0a202020202020202020203c2f43644f7250727472793e0a20202020202020203c2f54703e0a20202020202020203c416d74204363793d22555344223e313230342e37363c2f416d743e0a20202020202020203c436474446274496e643e435244543c2f436474446274496e643e0a20202020202020203c44743e0a202020202020202020203c44743e323032362d31322d32373c2f44743e0a20202020202020203c2f44743e0a2020202020203c2f42616c3e0a2020202020203c4e7472793e0a20202020202020203c416d74204363793d22555344223e3130322e33383c2f416d743e0a20202020202020203c436474446274496e643e435244543c2f436474446274496e643e0a20202020202020203c5374733e0a202020202020202020203c43643e424f4f4b3c2f43643e0a20202020202020203c2f5374733e0a20202020202020203c426f6f6b6744743e0a202020202020202020203c44743e323032362d31322d32373c2f44743e0a20202020202020203c2f426f6f6b6744743e0a20202020202020203c56616c44743e0a202020202020202020203c44743e323032362d31322d32383c2f44743e0a20202020202020203c2f56616c44743e0a20202020202020203c41636374537663725265663e4649582d303c2f41636374537663725265663e0a20202020202020203c426b547843643e0a202020202020202020203c446f6d6e3e0a2020202020202020202020203c43643e504d4e543c2f43643e0a2020202020202020202020203c466d6c793e0a20202020202020202020202020203c43643e524344543c2f43643e0a20202020202020202020202020203c537562466d6c7943643e455343543c2f537562466d6c7943643e0a2020202020202020202020203c2f466d6c793e0a202020202020202020203c2f446f6d6e3e0a20202020202020203c2f426b547843643e0a20202020202020203c416464746c4e747279496e663e534554544c454d454e543c2f416464746c4e747279496e663e0a2020202020203c2f4e7472793e0a2020202020203c4e7472793e0a20202020202020203c416d74204363793d22555344223e3130322e33383c2f416d743e0a20202020202020203c436474446274496e643e435244543c2f436474446274496e643e0a20202020202020203c5374733e0a202020202020202020203c43643e424f4f4b3c2f43643e0a20202020202020203c2f5374733e0a20202020202020203c426f6f6b6744743e0a202020202020202020203c44743e323032362d31322d32373c2f44743e0a20202020202020203c2f426f6f6b6744743e0a20202020202020203c56616c44743e0a202020202020202020203c44743e323032362d31322d32383c2f44743e0a20202020202020203c2f56616c44743e0a20202020202020203c41636374537663725265663e4649582d313c2f41636374537663725265663e0a20202020202020203c426b547843643e0a202020202020202020203c446f6d6e3e0a2020202020202020202020203c43643e504d4e543c2f43643e0a2020202020202020202020203c466d6c793e0a20202020202020202020202020203c43643e524344543c2f43643e0a20202020202020202020202020203c537562466d6c7943643e455343543c2f537562466d6c7943643e0a2020202020202020202020203c2f466d6c793e0a202020202020202020203c2f446f6d6e3e0a20202020202020203c2f426b547843643e0a20202020202020203c4e74727944746c733e0a202020202020202020203c547844746c733e0a2020202020202020202020203c526d74496e663e0a20202020202020202020202020203c55737472643e5245462d554e4b4e4f574e3c2f55737472643e0a2020202020202020202020203c2f526d74496e663e0a202020202020202020203c2f547844746c733e0a20202020202020203c2f4e74727944746c733e0a20202020202020203c416464746c4e747279496e663e5452414e534645523c2f416464746c4e747279496e663e0a2020202020203c2f4e7472793e0a202020203c2f53746d743e0a20203c2f426b546f4373746d7253746d743e0a3c2f446f63756d656e743e0a	2	20476	ACC-1	\N	100000	120476	RECONCILED	\N	\N	2026-12-27 18:06:34.295181+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:34.326168+00	2026-12-27 18:06:34.485685+00	\N
22a6d96c-1e38-42fa-a45a-0e3a91f770f9	BANK_STATEMENT	SIMBANK	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	2026-12-27	LLBANKSTMT-1	6e82c849e40e4e0de8c37af78ae088fb9b49a676b23fe7cff2e6b7bdd53bd31b	bank_statement.csv	310	\\x482c4c4c42414e4b53544d542d312c4143432d312c323032362d31322d32372c5553442c3132303437360a7265636f72645f747970652c76616c75655f646174652c62616e6b5f7265666572656e63652c6465736372697074696f6e2c616d6f756e745f6d696e6f722c636f756e74657270617274795f7265666572656e63650a442c323032362d31322d32372c4649582d322c5041594f55542c2d31323831342c5041594f55543a64396530313135612d326566382d343936352d393738662d3766643166383033663136300a442c323032362d31322d32372c4649582d332c53455256494345204348415247452c2d3730302c4645450a442c323032362d31322d32372c4649582d342c494e5445524553542c312c5245462d464958545552450a542c332c312c31333531342c3130363936330a	3	-13513	ACC-1	\N	120476	106963	RECONCILED	\N	\N	2026-12-27 18:06:34.712926+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:34.749063+00	2026-12-27 18:06:34.846661+00	\N
\.


--
-- Data for Name: ledger_transactions; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledger_transactions (id, ledger_id, status, description, effective_at, created_at, booking_seq, created_by_api_key_id, external_reference, metadata, kind, reverses_transaction_id, adjusts_transaction_id, reason, approval_request_id) FROM stdin;
aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	transfer	2026-12-27 18:06:28.885858+00	2026-12-27 18:06:28.870902+00	1	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	STANDARD	\N	\N	\N	\N
8145e6e5-75a7-4452-8755-02b5d43ca912	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	transfer	2026-12-27 18:06:29.077526+00	2026-12-27 18:06:29.071513+00	2	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	STANDARD	\N	\N	\N	\N
00861da5-6f0e-4415-8b4e-717793cef991	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Reversal of 8145e6e5-75a7-4452-8755-02b5d43ca912	2026-12-27 18:06:29.142495+00	2026-12-27 18:06:29.13093+00	3	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	REVERSAL	8145e6e5-75a7-4452-8755-02b5d43ca912	\N	\N	\N
7c2de829-90cd-478e-8d51-5652ae0fe34a	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	\N	2026-12-27 18:06:29.206704+00	2026-12-27 18:06:29.196946+00	4	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	ADJUSTMENT	\N	8145e6e5-75a7-4452-8755-02b5d43ca912	bank fee correction	\N
174f283b-a5c3-4713-9ac2-68266ee838da	b8d499ec-541b-4798-b1e4-ddc98812df1a	ARCHIVED	\N	2026-12-27 18:06:29.267394+00	2026-12-27 18:06:29.260353+00	5	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N	\N
7e749959-a4a8-4150-b5dd-ad718fcb6c05	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Capture of hold 785ef51d-2bed-428d-b4ed-ce826b0afa30	2026-12-27 18:06:29.341199+00	2026-12-27 18:06:29.335472+00	6	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_CAPTURE	\N	\N	\N	\N
87cb2484-7659-4e37-9909-b298191f96b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	ARCHIVED	\N	2026-12-27 18:06:29.427252+00	2026-12-27 18:06:29.421436+00	7	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N	\N
f55ab203-13b4-4e40-b06a-6c4895b428b5	b8d499ec-541b-4798-b1e4-ddc98812df1a	PENDING	\N	2026-12-27 18:06:29.515543+00	2026-12-27 18:06:29.510094+00	8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N	\N
773bf949-fe7d-4a4d-bdab-83b562e82a58	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	transfer	2026-11-11 00:00:00+00	2026-12-27 18:06:29.587296+00	9	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	STANDARD	\N	\N	\N	\N
f640ef84-218b-4f6d-b755-da5290d0f3c2	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	\N	2026-12-27 18:06:29.788579+00	2026-12-27 18:06:29.770699+00	10	eaf5a179-d889-42e5-a0cb-2012ca071fd8	fx-upgrade	\N	FX_CONVERSION	\N	\N	\N	\N
2df4c47a-6a4a-470c-a5af-8df34712d94a	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Capture of payment 2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	2026-12-27 18:06:30.124375+00	2026-12-27 18:06:30.108158+00	11	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	PAYMENT_CAPTURE	\N	\N	\N	\N
9a8eee62-e0e9-4c8e-9d42-ee9559179b75	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Refund 03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5 of payment 2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	2026-12-27 18:06:30.365958+00	2026-12-27 18:06:30.351474+00	12	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	REFUND	\N	\N	\N	\N
09ce5205-91d4-48e4-ae92-a203eee0fda0	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Capture of payment 98354ef7-e0b6-4742-a3be-e793cac3e089	2026-12-27 18:06:30.551911+00	2026-12-27 18:06:30.544687+00	13	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	PAYMENT_CAPTURE	\N	\N	\N	\N
cccf23d1-4022-46e8-826b-8bf43d9e6d4c	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Refund 7326a40b-d9a8-43ef-aba9-2d52a1574dc9 of payment 98354ef7-e0b6-4742-a3be-e793cac3e089	2026-12-27 18:06:30.661276+00	2026-12-27 18:06:30.654624+00	14	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	REFUND	\N	\N	\N	\N
599a0deb-c723-4e6b-8332-5c4aefa0f0ad	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Capture of payment 9e31a889-b640-4bcc-97e5-cfb618fdef8d	2026-12-27 18:06:30.836957+00	2026-12-27 18:06:30.830017+00	15	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	PAYMENT_CAPTURE	\N	\N	\N	\N
4c28770c-56c4-41f8-a8c7-f0362843c248	b8d499ec-541b-4798-b1e4-ddc98812df1a	ARCHIVED	Payment 785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	2026-12-27 18:06:31.216941+00	2026-12-27 18:06:31.201859+00	16	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N	\N
17ab38ab-2912-4992-a872-1b128b451834	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Capture of hold fec6f3e1-b6ec-41d8-8269-44c65bc95167	2026-12-27 18:06:31.252468+00	2026-12-27 18:06:31.242816+00	17	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_CAPTURE	\N	\N	\N	\N
05a7c235-6f96-41a0-998c-d844cd6e05a5	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Fee of hold capture fec6f3e1-b6ec-41d8-8269-44c65bc95167	2026-12-27 18:06:31.246054+00	2026-12-27 18:06:31.242816+00	18	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	PAYMENT_FEE	\N	\N	\N	\N
569e29f8-dab6-4ff8-8cba-28090cc0a0b5	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Refund bcc90a9b-37d3-4eed-944a-4a9e6316d61a of payment 785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	2026-12-27 18:06:31.356949+00	2026-12-27 18:06:31.350563+00	19	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	REFUND	\N	\N	\N	\N
ffb7dcce-7431-4df7-bda1-d2dfbc147ea6	b8d499ec-541b-4798-b1e4-ddc98812df1a	PENDING	Payment c60bba68-a1b5-42b5-9d30-4ad562c3c003	2026-12-27 18:06:31.427852+00	2026-12-27 18:06:31.416008+00	20	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N	\N
38e4516d-d63d-4de8-8cfc-ff6db7b27e71	b8d499ec-541b-4798-b1e4-ddc98812df1a	ARCHIVED	Payment e7a24acb-bdbe-410f-afbe-296c08fd10df	2026-12-27 18:06:31.495066+00	2026-12-27 18:06:31.480656+00	21	eaf5a179-d889-42e5-a0cb-2012ca071fd8	\N	\N	HOLD_AUTHORIZATION	\N	\N	\N	\N
c37410ad-4ab0-4c66-951e-691afb3aa889	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Settlement SIM-A USD 2026-12-28	2026-12-27 18:06:33.456568+00	2026-12-27 18:06:33.440744+00	22	00000000-0000-0000-0000-000000000000	settlement:66b8ace1-ef44-4c1b-9392-53694bed5636	\N	SETTLEMENT	\N	\N	\N	\N
0ae76d0b-4010-4cda-a919-c3966c855d3c	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Payout to merchant M1 for 2026-12-28	2026-12-27 18:06:33.576505+00	2026-12-27 18:06:33.551229+00	23	00000000-0000-0000-0000-000000000000	payout:b52409c2-8a65-44d0-9254-37f79f17ade8	\N	PAYOUT	\N	\N	\N	\N
3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Payout b52409c2-8a65-44d0-9254-37f79f17ade8 returned	2026-12-27 18:06:33.696816+00	2026-12-27 18:06:33.693869+00	24	eaf5a179-d889-42e5-a0cb-2012ca071fd8	payout:b52409c2-8a65-44d0-9254-37f79f17ade8	\N	PAYOUT_REVERSAL	\N	\N	\N	\N
51814651-ac28-43ee-8201-d7fc9f77ea74	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Payout to merchant M1 for 2026-12-29	2026-12-27 18:06:33.757498+00	2026-12-27 18:06:33.74624+00	25	00000000-0000-0000-0000-000000000000	payout:d9e0115a-2ef8-4965-978f-7fd1f803f160	\N	PAYOUT	\N	\N	\N	\N
d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Bank line FIX-0 of 2026-12-28	2026-12-27 18:06:34.637219+00	2026-12-27 18:06:34.621257+00	26	3523cfa9-3082-4ee7-8687-a519731b38ab	bank-line:c6640be8-5352-4813-a02d-0867335b473e	\N	BANK_DEPOSIT	\N	\N	\N	\N
55ca2424-86cb-4c01-88b3-d64dfb7d8884	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Bank line FIX-2 of 2026-12-27	2026-12-27 18:06:34.792724+00	2026-12-27 18:06:34.785292+00	27	eaf5a179-d889-42e5-a0cb-2012ca071fd8	bank-line:1f4e3249-6d94-4fc3-839c-cb861133a1f7	\N	PAYOUT_CLEARED	\N	\N	\N	\N
252253f2-0ad6-4ce3-a5fc-05cdee8bc50f	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	Bank line FIX-3 of 2026-12-27	2026-12-27 18:06:34.810861+00	2026-12-27 18:06:34.785292+00	28	eaf5a179-d889-42e5-a0cb-2012ca071fd8	bank-line:7562fe39-b6d5-452c-a7bf-6faca5b72cc4	\N	BANK_FEE	\N	\N	\N	\N
1b92b73d-0fee-4c55-bd1b-3484c75f2aff	b8d499ec-541b-4798-b1e4-ddc98812df1a	POSTED	unidentified bank credit	2026-12-27 18:06:34.99182+00	2026-12-27 18:06:34.984361+00	29	b9c09416-b610-4eb5-a90d-dceec671f592	\N	\N	ADJUSTMENT	\N	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	unidentified bank credit	009dcadb-d0ca-44c7-8d59-e149684e7495
\.


--
-- Data for Name: ledgers; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.ledgers (id, name, default_currency, created_at) FROM stdin;
b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger-c778faa2-2bcb-47e1-85e8-9243b4a53f28	USD	2026-12-27 18:06:28.420548+00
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
4b2f0c85-f19a-4559-a529-4d060cba145c	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	DAILY	\N	FIX-UTC	1	100	dtok_fixturefixturefixture001	4242	t	0	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.537815+00	2026-12-27 18:06:33.739383+00	VALID	\N	\N
\.


--
-- Data for Name: merchants; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.merchants (id, ledger_id, code, name, currency, payable_account_id, fee_bps, fee_fixed_minor, created_by_api_key_id, created_at) FROM stdin;
4b2f0c85-f19a-4559-a529-4d060cba145c	b8d499ec-541b-4798-b1e4-ddc98812df1a	M1	Merchant one	USD	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	290	30	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:28.563524+00
\.


--
-- Data for Name: outbox_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.outbox_events (id, seq, aggregate_type, aggregate_id, aggregate_version, ledger_id, source_table, source_id, topic, partition_key, event_type, schema_subject, payload_json, created_at, published_at, publish_attempts, last_error) FROM stdin;
81ee8b74-f1b2-4901-868f-84ab03986b43	1	LEDGER_TRANSACTION	aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	ledgerline.ledger.transactions	aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "9dada95f-4ffe-4f20-9525-2ecc50991243", "direction": "DEBIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 50000, "account_version": 1}, {"currency": "USD", "entry_id": "f58ce147-9bdd-43be-9fa0-748e8a9cdd21", "direction": "CREDIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 50000, "account_version": 1}], "envelope": {"event_id": "81ee8b74-f1b2-4901-868f-84ab03986b43", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394788885858, "recorded_at": 1798394788999738, "aggregate_id": "aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "b0787cbe-8838-41c8-912b-4a693db72671", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 1, "description": {"string": "transfer"}, "effective_at": 1798394788885858, "transaction_id": "aa4f65c1-2e19-4704-b3b0-a78d8b0c1bf8", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:28.870902+00	\N	0	\N
a82bd42e-349e-45d5-83a3-3a25060d9275	2	LEDGER_TRANSACTION	8145e6e5-75a7-4452-8755-02b5d43ca912	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	8145e6e5-75a7-4452-8755-02b5d43ca912	ledgerline.ledger.transactions	8145e6e5-75a7-4452-8755-02b5d43ca912	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "e0f3230a-1c6a-46a1-9e67-1d2b0cd4e453", "direction": "DEBIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 4000, "account_version": 2}, {"currency": "USD", "entry_id": "1e39c9c2-a44c-4759-b39b-29a2931fc379", "direction": "CREDIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 4000, "account_version": 2}], "envelope": {"event_id": "a82bd42e-349e-45d5-83a3-3a25060d9275", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394789077526, "recorded_at": 1798394789091500, "aggregate_id": "8145e6e5-75a7-4452-8755-02b5d43ca912", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "797baf73-a19a-46b2-8b70-b1f61c3f108f", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 2, "description": {"string": "transfer"}, "effective_at": 1798394789077526, "transaction_id": "8145e6e5-75a7-4452-8755-02b5d43ca912", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:29.071513+00	\N	0	\N
69ed882f-4672-4186-9fdd-b13a647acc4c	3	LEDGER_TRANSACTION	00861da5-6f0e-4415-8b4e-717793cef991	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	00861da5-6f0e-4415-8b4e-717793cef991	ledgerline.ledger.transactions	00861da5-6f0e-4415-8b4e-717793cef991	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "33dfded8-0521-4f5c-b1fd-c1fcddd6779c", "direction": "CREDIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 4000, "account_version": 3}, {"currency": "USD", "entry_id": "b72f73b0-b253-469d-b4f4-16064b2ad4a8", "direction": "DEBIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 4000, "account_version": 3}], "envelope": {"event_id": "69ed882f-4672-4186-9fdd-b13a647acc4c", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394789142495, "recorded_at": 1798394789161922, "aggregate_id": "00861da5-6f0e-4415-8b4e-717793cef991", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "9859e8a9-ee7c-40bc-ac41-cebf9b0a5f26", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 3, "description": {"string": "Reversal of 8145e6e5-75a7-4452-8755-02b5d43ca912"}, "effective_at": 1798394789142495, "transaction_id": "00861da5-6f0e-4415-8b4e-717793cef991", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": {"string": "8145e6e5-75a7-4452-8755-02b5d43ca912"}}	2026-12-27 18:06:29.13093+00	\N	0	\N
851d4785-4a14-4471-9870-bb7658a724df	4	LEDGER_TRANSACTION	7c2de829-90cd-478e-8d51-5652ae0fe34a	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	7c2de829-90cd-478e-8d51-5652ae0fe34a	ledgerline.ledger.transactions	7c2de829-90cd-478e-8d51-5652ae0fe34a	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "bank fee correction"}, "entries": [{"currency": "USD", "entry_id": "6710b3a0-fd4f-4875-b33a-3d3716d2787b", "direction": "DEBIT", "account_id": "fa1eddaf-fd6e-4040-81bd-e835c0269156", "amount_minor": 10, "account_version": 1}, {"currency": "USD", "entry_id": "e64e4346-6a2d-40b7-b69e-66a581e19a04", "direction": "CREDIT", "account_id": "72ba73c2-8403-4c9d-835a-261af76bb88d", "amount_minor": 10, "account_version": 1}], "envelope": {"event_id": "851d4785-4a14-4471-9870-bb7658a724df", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394789206704, "recorded_at": 1798394789218255, "aggregate_id": "7c2de829-90cd-478e-8d51-5652ae0fe34a", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "6cdc8fb1-04b9-40b7-a915-f78d9b7e0555", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 4, "description": null, "effective_at": 1798394789206704, "transaction_id": "7c2de829-90cd-478e-8d51-5652ae0fe34a", "external_reference": null, "adjusts_transaction_id": {"string": "8145e6e5-75a7-4452-8755-02b5d43ca912"}, "reverses_transaction_id": null}	2026-12-27 18:06:29.196946+00	\N	0	\N
83a01f06-69a9-4541-8d29-97058e96497a	63	PAYOUT	b52409c2-8a65-44d0-9254-37f79f17ade8	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payout_events	e84d8216-24dd-44b3-8b9e-5f7c702c03b0	ledgerline.payouts	b52409c2-8a65-44d0-9254-37f79f17ade8	PayoutReturned	com.ledgerline.events.v1.PayoutReturned	{"currency": "USD", "envelope": {"event_id": "83a01f06-69a9-4541-8d29-97058e96497a", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PayoutReturned", "occurred_at": 1798394793696816, "recorded_at": 1798394793714525, "aggregate_id": "b52409c2-8a65-44d0-9254-37f79f17ade8", "aggregate_type": "PAYOUT", "correlation_id": "386bccca-22fa-47e0-8340-f4f942e43100", "schema_version": 1, "aggregate_version": 3}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "payout_id": "b52409c2-8a65-44d0-9254-37f79f17ade8", "item_count": 8, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "payout_date": 20815, "returned_at": 1798394793696816, "amount_minor": 12814, "return_reason": "ACCOUNT_CLOSED", "payout_file_id": "9b7948b8-4bf5-354a-b790-a417377b052e", "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "0ae76d0b-4010-4cda-a919-c3966c855d3c", "reversal_transaction_id": "3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70"}	2026-12-27 18:06:33.693869+00	\N	0	\N
cf68413c-0497-4f99-b03e-48df23d57719	5	LEDGER_TRANSACTION	7e749959-a4a8-4150-b5dd-ad718fcb6c05	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	7e749959-a4a8-4150-b5dd-ad718fcb6c05	ledgerline.ledger.transactions	7e749959-a4a8-4150-b5dd-ad718fcb6c05	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "c5d7e96f-a8fc-4cbd-94c4-c090cccba65a", "direction": "DEBIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 900, "account_version": 6}, {"currency": "USD", "entry_id": "92e7b966-b7d4-444e-a44f-86fb99f98857", "direction": "CREDIT", "account_id": "ca8d0609-9a2e-463f-84c8-5b49a2879314", "amount_minor": 900, "account_version": 3}], "envelope": {"event_id": "cf68413c-0497-4f99-b03e-48df23d57719", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394789341199, "recorded_at": 1798394789384632, "aggregate_id": "7e749959-a4a8-4150-b5dd-ad718fcb6c05", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a6ce09f3-ec3b-4444-8d7c-5a50d0b5f568", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 6, "description": {"string": "Capture of hold 785ef51d-2bed-428d-b4ed-ce826b0afa30"}, "effective_at": 1798394789341199, "transaction_id": "7e749959-a4a8-4150-b5dd-ad718fcb6c05", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:29.335472+00	\N	0	\N
41f320c1-33c9-4d8f-a94a-aeca7e02eb8e	6	LEDGER_TRANSACTION	773bf949-fe7d-4a4d-bdab-83b562e82a58	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	773bf949-fe7d-4a4d-bdab-83b562e82a58	ledgerline.ledger.transactions	773bf949-fe7d-4a4d-bdab-83b562e82a58	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "STANDARD", "reason": null, "entries": [{"currency": "USD", "entry_id": "836c8c78-9492-4e46-8918-259fbdc8d9d1", "direction": "DEBIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 2500, "account_version": 4}, {"currency": "USD", "entry_id": "512c9cab-c37a-45c3-abcc-3f705669546c", "direction": "CREDIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 2500, "account_version": 10}], "envelope": {"event_id": "41f320c1-33c9-4d8f-a94a-aeca7e02eb8e", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1794355200000000, "recorded_at": 1798394789601530, "aggregate_id": "773bf949-fe7d-4a4d-bdab-83b562e82a58", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "4aca8446-8168-4204-bf75-0a1e6e0543d5", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 9, "description": {"string": "transfer"}, "effective_at": 1794355200000000, "transaction_id": "773bf949-fe7d-4a4d-bdab-83b562e82a58", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:29.587296+00	\N	0	\N
f69269de-8df7-4823-9c02-d285013e688b	7	ACCOUNTING_PERIOD	39f09a75-367c-4d5e-872e-3646e834c6e4	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	accounting_periods	39f09a75-367c-4d5e-872e-3646e834c6e4	ledgerline.periods	39f09a75-367c-4d5e-872e-3646e834c6e4	AccountingPeriodClosed	com.ledgerline.events.v1.AccountingPeriodClosed	{"ends_at": 1796083200000000, "envelope": {"event_id": "f69269de-8df7-4823-9c02-d285013e688b", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "AccountingPeriodClosed", "occurred_at": 1798394789633098, "recorded_at": 1798394789645567, "aggregate_id": "39f09a75-367c-4d5e-872e-3646e834c6e4", "aggregate_type": "ACCOUNTING_PERIOD", "correlation_id": "5b6d1a2d-182c-4bba-aaa0-4b00b8b5ac95", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798394789633098, "closed_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "period_id": "39f09a75-367c-4d5e-872e-3646e834c6e4", "starts_at": 1793491200000000, "closing_balances": [{"currency": "USD", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "posted_debits_minor": 2500, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "30b0feba-fd40-4e4b-bdf4-3a95b8f58355", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "5a93dd0b-5c80-4a62-8a2d-5c8a563cbee8", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "72ba73c2-8403-4c9d-835a-261af76bb88d", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "76ec2a26-9ef9-4b19-a1f9-5c79890ecef1", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "7c27b471-2061-441a-9e50-36553711f213", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "9d220a4b-d345-44bd-b3ca-e1a315fa8162", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "bbea8371-a57d-4e15-8396-32d7b9b0d267", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "ca8d0609-9a2e-463f-84c8-5b49a2879314", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "cfcdd58a-525e-431c-841d-27e6c74e4606", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "posted_debits_minor": 0, "posted_credits_minor": 2500}, {"currency": "USD", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "f50d46db-9750-4437-ba0e-bf189f93b0c9", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "fa1eddaf-fd6e-4040-81bd-e835c0269156", "posted_debits_minor": 0, "posted_credits_minor": 0}, {"currency": "USD", "account_id": "fd04abf2-63cf-4f61-b5e5-b429e77ff1e4", "posted_debits_minor": 0, "posted_credits_minor": 0}]}	2026-12-27 18:06:29.626328+00	\N	0	\N
c747377b-5d48-4719-a5e3-c64713243161	8	LEDGER_TRANSACTION	f640ef84-218b-4f6d-b755-da5290d0f3c2	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	f640ef84-218b-4f6d-b755-da5290d0f3c2	ledgerline.ledger.transactions	f640ef84-218b-4f6d-b755-da5290d0f3c2	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "FX_CONVERSION", "reason": null, "entries": [{"currency": "USD", "entry_id": "3d211f7f-a146-4f95-9c65-14c66207ac19", "direction": "DEBIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 1000, "account_version": 11}, {"currency": "USD", "entry_id": "c126b78a-17d2-40b7-8391-506e64c2237e", "direction": "CREDIT", "account_id": "f50d46db-9750-4437-ba0e-bf189f93b0c9", "amount_minor": 1000, "account_version": 1}, {"currency": "EUR", "entry_id": "a849de5c-ba73-4816-a845-9089d09555bf", "direction": "DEBIT", "account_id": "e758a7a2-f1da-4711-b294-bc63ff6ea7da", "amount_minor": 1084, "account_version": 1}, {"currency": "EUR", "entry_id": "89f239a0-d47e-41b6-9de9-8c16e8719629", "direction": "CREDIT", "account_id": "09674b4f-227b-4bf0-8a17-b2fc1a3c0d25", "amount_minor": 1084, "account_version": 1}], "envelope": {"event_id": "c747377b-5d48-4719-a5e3-c64713243161", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394789788579, "recorded_at": 1798394789798684, "aggregate_id": "f640ef84-218b-4f6d-b755-da5290d0f3c2", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "aace8d53-5815-40b5-9861-ff812e153e61", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 10, "description": null, "effective_at": 1798394789788579, "transaction_id": "f640ef84-218b-4f6d-b755-da5290d0f3c2", "external_reference": {"string": "fx-upgrade"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:29.770699+00	\N	0	\N
0fa3c76b-8fef-4967-92e2-09fcf0c0093a	9	FX_CONVERSION	f467c086-74c4-4758-9236-32a928f74c68	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	fx_conversions	f467c086-74c4-4758-9236-32a928f74c68	ledgerline.fx	f467c086-74c4-4758-9236-32a928f74c68	FxConversionExecuted	com.ledgerline.events.v1.FxConversionExecuted	{"rate": "1.0845", "envelope": {"event_id": "0fa3c76b-8fef-4967-92e2-09fcf0c0093a", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "FxConversionExecuted", "occurred_at": 1798394789788579, "recorded_at": 1798394789809712, "aggregate_id": "f467c086-74c4-4758-9236-32a928f74c68", "aggregate_type": "FX_CONVERSION", "correlation_id": "aace8d53-5815-40b5-9861-ff812e153e61", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "rate_source": "treasury-desk", "effective_at": 1798394789788579, "conversion_id": "f467c086-74c4-4758-9236-32a928f74c68", "rounding_mode": "HALF_EVEN", "residual_minor": "0.5", "transaction_id": "f640ef84-218b-4f6d-b755-da5290d0f3c2", "quote_reference": "quote-upgrade", "source_currency": "USD", "target_currency": "EUR", "source_account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "target_account_id": "09674b4f-227b-4bf0-8a17-b2fc1a3c0d25", "source_amount_minor": 1000, "target_amount_minor": 1084, "unrounded_target_minor": "1084.5"}	2026-12-27 18:06:29.770699+00	\N	0	\N
c9cfa6b2-5883-4392-bbae-87eb899d548b	10	PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	d7567168-e7bd-49e7-a975-f59b10c5d95e	ledgerline.payments	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c9cfa6b2-5883-4392-bbae-87eb899d548b", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394789860413, "recorded_at": 1798394789883752, "aggregate_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "aggregate_type": "PAYMENT", "correlation_id": "a084fa9d-34b3-42dd-9c6a-2b3d1ae53ae3", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798394789860413}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:29.860413+00	\N	0	\N
5f7d2116-7dbc-4663-834c-83dc5469fd50	11	PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	e1513f12-8c23-4afe-9162-13b0b5bfbcaf	ledgerline.payments	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5f7d2116-7dbc-4663-834c-83dc5469fd50", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394789860413, "recorded_at": 1798394789933946, "aggregate_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "aggregate_type": "PAYMENT", "correlation_id": "a084fa9d-34b3-42dd-9c6a-2b3d1ae53ae3", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZING", "attempt_id": {"string": "d311c625-5217-45e2-b1ed-e6df0e88ebba"}, "payment_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798394789860413}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:29.860413+00	\N	0	\N
0ef3b30a-f7fa-4a61-86cb-f5a3e0328fe7	12	PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	bc472dbb-a13e-48df-9fdd-bdebe9c028bc	ledgerline.payments	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CALLBACK_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "0ef3b30a-f7fa-4a61-86cb-f5a3e0328fe7", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790002407, "recorded_at": 1798394790037893, "aggregate_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "aggregate_type": "PAYMENT", "correlation_id": "2b046274-f048-4df4-8af4-7b3bff440da2", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "00000000-0000-0000-0000-000000000000", "to_status": "AUTHORIZED", "attempt_id": {"string": "d311c625-5217-45e2-b1ed-e6df0e88ebba"}, "payment_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798394789860413}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.002407+00	\N	0	\N
eedc5d6c-4bba-4d9f-ac48-1cd21f1bb55a	13	PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	4	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	9384ab66-db15-4068-9cc2-bd5b38a4e245	ledgerline.payments	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "eedc5d6c-4bba-4d9f-ac48-1cd21f1bb55a", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790059951, "recorded_at": 1798394790087180, "aggregate_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "aggregate_type": "PAYMENT", "correlation_id": "a084fa9d-34b3-42dd-9c6a-2b3d1ae53ae3", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CAPTURING", "attempt_id": {"string": "3b69aaa9-1b99-4eb8-a809-8346925679aa"}, "payment_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798394789860413}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.059951+00	\N	0	\N
14945024-f881-4649-9eb2-e3d1f8cefcb8	14	LEDGER_TRANSACTION	2df4c47a-6a4a-470c-a5af-8df34712d94a	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	2df4c47a-6a4a-470c-a5af-8df34712d94a	ledgerline.ledger.transactions	2df4c47a-6a4a-470c-a5af-8df34712d94a	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "192e92eb-fb90-43e8-9c6f-ec89cda6c2c5", "direction": "DEBIT", "account_id": "bbea8371-a57d-4e15-8396-32d7b9b0d267", "amount_minor": 10000, "account_version": 1}, {"currency": "USD", "entry_id": "6a08aa35-f492-4a81-bea4-9375edaf64ba", "direction": "CREDIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 9680, "account_version": 1}, {"currency": "USD", "entry_id": "fc5e7bab-0a3c-42c7-90de-0263d36e475d", "direction": "CREDIT", "account_id": "fd04abf2-63cf-4f61-b5e5-b429e77ff1e4", "amount_minor": 320, "account_version": 1}], "envelope": {"event_id": "14945024-f881-4649-9eb2-e3d1f8cefcb8", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394790124375, "recorded_at": 1798394790150164, "aggregate_id": "2df4c47a-6a4a-470c-a5af-8df34712d94a", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "a084fa9d-34b3-42dd-9c6a-2b3d1ae53ae3", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 11, "description": {"string": "Capture of payment 2e01c05a-a2b1-47d9-a07f-2b1cc93190b0"}, "effective_at": 1798394790124375, "transaction_id": "2df4c47a-6a4a-470c-a5af-8df34712d94a", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:30.108158+00	\N	0	\N
b4dc7934-46fe-4660-b014-b1ace0f8538f	15	PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	5	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	fdb9df63-1ce2-4d6a-96c9-8909ef17f644	ledgerline.payments	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "b4dc7934-46fe-4660-b014-b1ace0f8538f", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790108158, "recorded_at": 1798394790165808, "aggregate_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "aggregate_type": "PAYMENT", "correlation_id": "a084fa9d-34b3-42dd-9c6a-2b3d1ae53ae3", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 320}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CAPTURED", "attempt_id": {"string": "3b69aaa9-1b99-4eb8-a809-8346925679aa"}, "payment_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "from_status": {"string": "CAPTURING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 10000, "external_reference": null, "payment_created_at": {"long": 1798394789860413}, "captured_amount_minor": {"long": 10000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.108158+00	\N	0	\N
d1680ea6-6c3a-44e8-a613-698f83f17f83	31	PAYMENT	9e31a889-b640-4bcc-97e5-cfb618fdef8d	4	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	4d36f3fd-6d1f-49de-939b-9058ff2294c4	ledgerline.payments	9e31a889-b640-4bcc-97e5-cfb618fdef8d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d1680ea6-6c3a-44e8-a613-698f83f17f83", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790809301, "recorded_at": 1798394790820442, "aggregate_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "aggregate_type": "PAYMENT", "correlation_id": "b1997f3c-6602-40eb-9ff9-6caff6c3e3ee", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CAPTURING", "attempt_id": {"string": "76034962-5a42-48e7-886b-439ee091c5f5"}, "payment_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798394790722866}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.809301+00	\N	0	\N
83ec9259-0ec4-49f2-9735-e60a20430b08	32	LEDGER_TRANSACTION	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	ledgerline.ledger.transactions	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "6bce8850-f5ac-4a36-8476-32d60b06617a", "direction": "DEBIT", "account_id": "bbea8371-a57d-4e15-8396-32d7b9b0d267", "amount_minor": 3500, "account_version": 5}, {"currency": "USD", "entry_id": "4ca16ebe-dd03-4e52-acff-541133b66ab2", "direction": "CREDIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 3368, "account_version": 5}, {"currency": "USD", "entry_id": "b9a6d234-53d9-4858-9ed1-8b22bedc32a9", "direction": "CREDIT", "account_id": "fd04abf2-63cf-4f61-b5e5-b429e77ff1e4", "amount_minor": 132, "account_version": 3}], "envelope": {"event_id": "83ec9259-0ec4-49f2-9735-e60a20430b08", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394790836957, "recorded_at": 1798394790847806, "aggregate_id": "599a0deb-c723-4e6b-8332-5c4aefa0f0ad", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "b1997f3c-6602-40eb-9ff9-6caff6c3e3ee", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 15, "description": {"string": "Capture of payment 9e31a889-b640-4bcc-97e5-cfb618fdef8d"}, "effective_at": 1798394790836957, "transaction_id": "599a0deb-c723-4e6b-8332-5c4aefa0f0ad", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:30.830017+00	\N	0	\N
3376b623-fadd-4bbf-9f63-6dea5ba56fc8	33	PAYMENT	9e31a889-b640-4bcc-97e5-cfb618fdef8d	5	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	319d6ffa-b288-4b81-aeb3-22ab2dc9ec8d	ledgerline.payments	9e31a889-b640-4bcc-97e5-cfb618fdef8d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "3376b623-fadd-4bbf-9f63-6dea5ba56fc8", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790830017, "recorded_at": 1798394790855834, "aggregate_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "aggregate_type": "PAYMENT", "correlation_id": "b1997f3c-6602-40eb-9ff9-6caff6c3e3ee", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 132}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CAPTURED", "attempt_id": {"string": "76034962-5a42-48e7-886b-439ee091c5f5"}, "payment_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "from_status": {"string": "CAPTURING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798394790722866}, "captured_amount_minor": {"long": 3500}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.830017+00	\N	0	\N
f6b700f1-d63e-4364-8423-927a3fde6bd5	45	PAYMENT	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	657ca23e-85cb-4431-9145-74cb27516e03	ledgerline.payments	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "f6b700f1-d63e-4364-8423-927a3fde6bd5", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791201859, "recorded_at": 1798394791211038, "aggregate_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "aggregate_type": "PAYMENT", "correlation_id": "452479dc-3ab4-4009-a4dd-9c06b39d0cb4", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798394791201859}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.201859+00	\N	0	\N
a7f3f123-6c5a-46d0-91ed-91c084d8df96	16	PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	6	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	2008e299-97c4-4518-bf74-2c27c6d9725c	ledgerline.payments	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 3000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "a7f3f123-6c5a-46d0-91ed-91c084d8df96", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "RefundStatusChanged", "occurred_at": 1798394790300231, "recorded_at": 1798394790327353, "aggregate_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "aggregate_type": "PAYMENT", "correlation_id": "0a7d0012-27cb-4154-9209-83119e269dca", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 320}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "refund_id": "03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5", "attempt_id": {"string": "9d524845-56e1-48a4-b878-b62a42becaa8"}, "payment_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 3000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798394790308318}, "external_reference": null, "payment_created_at": {"long": 1798394789860413}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.300231+00	\N	0	\N
e08194a1-d86e-4e71-bf75-0064daafccb8	17	LEDGER_TRANSACTION	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	ledgerline.ledger.transactions	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "755bd9d5-86c9-4ab4-a55c-7679c201b85d", "direction": "DEBIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 3000, "account_version": 2}, {"currency": "USD", "entry_id": "d0c4de7d-653e-436f-b5be-96cc6a4fb092", "direction": "CREDIT", "account_id": "bbea8371-a57d-4e15-8396-32d7b9b0d267", "amount_minor": 3000, "account_version": 2}], "envelope": {"event_id": "e08194a1-d86e-4e71-bf75-0064daafccb8", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394790365958, "recorded_at": 1798394790379465, "aggregate_id": "9a8eee62-e0e9-4c8e-9d42-ee9559179b75", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "0a7d0012-27cb-4154-9209-83119e269dca", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 12, "description": {"string": "Refund 03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5 of payment 2e01c05a-a2b1-47d9-a07f-2b1cc93190b0"}, "effective_at": 1798394790365958, "transaction_id": "9a8eee62-e0e9-4c8e-9d42-ee9559179b75", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:30.351474+00	\N	0	\N
1b2e24a1-26f2-48c6-ba23-1aa95fb3ce5b	18	PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	7	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	a9a66da8-58bc-42a7-adfa-282d750143a8	ledgerline.payments	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 3000}, "currency": "USD", "envelope": {"event_id": "1b2e24a1-26f2-48c6-ba23-1aa95fb3ce5b", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "RefundStatusChanged", "occurred_at": 1798394790351474, "recorded_at": 1798394790392662, "aggregate_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "aggregate_type": "PAYMENT", "correlation_id": "0a7d0012-27cb-4154-9209-83119e269dca", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 320}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "refund_id": "03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5", "attempt_id": {"string": "9d524845-56e1-48a4-b878-b62a42becaa8"}, "payment_id": "2e01c05a-a2b1-47d9-a07f-2b1cc93190b0", "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 3000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798394790308318}, "external_reference": null, "payment_created_at": {"long": 1798394789860413}, "from_payment_status": "CAPTURED", "payment_amount_minor": 10000, "captured_amount_minor": {"long": 10000}, "refund_transaction_id": {"string": "9a8eee62-e0e9-4c8e-9d42-ee9559179b75"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.351474+00	\N	0	\N
46ee3e17-3183-43ed-9bc2-fae9f35046db	19	PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	93b5dd03-b979-40fa-8097-a6ff6707581e	ledgerline.payments	98354ef7-e0b6-4742-a3be-e793cac3e089	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "46ee3e17-3183-43ed-9bc2-fae9f35046db", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790468783, "recorded_at": 1798394790478372, "aggregate_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "aggregate_type": "PAYMENT", "correlation_id": "33a3e28d-2e8f-4bf5-b2be-d50a3478608a", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394790468783}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:30.468783+00	\N	0	\N
e6ab9cad-a0b2-43b2-af64-fdb8c8bc87be	67	PAYOUT	d9e0115a-2ef8-4965-978f-7fd1f803f160	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payout_events	0354b9c9-6d46-4544-a2c5-56835b6781ec	ledgerline.payouts	d9e0115a-2ef8-4965-978f-7fd1f803f160	PayoutPaid	com.ledgerline.events.v1.PayoutPaid	{"paid_at": 1798394793816128, "currency": "USD", "envelope": {"event_id": "e6ab9cad-a0b2-43b2-af64-fdb8c8bc87be", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PayoutPaid", "occurred_at": 1798394793816128, "recorded_at": 1798394793821054, "aggregate_id": "d9e0115a-2ef8-4965-978f-7fd1f803f160", "aggregate_type": "PAYOUT", "correlation_id": "1baeb177-a2f9-4b2f-8f26-8487f6f2f674", "schema_version": 1, "aggregate_version": 3}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "payout_id": "d9e0115a-2ef8-4965-978f-7fd1f803f160", "item_count": 8, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "payout_date": 20816, "amount_minor": 12814, "payout_file_id": "366d49fd-582c-37aa-b46d-bb4f1a771fbc", "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "51814651-ac28-43ee-8201-d7fc9f77ea74"}	2026-12-27 18:06:33.815868+00	\N	0	\N
7db2ab3f-2e85-4312-b718-193fd8fb519f	20	PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	7bae4329-6b61-4dda-b398-3da0c27557d6	ledgerline.payments	98354ef7-e0b6-4742-a3be-e793cac3e089	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7db2ab3f-2e85-4312-b718-193fd8fb519f", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790468783, "recorded_at": 1798394790491395, "aggregate_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "aggregate_type": "PAYMENT", "correlation_id": "33a3e28d-2e8f-4bf5-b2be-d50a3478608a", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZING", "attempt_id": {"string": "1e54dce8-42d6-4d39-8dbc-7e6d34174064"}, "payment_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394790468783}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.468783+00	\N	0	\N
cc9283dd-4b22-4af2-8a61-74d9891dd394	21	PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	89eadf35-8331-4fc8-baa9-6318a230232e	ledgerline.payments	98354ef7-e0b6-4742-a3be-e793cac3e089	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "cc9283dd-4b22-4af2-8a61-74d9891dd394", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790504725, "recorded_at": 1798394790516130, "aggregate_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "aggregate_type": "PAYMENT", "correlation_id": "33a3e28d-2e8f-4bf5-b2be-d50a3478608a", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZED", "attempt_id": {"string": "1e54dce8-42d6-4d39-8dbc-7e6d34174064"}, "payment_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394790468783}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.504725+00	\N	0	\N
3b911e3a-327d-4ddf-a98d-a92493a8befe	22	PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	4	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	02b21d44-ceee-4e7d-a5cb-2205f2186ec9	ledgerline.payments	98354ef7-e0b6-4742-a3be-e793cac3e089	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "3b911e3a-327d-4ddf-a98d-a92493a8befe", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790523125, "recorded_at": 1798394790535462, "aggregate_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "aggregate_type": "PAYMENT", "correlation_id": "33a3e28d-2e8f-4bf5-b2be-d50a3478608a", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CAPTURING", "attempt_id": {"string": "a602c4ba-31d8-4a55-bde8-5122302b0486"}, "payment_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394790468783}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.523125+00	\N	0	\N
e40e1047-f92a-4a38-adb7-667cdab85e67	23	LEDGER_TRANSACTION	09ce5205-91d4-48e4-ae92-a203eee0fda0	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	09ce5205-91d4-48e4-ae92-a203eee0fda0	ledgerline.ledger.transactions	09ce5205-91d4-48e4-ae92-a203eee0fda0	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "42d61265-561b-4852-8d67-2d4f448fcdc8", "direction": "DEBIT", "account_id": "bbea8371-a57d-4e15-8396-32d7b9b0d267", "amount_minor": 2000, "account_version": 3}, {"currency": "USD", "entry_id": "f551f62e-20f2-4dca-bed7-f60064e358d2", "direction": "CREDIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 1912, "account_version": 3}, {"currency": "USD", "entry_id": "d5462ee7-c402-44f4-9a65-779d97ed451e", "direction": "CREDIT", "account_id": "fd04abf2-63cf-4f61-b5e5-b429e77ff1e4", "amount_minor": 88, "account_version": 2}], "envelope": {"event_id": "e40e1047-f92a-4a38-adb7-667cdab85e67", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394790551911, "recorded_at": 1798394790563710, "aggregate_id": "09ce5205-91d4-48e4-ae92-a203eee0fda0", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "33a3e28d-2e8f-4bf5-b2be-d50a3478608a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 13, "description": {"string": "Capture of payment 98354ef7-e0b6-4742-a3be-e793cac3e089"}, "effective_at": 1798394790551911, "transaction_id": "09ce5205-91d4-48e4-ae92-a203eee0fda0", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:30.544687+00	\N	0	\N
d553f02a-869d-4d37-b14b-836f29e48027	24	PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	5	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	bb17d111-7c9b-4e61-8836-545b342b5f9c	ledgerline.payments	98354ef7-e0b6-4742-a3be-e793cac3e089	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CAPTURE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "d553f02a-869d-4d37-b14b-836f29e48027", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790544687, "recorded_at": 1798394790572552, "aggregate_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "aggregate_type": "PAYMENT", "correlation_id": "33a3e28d-2e8f-4bf5-b2be-d50a3478608a", "schema_version": 1, "aggregate_version": 5}, "fee_minor": {"long": 88}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CAPTURED", "attempt_id": {"string": "a602c4ba-31d8-4a55-bde8-5122302b0486"}, "payment_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "from_status": {"string": "CAPTURING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394790468783}, "captured_amount_minor": {"long": 2000}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.544687+00	\N	0	\N
0da166c7-0a1a-40f9-8487-11c29196da68	25	PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	6	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	4168fe40-4edb-480b-9743-a12d7944dab4	ledgerline.payments	98354ef7-e0b6-4742-a3be-e793cac3e089	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SENT", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 2000, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "0da166c7-0a1a-40f9-8487-11c29196da68", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "RefundStatusChanged", "occurred_at": 1798394790632823, "recorded_at": 1798394790644445, "aggregate_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "aggregate_type": "PAYMENT", "correlation_id": "c9a58552-6dac-4eb8-a312-af5aaabffa6a", "schema_version": 1, "aggregate_version": 6}, "fee_minor": {"long": 88}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "refund_id": "7326a40b-d9a8-43ef-aba9-2d52a1574dc9", "attempt_id": {"string": "20f07fcd-a998-48d7-a67c-f0bd8c97ee6b"}, "payment_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "refund_status": "PROCESSING", "payment_status": "CAPTURED", "refund_created_at": {"long": 1798394790635954}, "external_reference": null, "payment_created_at": {"long": 1798394790468783}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.632823+00	\N	0	\N
072929f7-6cf6-4b63-b9c2-d14ef6e99ad5	26	LEDGER_TRANSACTION	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	ledgerline.ledger.transactions	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "156a416b-1a10-493e-8a9b-ccd7468867c0", "direction": "DEBIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 2000, "account_version": 4}, {"currency": "USD", "entry_id": "4b11d418-2a78-4e89-baac-54fe581b7557", "direction": "CREDIT", "account_id": "bbea8371-a57d-4e15-8396-32d7b9b0d267", "amount_minor": 2000, "account_version": 4}], "envelope": {"event_id": "072929f7-6cf6-4b63-b9c2-d14ef6e99ad5", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394790661276, "recorded_at": 1798394790672242, "aggregate_id": "cccf23d1-4022-46e8-826b-8bf43d9e6d4c", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "c9a58552-6dac-4eb8-a312-af5aaabffa6a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 14, "description": {"string": "Refund 7326a40b-d9a8-43ef-aba9-2d52a1574dc9 of payment 98354ef7-e0b6-4742-a3be-e793cac3e089"}, "effective_at": 1798394790661276, "transaction_id": "cccf23d1-4022-46e8-826b-8bf43d9e6d4c", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:30.654624+00	\N	0	\N
cb64f33d-4cb4-4835-a28f-764e189a4577	27	PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	7	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	fd264841-9f34-4d65-8180-f3766d58241f	ledgerline.payments	98354ef7-e0b6-4742-a3be-e793cac3e089	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "REFUND_SUCCEEDED", "method": "CARD", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 2000}, "currency": "USD", "envelope": {"event_id": "cb64f33d-4cb4-4835-a28f-764e189a4577", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "RefundStatusChanged", "occurred_at": 1798394790654624, "recorded_at": 1798394790681376, "aggregate_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "aggregate_type": "PAYMENT", "correlation_id": "c9a58552-6dac-4eb8-a312-af5aaabffa6a", "schema_version": 1, "aggregate_version": 7}, "fee_minor": {"long": 88}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "refund_id": "7326a40b-d9a8-43ef-aba9-2d52a1574dc9", "attempt_id": {"string": "20f07fcd-a998-48d7-a67c-f0bd8c97ee6b"}, "payment_id": "98354ef7-e0b6-4742-a3be-e793cac3e089", "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "refund_status": "SUCCEEDED", "payment_status": "REFUNDED", "refund_created_at": {"long": 1798394790635954}, "external_reference": null, "payment_created_at": {"long": 1798394790468783}, "from_payment_status": "CAPTURED", "payment_amount_minor": 2000, "captured_amount_minor": {"long": 2000}, "refund_transaction_id": {"string": "cccf23d1-4022-46e8-826b-8bf43d9e6d4c"}, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.654624+00	\N	0	\N
4347d72c-3df2-41e8-992d-c8c727a1c063	28	PAYMENT	9e31a889-b640-4bcc-97e5-cfb618fdef8d	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	d3466b45-afe7-4f6c-835b-9ec2cfde011c	ledgerline.payments	9e31a889-b640-4bcc-97e5-cfb618fdef8d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4347d72c-3df2-41e8-992d-c8c727a1c063", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790722866, "recorded_at": 1798394790731031, "aggregate_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "aggregate_type": "PAYMENT", "correlation_id": "3710332b-23ce-4afa-96bb-b5ae12045516", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798394790722866}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:30.722866+00	\N	0	\N
628024a9-c3fe-4ff0-82c8-1c027c61a1c3	70	INBOUND_FILE	287b5666-59ba-42f2-9773-8b6985c51f31	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	aaafc7e1-8684-4203-a097-8a5be6220c3a	ledgerline.reconciliation	287b5666-59ba-42f2-9773-8b6985c51f31	InboundFileIngested	com.ledgerline.events.v1.InboundFileIngested	{"kind": "PAYOUT_STATUS", "sha256": "52ad357ad907270fff32c469b5b7d6b9920dc63c0f5b83d5288394e3d2060304", "source": "SIMBANK", "status": "RECONCILED", "file_id": "287b5666-59ba-42f2-9773-8b6985c51f31", "currency": {"string": "USD"}, "envelope": {"event_id": "628024a9-c3fe-4ff0-82c8-1c027c61a1c3", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "InboundFileIngested", "occurred_at": 1798394794224700, "recorded_at": 1798394794230437, "aggregate_id": "287b5666-59ba-42f2-9773-8b6985c51f31", "aggregate_type": "INBOUND_FILE", "correlation_id": "7e3fca8a-367b-4535-baab-d78fb1061068", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "line_count": {"int": 1}, "occurred_at": 1798394794224700, "breaks_opened": {"int": 0}, "business_date": {"int": 20816}, "reject_reason": null, "matched_line_count": {"int": 1}}	2026-12-27 18:06:34.219051+00	\N	0	\N
75da952e-19d7-424a-a2c9-87cb14a1f060	29	PAYMENT	9e31a889-b640-4bcc-97e5-cfb618fdef8d	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	78e5697e-41a1-4ea6-9a93-82a744923325	ledgerline.payments	9e31a889-b640-4bcc-97e5-cfb618fdef8d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "75da952e-19d7-424a-a2c9-87cb14a1f060", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790722866, "recorded_at": 1798394790740580, "aggregate_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "aggregate_type": "PAYMENT", "correlation_id": "3710332b-23ce-4afa-96bb-b5ae12045516", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZING", "attempt_id": {"string": "58c8a1ce-2ac9-4fe3-a346-eac0f5c88396"}, "payment_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798394790722866}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.722866+00	\N	0	\N
7f5f84c5-3165-4bcc-8003-24bb4888b46b	30	PAYMENT	9e31a889-b640-4bcc-97e5-cfb618fdef8d	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	e06ade9a-3fe2-4522-8cd7-015591223883	ledgerline.payments	9e31a889-b640-4bcc-97e5-cfb618fdef8d	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "7f5f84c5-3165-4bcc-8003-24bb4888b46b", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790750728, "recorded_at": 1798394790759370, "aggregate_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "aggregate_type": "PAYMENT", "correlation_id": "3710332b-23ce-4afa-96bb-b5ae12045516", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZED", "attempt_id": {"string": "58c8a1ce-2ac9-4fe3-a346-eac0f5c88396"}, "payment_id": "9e31a889-b640-4bcc-97e5-cfb618fdef8d", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 5000, "external_reference": null, "payment_created_at": {"long": 1798394790722866}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.750728+00	\N	0	\N
4b98491a-6edc-4846-9d58-525ff80e41b1	34	PAYMENT	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	00806abf-7ec5-434c-a0aa-104dfc3aa3dc	ledgerline.payments	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4b98491a-6edc-4846-9d58-525ff80e41b1", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790906498, "recorded_at": 1798394790914544, "aggregate_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "aggregate_type": "PAYMENT", "correlation_id": "24f28f98-a9ad-4382-8ea9-5a8174f60193", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798394790906498}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:30.906498+00	\N	0	\N
34981324-37a3-4bc0-b75e-9d0cc95ad0c9	35	PAYMENT	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	6fce93f8-f93b-472f-b2d7-9f3885309dba	ledgerline.payments	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "34981324-37a3-4bc0-b75e-9d0cc95ad0c9", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790906498, "recorded_at": 1798394790924741, "aggregate_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "aggregate_type": "PAYMENT", "correlation_id": "24f28f98-a9ad-4382-8ea9-5a8174f60193", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZING", "attempt_id": {"string": "f82b5273-e1a2-49a4-ab14-c0db42786409"}, "payment_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798394790906498}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.906498+00	\N	0	\N
490e7966-862f-416b-9c09-4f467647fccc	36	PAYMENT	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	87401d97-9f1d-4cb1-9edd-a4085042c22f	ledgerline.payments	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "490e7966-862f-416b-9c09-4f467647fccc", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790933326, "recorded_at": 1798394790940546, "aggregate_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "aggregate_type": "PAYMENT", "correlation_id": "24f28f98-a9ad-4382-8ea9-5a8174f60193", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZED", "attempt_id": {"string": "f82b5273-e1a2-49a4-ab14-c0db42786409"}, "payment_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798394790906498}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.933326+00	\N	0	\N
2703de69-5b36-4a5e-b5d5-a1f76372815d	37	PAYMENT	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	4	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	8f84247a-b901-4060-bdfc-c7fe08bb5069	ledgerline.payments	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "2703de69-5b36-4a5e-b5d5-a1f76372815d", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394790983573, "recorded_at": 1798394790992041, "aggregate_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "aggregate_type": "PAYMENT", "correlation_id": "3d5d9b54-1b7d-47d4-8f99-f7ae1b8d9f23", "schema_version": 1, "aggregate_version": 4}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CANCELING", "attempt_id": {"string": "b3fe778c-26ef-44de-9bb1-07cafe2c1963"}, "payment_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798394790906498}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:30.983573+00	\N	0	\N
290482ea-092d-48a0-a0ee-6b86c81679c1	38	PAYMENT	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	5	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	554ea25a-7a73-47ee-8f18-ac4c9d9ffb55	ledgerline.payments	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CANCEL_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "290482ea-092d-48a0-a0ee-6b86c81679c1", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791000797, "recorded_at": 1798394791006636, "aggregate_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "aggregate_type": "PAYMENT", "correlation_id": "3d5d9b54-1b7d-47d4-8f99-f7ae1b8d9f23", "schema_version": 1, "aggregate_version": 5}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CANCELED", "attempt_id": {"string": "b3fe778c-26ef-44de-9bb1-07cafe2c1963"}, "payment_id": "73faeb00-ceb2-4b44-8768-4bdfbdf65d93", "from_status": {"string": "CANCELING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 1500, "external_reference": null, "payment_created_at": {"long": 1798394790906498}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:31.000797+00	\N	0	\N
6a33d914-4ce4-45e1-9e72-50950fcb8a0b	39	PAYMENT	d0b2867b-95c8-4868-aa86-2f6dc76e38df	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	1d2ff725-9e95-4e8e-9991-de682f82fb62	ledgerline.payments	d0b2867b-95c8-4868-aa86-2f6dc76e38df	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "6a33d914-4ce4-45e1-9e72-50950fcb8a0b", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791045914, "recorded_at": 1798394791052219, "aggregate_id": "d0b2867b-95c8-4868-aa86-2f6dc76e38df", "aggregate_type": "PAYMENT", "correlation_id": "5cf62248-5d81-4ffc-8275-0b36c238cd09", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "d0b2867b-95c8-4868-aa86-2f6dc76e38df", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798394791045914}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.045914+00	\N	0	\N
2742510a-505a-4179-ab60-de586290efbd	40	PAYMENT	d0b2867b-95c8-4868-aa86-2f6dc76e38df	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	49604a96-e4f9-428b-9528-229d0c7157ef	ledgerline.payments	d0b2867b-95c8-4868-aa86-2f6dc76e38df	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "2742510a-505a-4179-ab60-de586290efbd", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791045914, "recorded_at": 1798394791062148, "aggregate_id": "d0b2867b-95c8-4868-aa86-2f6dc76e38df", "aggregate_type": "PAYMENT", "correlation_id": "5cf62248-5d81-4ffc-8275-0b36c238cd09", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZING", "attempt_id": {"string": "2173369d-d3d2-4737-9e8d-c8a0a1608598"}, "payment_id": "d0b2867b-95c8-4868-aa86-2f6dc76e38df", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798394791045914}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:31.045914+00	\N	0	\N
734f0ebb-cf93-4377-bf31-ef00ccffb178	41	PAYMENT	d0b2867b-95c8-4868-aa86-2f6dc76e38df	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	26ab0b4b-ab17-40a0-8b99-52838d9fc9ee	ledgerline.payments	d0b2867b-95c8-4868-aa86-2f6dc76e38df	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SUCCEEDED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "734f0ebb-cf93-4377-bf31-ef00ccffb178", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791070119, "recorded_at": 1798394791078524, "aggregate_id": "d0b2867b-95c8-4868-aa86-2f6dc76e38df", "aggregate_type": "PAYMENT", "correlation_id": "5cf62248-5d81-4ffc-8275-0b36c238cd09", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZED", "attempt_id": {"string": "2173369d-d3d2-4737-9e8d-c8a0a1608598"}, "payment_id": "d0b2867b-95c8-4868-aa86-2f6dc76e38df", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 6000, "external_reference": null, "payment_created_at": {"long": 1798394791045914}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:31.070119+00	\N	0	\N
90b44a7a-7c90-4e0f-810b-fb6745a062f3	42	PAYMENT	812a9935-9b37-469d-9123-6452ebe28a6e	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	28940c19-607c-4e03-a154-5d2cce2e44ef	ledgerline.payments	812a9935-9b37-469d-9123-6452ebe28a6e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "90b44a7a-7c90-4e0f-810b-fb6745a062f3", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791119800, "recorded_at": 1798394791127164, "aggregate_id": "812a9935-9b37-469d-9123-6452ebe28a6e", "aggregate_type": "PAYMENT", "correlation_id": "1a2fea6c-c662-4192-8c0d-dd59453c9822", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "812a9935-9b37-469d-9123-6452ebe28a6e", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394791119800}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.1198+00	\N	0	\N
81f534ae-770e-4d98-b8f9-95be6dc33a8a	43	PAYMENT	812a9935-9b37-469d-9123-6452ebe28a6e	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	e7a7c19b-3bd4-4084-9a27-7ba4ff09bc2d	ledgerline.payments	812a9935-9b37-469d-9123-6452ebe28a6e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_SENT", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "81f534ae-770e-4d98-b8f9-95be6dc33a8a", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791119800, "recorded_at": 1798394791137863, "aggregate_id": "812a9935-9b37-469d-9123-6452ebe28a6e", "aggregate_type": "PAYMENT", "correlation_id": "1a2fea6c-c662-4192-8c0d-dd59453c9822", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZING", "attempt_id": {"string": "376ef30b-a95c-4e27-9da1-9a0881c33017"}, "payment_id": "812a9935-9b37-469d-9123-6452ebe28a6e", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394791119800}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:31.1198+00	\N	0	\N
54ea9d75-16f1-4fdd-9c3b-0b65609e4542	44	PAYMENT	812a9935-9b37-469d-9123-6452ebe28a6e	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	404e61a3-8afc-4214-9b35-5e70be24c439	ledgerline.payments	812a9935-9b37-469d-9123-6452ebe28a6e	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "AUTHORIZE_DECLINED", "method": "CARD", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "54ea9d75-16f1-4fdd-9c3b-0b65609e4542", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791147533, "recorded_at": 1798394791156624, "aggregate_id": "812a9935-9b37-469d-9123-6452ebe28a6e", "aggregate_type": "PAYMENT", "correlation_id": "1a2fea6c-c662-4192-8c0d-dd59453c9822", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "DECLINED", "attempt_id": {"string": "376ef30b-a95c-4e27-9da1-9a0881c33017"}, "payment_id": "812a9935-9b37-469d-9123-6452ebe28a6e", "from_status": {"string": "AUTHORIZING"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 2000, "external_reference": null, "payment_created_at": {"long": 1798394791119800}, "captured_amount_minor": null, "processor_integration_code": {"string": "SIM-A"}}	2026-12-27 18:06:31.147533+00	\N	0	\N
60d72a2d-31ed-44f9-b230-e967eb81ebe8	50	LEDGER_TRANSACTION	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	ledgerline.ledger.transactions	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "REFUND", "reason": null, "entries": [{"currency": "USD", "entry_id": "9129eda3-3223-48cc-b2a2-f3d6631c7d35", "direction": "DEBIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 1000, "account_version": 10}, {"currency": "USD", "entry_id": "64f0b42c-9968-45ed-ab9c-1684be401d5b", "direction": "CREDIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 1000, "account_version": 15}], "envelope": {"event_id": "60d72a2d-31ed-44f9-b230-e967eb81ebe8", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394791356949, "recorded_at": 1798394791366852, "aggregate_id": "569e29f8-dab6-4ff8-8cba-28090cc0a0b5", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "42532a61-a395-4c81-8d66-9c0b06bdc3ab", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 19, "description": {"string": "Refund bcc90a9b-37d3-4eed-944a-4a9e6316d61a of payment 785aba30-cdb1-4d24-bc39-eaa8cc1b1e30"}, "effective_at": 1798394791356949, "transaction_id": "569e29f8-dab6-4ff8-8cba-28090cc0a0b5", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:31.350563+00	\N	0	\N
bb0732b5-8f55-4174-b811-0cd223276770	51	PAYMENT	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	4	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	b10c4744-3d73-4497-96b7-577d0af250f8	ledgerline.payments	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	RefundStatusChanged	com.ledgerline.events.v1.RefundStatusChanged	{"cause": "WALLET_REFUND_SUCCEEDED", "method": "WALLET", "reason": "customer request", "refunds": {"count": 1, "reserved_minor": 0, "succeeded_minor": 1000}, "currency": "USD", "envelope": {"event_id": "bb0732b5-8f55-4174-b811-0cd223276770", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "RefundStatusChanged", "occurred_at": 1798394791350563, "recorded_at": 1798394791375097, "aggregate_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "aggregate_type": "PAYMENT", "correlation_id": "42532a61-a395-4c81-8d66-9c0b06bdc3ab", "schema_version": 1, "aggregate_version": 4}, "fee_minor": {"long": 146}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "refund_id": "bcc90a9b-37d3-4eed-944a-4a9e6316d61a", "attempt_id": null, "payment_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 1000, "refund_status": "SUCCEEDED", "payment_status": "PARTIALLY_REFUNDED", "refund_created_at": {"long": 1798394791352378}, "external_reference": null, "payment_created_at": {"long": 1798394791201859}, "from_payment_status": "CAPTURED", "payment_amount_minor": 4000, "captured_amount_minor": {"long": 4000}, "refund_transaction_id": {"string": "569e29f8-dab6-4ff8-8cba-28090cc0a0b5"}, "processor_integration_code": null}	2026-12-27 18:06:31.350563+00	\N	0	\N
2630bb1a-7df2-4279-90d4-29b5ee6524a3	46	PAYMENT	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	25a290d9-8fb8-4d2f-ae79-76424f197db0	ledgerline.payments	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "2630bb1a-7df2-4279-90d4-29b5ee6524a3", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791201859, "recorded_at": 1798394791236315, "aggregate_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "aggregate_type": "PAYMENT", "correlation_id": "452479dc-3ab4-4009-a4dd-9c06b39d0cb4", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798394791201859}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.201859+00	\N	0	\N
7e92b7ff-4ff0-4ddb-9e1c-dd55fb5007bc	47	LEDGER_TRANSACTION	17ab38ab-2912-4992-a872-1b128b451834	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	17ab38ab-2912-4992-a872-1b128b451834	ledgerline.ledger.transactions	17ab38ab-2912-4992-a872-1b128b451834	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "HOLD_CAPTURE", "reason": null, "entries": [{"currency": "USD", "entry_id": "57e70907-4c8e-4357-a12f-64d956206e88", "direction": "DEBIT", "account_id": "d650a269-df85-44a9-9696-9603c1c36c67", "amount_minor": 4000, "account_version": 14}, {"currency": "USD", "entry_id": "b0df6230-53c4-420d-bae7-6b9dd5dd00d6", "direction": "CREDIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 4000, "account_version": 8}], "envelope": {"event_id": "7e92b7ff-4ff0-4ddb-9e1c-dd55fb5007bc", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394791252468, "recorded_at": 1798394791271882, "aggregate_id": "17ab38ab-2912-4992-a872-1b128b451834", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "452479dc-3ab4-4009-a4dd-9c06b39d0cb4", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 17, "description": {"string": "Capture of hold fec6f3e1-b6ec-41d8-8269-44c65bc95167"}, "effective_at": 1798394791252468, "transaction_id": "17ab38ab-2912-4992-a872-1b128b451834", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:31.242816+00	\N	0	\N
be82c99e-715e-44d0-a504-dd1a7addace2	48	LEDGER_TRANSACTION	05a7c235-6f96-41a0-998c-d844cd6e05a5	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	05a7c235-6f96-41a0-998c-d844cd6e05a5	ledgerline.ledger.transactions	05a7c235-6f96-41a0-998c-d844cd6e05a5	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYMENT_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "430234fe-387b-4604-a8a0-78b1a5c746e5", "direction": "DEBIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 146, "account_version": 9}, {"currency": "USD", "entry_id": "4b08713d-4eeb-4e7a-a954-caa1de1edaef", "direction": "CREDIT", "account_id": "fd04abf2-63cf-4f61-b5e5-b429e77ff1e4", "amount_minor": 146, "account_version": 4}], "envelope": {"event_id": "be82c99e-715e-44d0-a504-dd1a7addace2", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394791246054, "recorded_at": 1798394791296330, "aggregate_id": "05a7c235-6f96-41a0-998c-d844cd6e05a5", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "452479dc-3ab4-4009-a4dd-9c06b39d0cb4", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 18, "description": {"string": "Fee of hold capture fec6f3e1-b6ec-41d8-8269-44c65bc95167"}, "effective_at": 1798394791246054, "transaction_id": "05a7c235-6f96-41a0-998c-d844cd6e05a5", "external_reference": null, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:31.242816+00	\N	0	\N
8c64eb46-b960-4b2d-814f-5a8cf72aacca	49	PAYMENT	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	2f9d9644-cd98-4885-891e-1b4d1a4c4963	ledgerline.payments	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_CAPTURED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "8c64eb46-b960-4b2d-814f-5a8cf72aacca", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791242816, "recorded_at": 1798394791303188, "aggregate_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "aggregate_type": "PAYMENT", "correlation_id": "452479dc-3ab4-4009-a4dd-9c06b39d0cb4", "schema_version": 1, "aggregate_version": 3}, "fee_minor": {"long": 146}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CAPTURED", "attempt_id": null, "payment_id": "785aba30-cdb1-4d24-bc39-eaa8cc1b1e30", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 4000, "external_reference": null, "payment_created_at": {"long": 1798394791201859}, "captured_amount_minor": {"long": 4000}, "processor_integration_code": null}	2026-12-27 18:06:31.242816+00	\N	0	\N
5ce8ef77-02b9-4ce1-857f-805c715587d5	52	PAYMENT	c60bba68-a1b5-42b5-9d30-4ad562c3c003	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	465a45d2-b73e-48c8-b0d6-d28379587087	ledgerline.payments	c60bba68-a1b5-42b5-9d30-4ad562c3c003	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "5ce8ef77-02b9-4ce1-857f-805c715587d5", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791416008, "recorded_at": 1798394791423108, "aggregate_id": "c60bba68-a1b5-42b5-9d30-4ad562c3c003", "aggregate_type": "PAYMENT", "correlation_id": "c8d26f37-ad6f-4970-92ac-cede65e382dd", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "c60bba68-a1b5-42b5-9d30-4ad562c3c003", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798394791416008}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.416008+00	\N	0	\N
c5ec6642-0a68-4d33-b5ca-5c007cccb7d2	53	PAYMENT	c60bba68-a1b5-42b5-9d30-4ad562c3c003	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	e6989884-f79c-437c-8988-b8ca8935c481	ledgerline.payments	c60bba68-a1b5-42b5-9d30-4ad562c3c003	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "c5ec6642-0a68-4d33-b5ca-5c007cccb7d2", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791416008, "recorded_at": 1798394791444496, "aggregate_id": "c60bba68-a1b5-42b5-9d30-4ad562c3c003", "aggregate_type": "PAYMENT", "correlation_id": "c8d26f37-ad6f-4970-92ac-cede65e382dd", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "c60bba68-a1b5-42b5-9d30-4ad562c3c003", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 800, "external_reference": null, "payment_created_at": {"long": 1798394791416008}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.416008+00	\N	0	\N
4488a6d1-61fe-4f31-9eb3-fda25196d2ba	54	PAYMENT	e7a24acb-bdbe-410f-afbe-296c08fd10df	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	17f6db95-a873-46e1-ba1a-5f64d31b3d7c	ledgerline.payments	e7a24acb-bdbe-410f-afbe-296c08fd10df	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "CREATED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "4488a6d1-61fe-4f31-9eb3-fda25196d2ba", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791480656, "recorded_at": 1798394791489213, "aggregate_id": "e7a24acb-bdbe-410f-afbe-296c08fd10df", "aggregate_type": "PAYMENT", "correlation_id": "8982fe99-fb2f-42a6-a56a-20e02723f02e", "schema_version": 1, "aggregate_version": 1}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CREATED", "attempt_id": null, "payment_id": "e7a24acb-bdbe-410f-afbe-296c08fd10df", "from_status": null, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798394791480656}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.480656+00	\N	0	\N
2251f1ee-1161-4eb8-a697-2dbedaa57a6c	55	PAYMENT	e7a24acb-bdbe-410f-afbe-296c08fd10df	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	9c20fc4f-cb65-4b06-94c5-46517a0d01de	ledgerline.payments	e7a24acb-bdbe-410f-afbe-296c08fd10df	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_AUTHORIZED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "2251f1ee-1161-4eb8-a697-2dbedaa57a6c", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791480656, "recorded_at": 1798394791510246, "aggregate_id": "e7a24acb-bdbe-410f-afbe-296c08fd10df", "aggregate_type": "PAYMENT", "correlation_id": "8982fe99-fb2f-42a6-a56a-20e02723f02e", "schema_version": 1, "aggregate_version": 2}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "AUTHORIZED", "attempt_id": null, "payment_id": "e7a24acb-bdbe-410f-afbe-296c08fd10df", "from_status": {"string": "CREATED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798394791480656}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.480656+00	\N	0	\N
f2b64ec0-460e-48b1-bcd7-21c78a440cfe	57	LEDGER_TRANSACTION	c37410ad-4ab0-4c66-951e-691afb3aa889	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	c37410ad-4ab0-4c66-951e-691afb3aa889	ledgerline.ledger.transactions	c37410ad-4ab0-4c66-951e-691afb3aa889	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "SETTLEMENT", "reason": null, "entries": [{"currency": "USD", "entry_id": "b3d9589b-1c48-4d04-abca-fa6274f2edc2", "direction": "CREDIT", "account_id": "bbea8371-a57d-4e15-8396-32d7b9b0d267", "amount_minor": 10500, "account_version": 6}, {"currency": "USD", "entry_id": "7e5fc001-6f9d-47af-92db-738ab2a4e1dc", "direction": "DEBIT", "account_id": "cfcdd58a-525e-431c-841d-27e6c74e4606", "amount_minor": 10238, "account_version": 1}, {"currency": "USD", "entry_id": "ba3fa456-81bd-455a-a28f-400e3d05ecf3", "direction": "DEBIT", "account_id": "9d220a4b-d345-44bd-b3ca-e1a315fa8162", "amount_minor": 262, "account_version": 1}], "envelope": {"event_id": "f2b64ec0-460e-48b1-bcd7-21c78a440cfe", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394793456568, "recorded_at": 1798394793465149, "aggregate_id": "c37410ad-4ab0-4c66-951e-691afb3aa889", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "e90acb6b-7bf7-4175-871d-d2b3a57fe0e9", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 22, "description": {"string": "Settlement SIM-A USD 2026-12-28"}, "effective_at": 1798394793456568, "transaction_id": "c37410ad-4ab0-4c66-951e-691afb3aa889", "external_reference": {"string": "settlement:66b8ace1-ef44-4c1b-9392-53694bed5636"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:33.440744+00	\N	0	\N
14a30b7b-9eb2-4530-a1c6-05680fe6a473	58	SETTLEMENT_BATCH	66b8ace1-ef44-4c1b-9392-53694bed5636	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	settlement_batches	66b8ace1-ef44-4c1b-9392-53694bed5636	ledgerline.settlement	66b8ace1-ef44-4c1b-9392-53694bed5636	SettlementBatchClosed	com.ledgerline.events.v1.SettlementBatchClosed	{"batch_id": "66b8ace1-ef44-4c1b-9392-53694bed5636", "currency": "USD", "envelope": {"event_id": "14a30b7b-9eb2-4530-a1c6-05680fe6a473", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "SettlementBatchClosed", "occurred_at": 1798394793456568, "recorded_at": 1798394793472611, "aggregate_id": "66b8ace1-ef44-4c1b-9392-53694bed5636", "aggregate_type": "SETTLEMENT_BATCH", "correlation_id": "d2c6c7d9-8f67-477c-b02e-2c9a4d8b8721", "schema_version": 1, "aggregate_version": 1}, "closed_at": 1798394793456568, "closed_by": "00000000-0000-0000-0000-000000000000", "fee_minor": 262, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "net_minor": 10238, "item_count": 5, "gross_minor": 10500, "processor_id": "d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6", "late_item_count": 0, "settlement_date": 20815, "integration_code": "SIM-A", "settlement_transaction_id": {"string": "c37410ad-4ab0-4c66-951e-691afb3aa889"}}	2026-12-27 18:06:33.440744+00	\N	0	\N
61b4749d-95d7-45f4-a06e-32e84b7ce1ce	56	PAYMENT	e7a24acb-bdbe-410f-afbe-296c08fd10df	3	b8d499ec-541b-4798-b1e4-ddc98812df1a	payment_events	a2969b9e-1d48-41a6-8df0-68056bfe8280	ledgerline.payments	e7a24acb-bdbe-410f-afbe-296c08fd10df	PaymentStatusChanged	com.ledgerline.events.v1.PaymentStatusChanged	{"cause": "WALLET_HOLD_RELEASED", "method": "WALLET", "refunds": {"count": 0, "reserved_minor": 0, "succeeded_minor": 0}, "currency": "USD", "envelope": {"event_id": "61b4749d-95d7-45f4-a06e-32e84b7ce1ce", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PaymentStatusChanged", "occurred_at": 1798394791549145, "recorded_at": 1798394791564780, "aggregate_id": "e7a24acb-bdbe-410f-afbe-296c08fd10df", "aggregate_type": "PAYMENT", "correlation_id": "f5faa417-68cb-4f49-90a2-8388a3b33bfe", "schema_version": 1, "aggregate_version": 3}, "fee_minor": null, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "principal": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "to_status": "CANCELED", "attempt_id": null, "payment_id": "e7a24acb-bdbe-410f-afbe-296c08fd10df", "from_status": {"string": "AUTHORIZED"}, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "amount_minor": 600, "external_reference": null, "payment_created_at": {"long": 1798394791480656}, "captured_amount_minor": null, "processor_integration_code": null}	2026-12-27 18:06:31.549145+00	\N	0	\N
b1ea7e49-ba3d-4339-9a12-80edf35892ae	59	LEDGER_TRANSACTION	0ae76d0b-4010-4cda-a919-c3966c855d3c	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	0ae76d0b-4010-4cda-a919-c3966c855d3c	ledgerline.ledger.transactions	0ae76d0b-4010-4cda-a919-c3966c855d3c	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT", "reason": null, "entries": [{"currency": "USD", "entry_id": "1bc4dabe-4b16-4f78-a48e-1b394a426019", "direction": "DEBIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 12814, "account_version": 14}, {"currency": "USD", "entry_id": "a7083c4f-e1cc-4912-b8c8-034a941d396a", "direction": "CREDIT", "account_id": "76ec2a26-9ef9-4b19-a1f9-5c79890ecef1", "amount_minor": 12814, "account_version": 1}], "envelope": {"event_id": "b1ea7e49-ba3d-4339-9a12-80edf35892ae", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394793576505, "recorded_at": 1798394793584369, "aggregate_id": "0ae76d0b-4010-4cda-a919-c3966c855d3c", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "7b5ab0f5-d153-4e4a-8d90-5f23c021d44a", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 23, "description": {"string": "Payout to merchant M1 for 2026-12-28"}, "effective_at": 1798394793576505, "transaction_id": "0ae76d0b-4010-4cda-a919-c3966c855d3c", "external_reference": {"string": "payout:b52409c2-8a65-44d0-9254-37f79f17ade8"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:33.551229+00	\N	0	\N
dd4a36a3-aba1-4de3-a71e-6ebbb27ee5cc	60	PAYOUT	b52409c2-8a65-44d0-9254-37f79f17ade8	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payout_events	558b660b-21f6-49ea-b242-b634e291fa94	ledgerline.payouts	b52409c2-8a65-44d0-9254-37f79f17ade8	PayoutCreated	com.ledgerline.events.v1.PayoutCreated	{"currency": "USD", "envelope": {"event_id": "dd4a36a3-aba1-4de3-a71e-6ebbb27ee5cc", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PayoutCreated", "occurred_at": 1798394793576505, "recorded_at": 1798394793614706, "aggregate_id": "b52409c2-8a65-44d0-9254-37f79f17ade8", "aggregate_type": "PAYOUT", "correlation_id": "fe7a2aa6-6f72-43dc-8e3d-779ac1ee6857", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "payout_id": "b52409c2-8a65-44d0-9254-37f79f17ade8", "item_count": 8, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "payout_date": 20815, "amount_minor": 12814, "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "0ae76d0b-4010-4cda-a919-c3966c855d3c"}	2026-12-27 18:06:33.551229+00	\N	0	\N
95c7b516-5558-48a5-bb2f-b00c67e63396	61	PAYOUT	b52409c2-8a65-44d0-9254-37f79f17ade8	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payout_events	717c04a2-21ce-4288-a464-c31cc7ba5b3e	ledgerline.payouts	b52409c2-8a65-44d0-9254-37f79f17ade8	PayoutSubmitted	com.ledgerline.events.v1.PayoutSubmitted	{"currency": "USD", "envelope": {"event_id": "95c7b516-5558-48a5-bb2f-b00c67e63396", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PayoutSubmitted", "occurred_at": 1798394793646469, "recorded_at": 1798394793655402, "aggregate_id": "b52409c2-8a65-44d0-9254-37f79f17ade8", "aggregate_type": "PAYOUT", "correlation_id": "e901162b-f01f-4688-83c7-b77f1a87d4b6", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "payout_id": "b52409c2-8a65-44d0-9254-37f79f17ade8", "item_count": 8, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "payout_date": 20815, "amount_minor": 12814, "submitted_at": 1798394793646469, "payout_file_id": "9b7948b8-4bf5-354a-b790-a417377b052e", "destination_last4": "4242", "expected_arrival_date": 20816, "payout_transaction_id": "0ae76d0b-4010-4cda-a919-c3966c855d3c"}	2026-12-27 18:06:33.635731+00	\N	0	\N
6887e21c-c4a9-403b-8955-e72716f719fb	62	LEDGER_TRANSACTION	3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70	ledgerline.ledger.transactions	3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT_REVERSAL", "reason": null, "entries": [{"currency": "USD", "entry_id": "96681c55-4dd8-458e-90fd-ce8081e82251", "direction": "CREDIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 12814, "account_version": 15}, {"currency": "USD", "entry_id": "401c0c1f-5796-45a2-a946-10ffa96ec70f", "direction": "DEBIT", "account_id": "76ec2a26-9ef9-4b19-a1f9-5c79890ecef1", "amount_minor": 12814, "account_version": 2}], "envelope": {"event_id": "6887e21c-c4a9-403b-8955-e72716f719fb", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394793696816, "recorded_at": 1798394793703570, "aggregate_id": "3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "386bccca-22fa-47e0-8340-f4f942e43100", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 24, "description": {"string": "Payout b52409c2-8a65-44d0-9254-37f79f17ade8 returned"}, "effective_at": 1798394793696816, "transaction_id": "3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70", "external_reference": {"string": "payout:b52409c2-8a65-44d0-9254-37f79f17ade8"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:33.693869+00	\N	0	\N
37e54a8d-d58b-48b5-b8f2-bd801eed30ae	64	LEDGER_TRANSACTION	51814651-ac28-43ee-8201-d7fc9f77ea74	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	51814651-ac28-43ee-8201-d7fc9f77ea74	ledgerline.ledger.transactions	51814651-ac28-43ee-8201-d7fc9f77ea74	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT", "reason": null, "entries": [{"currency": "USD", "entry_id": "455cafd9-1471-4ecb-836f-1357d45f6674", "direction": "DEBIT", "account_id": "dfa2323b-bdeb-4983-bf0a-b2cf388ab418", "amount_minor": 12814, "account_version": 16}, {"currency": "USD", "entry_id": "ddc6a87a-1773-4edb-8aee-fcb66d54297b", "direction": "CREDIT", "account_id": "76ec2a26-9ef9-4b19-a1f9-5c79890ecef1", "amount_minor": 12814, "account_version": 3}], "envelope": {"event_id": "37e54a8d-d58b-48b5-b8f2-bd801eed30ae", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394793757498, "recorded_at": 1798394793766631, "aggregate_id": "51814651-ac28-43ee-8201-d7fc9f77ea74", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "21913ab6-1d3c-4812-8b78-ed8fdeaaf5d0", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "00000000-0000-0000-0000-000000000000", "booking_seq": 25, "description": {"string": "Payout to merchant M1 for 2026-12-29"}, "effective_at": 1798394793757498, "transaction_id": "51814651-ac28-43ee-8201-d7fc9f77ea74", "external_reference": {"string": "payout:d9e0115a-2ef8-4965-978f-7fd1f803f160"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:33.74624+00	\N	0	\N
89d14ebd-c18a-4beb-9b09-f3475e89fc38	65	PAYOUT	d9e0115a-2ef8-4965-978f-7fd1f803f160	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	payout_events	159ee82b-9927-4b15-8084-b7e1d26b7c72	ledgerline.payouts	d9e0115a-2ef8-4965-978f-7fd1f803f160	PayoutCreated	com.ledgerline.events.v1.PayoutCreated	{"currency": "USD", "envelope": {"event_id": "89d14ebd-c18a-4beb-9b09-f3475e89fc38", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PayoutCreated", "occurred_at": 1798394793757498, "recorded_at": 1798394793779857, "aggregate_id": "d9e0115a-2ef8-4965-978f-7fd1f803f160", "aggregate_type": "PAYOUT", "correlation_id": "0feb3b11-a14e-4638-acdc-4690b23aae99", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "payout_id": "d9e0115a-2ef8-4965-978f-7fd1f803f160", "item_count": 8, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "payout_date": 20816, "amount_minor": 12814, "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "51814651-ac28-43ee-8201-d7fc9f77ea74"}	2026-12-27 18:06:33.74624+00	\N	0	\N
9dd9f11d-b3cd-4bff-8cc7-7a744d236dd2	66	PAYOUT	d9e0115a-2ef8-4965-978f-7fd1f803f160	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	payout_events	05b4f08a-76e6-4231-b8ec-a39bee01ec69	ledgerline.payouts	d9e0115a-2ef8-4965-978f-7fd1f803f160	PayoutSubmitted	com.ledgerline.events.v1.PayoutSubmitted	{"currency": "USD", "envelope": {"event_id": "9dd9f11d-b3cd-4bff-8cc7-7a744d236dd2", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "PayoutSubmitted", "occurred_at": 1798394793788352, "recorded_at": 1798394793792074, "aggregate_id": "d9e0115a-2ef8-4965-978f-7fd1f803f160", "aggregate_type": "PAYOUT", "correlation_id": "c2ad03fc-4aaa-48a6-b7fc-5ef1616fe80a", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "payout_id": "d9e0115a-2ef8-4965-978f-7fd1f803f160", "item_count": 8, "merchant_id": "4b2f0c85-f19a-4559-a529-4d060cba145c", "payout_date": 20816, "amount_minor": 12814, "submitted_at": 1798394793788352, "payout_file_id": "366d49fd-582c-37aa-b46d-bb4f1a771fbc", "destination_last4": "4242", "expected_arrival_date": 20817, "payout_transaction_id": "51814651-ac28-43ee-8201-d7fc9f77ea74"}	2026-12-27 18:06:33.786418+00	\N	0	\N
12b403d2-57a4-47f3-8e8a-ffdcdd266e03	68	RECONCILIATION_BREAK	341033fd-fa08-46b7-93bd-17dd087e4246	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	759aa385-19bb-40de-8297-6220a9285a3d	ledgerline.reconciliation	341033fd-fa08-46b7-93bd-17dd087e4246	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "AMOUNT_MISMATCH", "file_id": {"string": "5b11cee9-bff9-4d09-9c3a-ed3658be7e0d"}, "line_id": {"string": "ec078cff-fa36-4bb0-965e-83dc2a4cae88"}, "break_id": "341033fd-fa08-46b7-93bd-17dd087e4246", "currency": "USD", "envelope": {"event_id": "12b403d2-57a4-47f3-8e8a-ffdcdd266e03", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798394794018642, "recorded_at": 1798394794026222, "aggregate_id": "341033fd-fa08-46b7-93bd-17dd087e4246", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "b17ce573-fa86-46bb-bbd5-a1b16a106b6e", "schema_version": 1, "aggregate_version": 1}, "file_kind": "SETTLEMENT_REPORT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "opened_at": 1798394794018642, "subject_id": {"string": "f16067e3-d078-46a9-af99-17b41fad44c4"}, "actual_minor": {"long": 3577}, "subject_type": "SETTLEMENT_ITEM", "expected_minor": {"long": 3500}, "rule_set_version": "recon-2"}	2026-12-27 18:06:33.990531+00	\N	0	\N
35fce808-26f3-4801-8b64-4aef979d1b05	69	INBOUND_FILE	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	2b855560-fc6a-405c-83ca-cabc6c14a999	ledgerline.reconciliation	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	InboundFileIngested	com.ledgerline.events.v1.InboundFileIngested	{"kind": "SETTLEMENT_REPORT", "sha256": "a1a071ba7d37cdf9ca0e642651a43b6e3e3960f78c9fadb3a45aac113004b24c", "source": "SIM-A", "status": "RECONCILED", "file_id": "5b11cee9-bff9-4d09-9c3a-ed3658be7e0d", "currency": {"string": "USD"}, "envelope": {"event_id": "35fce808-26f3-4801-8b64-4aef979d1b05", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "InboundFileIngested", "occurred_at": 1798394794042839, "recorded_at": 1798394794049517, "aggregate_id": "5b11cee9-bff9-4d09-9c3a-ed3658be7e0d", "aggregate_type": "INBOUND_FILE", "correlation_id": "b17ce573-fa86-46bb-bbd5-a1b16a106b6e", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "line_count": {"int": 5}, "occurred_at": 1798394794042839, "breaks_opened": {"int": 1}, "business_date": {"int": 20815}, "reject_reason": null, "matched_line_count": {"int": 4}}	2026-12-27 18:06:33.990531+00	\N	0	\N
e71e010d-9e03-47b1-a4a0-ccb5504c0963	75	APPROVAL_REQUEST	7c5d7460-92dd-4e71-8165-642468a32b8f	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	approval_events	a9681e02-9b07-4d91-a845-5098ed4dd991	ledgerline.approvals	7c5d7460-92dd-4e71-8165-642468a32b8f	ApprovalRequested	com.ledgerline.events.v1.ApprovalRequested	{"action": "MANUAL_MATCH", "reason": "deposit identified", "break_id": {"string": "56643cda-b1a1-4e82-849a-89b58f90cd66"}, "envelope": {"event_id": "e71e010d-9e03-47b1-a4a0-ccb5504c0963", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ApprovalRequested", "occurred_at": 1798394794567638, "recorded_at": 1798394794585194, "aggregate_id": "7c5d7460-92dd-4e71-8165-642468a32b8f", "aggregate_type": "APPROVAL_REQUEST", "correlation_id": "e813a376-c284-4605-b002-dc27170e2064", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "expires_at": 1798653994567638, "candidate_id": {"string": "73ab37dd-ee77-49c0-9b51-a244b48532c8"}, "requested_at": 1798394794567638, "requested_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "rule_set_version": {"string": "recon-2"}, "approval_request_id": "7c5d7460-92dd-4e71-8165-642468a32b8f"}	2026-12-27 18:06:34.564987+00	\N	0	\N
4c160152-284f-4bba-8c0d-c4f2022cf26e	71	RECONCILIATION_BREAK	56643cda-b1a1-4e82-849a-89b58f90cd66	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	517ad7f8-f9a1-4ca2-839d-5e563715bc7b	ledgerline.reconciliation	56643cda-b1a1-4e82-849a-89b58f90cd66	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "AMBIGUOUS_MATCH", "file_id": {"string": "f9d4e081-03a3-4c83-9dfb-9ea117385576"}, "line_id": {"string": "c6640be8-5352-4813-a02d-0867335b473e"}, "break_id": "56643cda-b1a1-4e82-849a-89b58f90cd66", "currency": "USD", "envelope": {"event_id": "4c160152-284f-4bba-8c0d-c4f2022cf26e", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798394794459234, "recorded_at": 1798394794463045, "aggregate_id": "56643cda-b1a1-4e82-849a-89b58f90cd66", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "b205363d-1770-4a86-be7f-f6370bdce9c1", "schema_version": 1, "aggregate_version": 1}, "file_kind": "BANK_STATEMENT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "opened_at": 1798394794459234, "subject_id": {"string": "c6640be8-5352-4813-a02d-0867335b473e"}, "actual_minor": {"long": 10238}, "subject_type": "STATEMENT_LINE", "expected_minor": null, "rule_set_version": "recon-2"}	2026-12-27 18:06:34.43867+00	\N	0	\N
76094edb-8b52-4008-840f-c8a8abd6c356	72	RECONCILIATION_BREAK	5c64bc0d-920b-45ed-850c-c442cc15da07	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	a8266df6-4d0a-4a6c-960b-273fcb45119e	ledgerline.reconciliation	5c64bc0d-920b-45ed-850c-c442cc15da07	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "AMBIGUOUS_MATCH", "file_id": {"string": "f9d4e081-03a3-4c83-9dfb-9ea117385576"}, "line_id": {"string": "d394fce5-1c20-4e74-8afc-50f0f53729bb"}, "break_id": "5c64bc0d-920b-45ed-850c-c442cc15da07", "currency": "USD", "envelope": {"event_id": "76094edb-8b52-4008-840f-c8a8abd6c356", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798394794469619, "recorded_at": 1798394794473011, "aggregate_id": "5c64bc0d-920b-45ed-850c-c442cc15da07", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "b205363d-1770-4a86-be7f-f6370bdce9c1", "schema_version": 1, "aggregate_version": 1}, "file_kind": "BANK_STATEMENT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "opened_at": 1798394794469619, "subject_id": {"string": "d394fce5-1c20-4e74-8afc-50f0f53729bb"}, "actual_minor": {"long": 10238}, "subject_type": "STATEMENT_LINE", "expected_minor": null, "rule_set_version": "recon-2"}	2026-12-27 18:06:34.43867+00	\N	0	\N
8e75b3c9-573a-4fb1-b731-0ed3c597be5c	73	RECONCILIATION_BREAK	ae029bf2-751c-47d5-ac07-b07a5e425135	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	f9f65cc0-dcaf-4f8b-97a0-ca7d2502962e	ledgerline.reconciliation	ae029bf2-751c-47d5-ac07-b07a5e425135	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "CASH_BALANCE_DIFFERENCE", "file_id": {"string": "f9d4e081-03a3-4c83-9dfb-9ea117385576"}, "line_id": null, "break_id": "ae029bf2-751c-47d5-ac07-b07a5e425135", "currency": "USD", "envelope": {"event_id": "8e75b3c9-573a-4fb1-b731-0ed3c597be5c", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798394794482050, "recorded_at": 1798394794484643, "aggregate_id": "ae029bf2-751c-47d5-ac07-b07a5e425135", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "b205363d-1770-4a86-be7f-f6370bdce9c1", "schema_version": 1, "aggregate_version": 1}, "file_kind": "BANK_STATEMENT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "opened_at": 1798394794482050, "subject_id": null, "actual_minor": {"long": 172976}, "subject_type": "BANK_CASH", "expected_minor": {"long": 120476}, "rule_set_version": "recon-2"}	2026-12-27 18:06:34.43867+00	\N	0	\N
64fe5684-716f-4b02-a1ed-bd77577a61aa	74	INBOUND_FILE	f9d4e081-03a3-4c83-9dfb-9ea117385576	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	39e1ff70-5c96-4345-be1f-c82da633eee3	ledgerline.reconciliation	f9d4e081-03a3-4c83-9dfb-9ea117385576	InboundFileIngested	com.ledgerline.events.v1.InboundFileIngested	{"kind": "BANK_STATEMENT", "sha256": "be036c960f56e54c1adb6a1032123f908f3e39e2d2d79dde28921db15ebb8a06", "source": "SIMBANK", "status": "RECONCILED", "file_id": "f9d4e081-03a3-4c83-9dfb-9ea117385576", "currency": {"string": "USD"}, "envelope": {"event_id": "64fe5684-716f-4b02-a1ed-bd77577a61aa", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "InboundFileIngested", "occurred_at": 1798394794485685, "recorded_at": 1798394794489869, "aggregate_id": "f9d4e081-03a3-4c83-9dfb-9ea117385576", "aggregate_type": "INBOUND_FILE", "correlation_id": "b205363d-1770-4a86-be7f-f6370bdce9c1", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "line_count": {"int": 2}, "occurred_at": 1798394794485685, "breaks_opened": {"int": 3}, "business_date": {"int": 20814}, "reject_reason": null, "matched_line_count": {"int": 0}}	2026-12-27 18:06:34.43867+00	\N	0	\N
5ffd6be7-4f40-458e-bcfd-67ca8be54e5c	84	APPROVAL_REQUEST	009dcadb-d0ca-44c7-8d59-e149684e7495	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	approval_events	6de7ffb6-bc1a-46d8-ab52-60431171dd68	ledgerline.approvals	009dcadb-d0ca-44c7-8d59-e149684e7495	ApprovalRequested	com.ledgerline.events.v1.ApprovalRequested	{"action": "WRITE_OFF", "reason": "unidentified bank credit", "break_id": {"string": "2e7d82c6-322c-4c56-ab6b-181e9110768b"}, "envelope": {"event_id": "5ffd6be7-4f40-458e-bcfd-67ca8be54e5c", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ApprovalRequested", "occurred_at": 1798394794949055, "recorded_at": 1798394794960749, "aggregate_id": "009dcadb-d0ca-44c7-8d59-e149684e7495", "aggregate_type": "APPROVAL_REQUEST", "correlation_id": "d22bb626-e611-404c-a42e-6329c4c3342e", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "expires_at": 1798653994949055, "candidate_id": null, "requested_at": 1798394794949055, "requested_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "rule_set_version": null, "approval_request_id": "009dcadb-d0ca-44c7-8d59-e149684e7495"}	2026-12-27 18:06:34.947034+00	\N	0	\N
c407d16f-e279-450c-af39-768a95b746ea	76	LEDGER_TRANSACTION	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	ledgerline.ledger.transactions	d5cafcb0-21b1-4c38-90e2-1debcf49a4b8	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "BANK_DEPOSIT", "reason": null, "entries": [{"currency": "USD", "entry_id": "b8228838-1039-44a6-b89b-3f83107d85e1", "direction": "DEBIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 10238, "account_version": 5}, {"currency": "USD", "entry_id": "b37282a3-f9fa-4596-8fef-1987c21fb6e6", "direction": "CREDIT", "account_id": "cfcdd58a-525e-431c-841d-27e6c74e4606", "amount_minor": 10238, "account_version": 2}], "envelope": {"event_id": "c407d16f-e279-450c-af39-768a95b746ea", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394794637219, "recorded_at": 1798394794645948, "aggregate_id": "d5cafcb0-21b1-4c38-90e2-1debcf49a4b8", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "34d94861-8cc7-4c75-8584-aec810df1d54", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "3523cfa9-3082-4ee7-8687-a519731b38ab", "booking_seq": 26, "description": {"string": "Bank line FIX-0 of 2026-12-28"}, "effective_at": 1798394794637219, "transaction_id": "d5cafcb0-21b1-4c38-90e2-1debcf49a4b8", "external_reference": {"string": "bank-line:c6640be8-5352-4813-a02d-0867335b473e"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:34.621257+00	\N	0	\N
e24ca0c5-f860-457d-962a-c51dbb10c5ea	77	RECONCILIATION_BREAK	56643cda-b1a1-4e82-849a-89b58f90cd66	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	39bc6923-0034-46eb-970d-c695ceb86e72	ledgerline.reconciliation	56643cda-b1a1-4e82-849a-89b58f90cd66	ReconciliationBreakResolved	com.ledgerline.events.v1.ReconciliationBreakResolved	{"kind": "AMBIGUOUS_MATCH", "break_id": "56643cda-b1a1-4e82-849a-89b58f90cd66", "currency": "USD", "envelope": {"event_id": "e24ca0c5-f860-457d-962a-c51dbb10c5ea", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakResolved", "occurred_at": 1798394794659353, "recorded_at": 1798394794666391, "aggregate_id": "56643cda-b1a1-4e82-849a-89b58f90cd66", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "34d94861-8cc7-4c75-8584-aec810df1d54", "schema_version": 1, "aggregate_version": 2}, "file_kind": "BANK_STATEMENT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "resolution": "MATCHED_MANUALLY", "resolved_at": 1798394794659353, "resolved_by": "3523cfa9-3082-4ee7-8687-a519731b38ab", "rule_set_version": "recon-2", "approval_request_id": {"string": "7c5d7460-92dd-4e71-8165-642468a32b8f"}, "adjustment_transaction_id": null}	2026-12-27 18:06:34.621257+00	\N	0	\N
8d19809a-2771-4a3b-863d-1201295045b6	78	APPROVAL_REQUEST	7c5d7460-92dd-4e71-8165-642468a32b8f	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	approval_events	f9faa15b-a93e-471d-a2cd-6190a72406be	ledgerline.approvals	7c5d7460-92dd-4e71-8165-642468a32b8f	ApprovalDecided	com.ledgerline.events.v1.ApprovalDecided	{"action": "MANUAL_MATCH", "status": "APPROVED", "envelope": {"event_id": "8d19809a-2771-4a3b-863d-1201295045b6", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ApprovalDecided", "occurred_at": 1798394794624404, "recorded_at": 1798394794676557, "aggregate_id": "7c5d7460-92dd-4e71-8165-642468a32b8f", "aggregate_type": "APPROVAL_REQUEST", "correlation_id": "34d94861-8cc7-4c75-8584-aec810df1d54", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "decided_at": 1798394794624404, "decided_by": {"string": "3523cfa9-3082-4ee7-8687-a519731b38ab"}, "requested_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "decision_note": {"string": "matches the batch"}, "executed_match_id": {"string": "c6640be8-5352-4813-a02d-0867335b473e"}, "approval_request_id": "7c5d7460-92dd-4e71-8165-642468a32b8f", "executed_transaction_id": {"string": "d5cafcb0-21b1-4c38-90e2-1debcf49a4b8"}}	2026-12-27 18:06:34.621257+00	\N	0	\N
a4e5ff36-6703-4be8-ad6e-6ac0d68e43ed	79	LEDGER_TRANSACTION	55ca2424-86cb-4c01-88b3-d64dfb7d8884	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	55ca2424-86cb-4c01-88b3-d64dfb7d8884	ledgerline.ledger.transactions	55ca2424-86cb-4c01-88b3-d64dfb7d8884	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "PAYOUT_CLEARED", "reason": null, "entries": [{"currency": "USD", "entry_id": "8a5205dd-65be-489f-8713-8ba123fa634a", "direction": "CREDIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 12814, "account_version": 6}, {"currency": "USD", "entry_id": "a415db90-990a-4105-b83d-56141b9aeca8", "direction": "DEBIT", "account_id": "76ec2a26-9ef9-4b19-a1f9-5c79890ecef1", "amount_minor": 12814, "account_version": 4}], "envelope": {"event_id": "a4e5ff36-6703-4be8-ad6e-6ac0d68e43ed", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394794792724, "recorded_at": 1798394794801674, "aggregate_id": "55ca2424-86cb-4c01-88b3-d64dfb7d8884", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "0f1da84c-1bf3-4f7c-b3a1-29b1191eb94d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 27, "description": {"string": "Bank line FIX-2 of 2026-12-27"}, "effective_at": 1798394794792724, "transaction_id": "55ca2424-86cb-4c01-88b3-d64dfb7d8884", "external_reference": {"string": "bank-line:1f4e3249-6d94-4fc3-839c-cb861133a1f7"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:34.785292+00	\N	0	\N
4805d7c5-3b03-4e83-8f78-b0ab689dda95	80	LEDGER_TRANSACTION	252253f2-0ad6-4ce3-a5fc-05cdee8bc50f	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	252253f2-0ad6-4ce3-a5fc-05cdee8bc50f	ledgerline.ledger.transactions	252253f2-0ad6-4ce3-a5fc-05cdee8bc50f	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "BANK_FEE", "reason": null, "entries": [{"currency": "USD", "entry_id": "6bf52f02-4503-495a-8b21-7eb1de649b0c", "direction": "CREDIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 700, "account_version": 7}, {"currency": "USD", "entry_id": "b999a42c-6be6-4662-8204-80502e8c8d1a", "direction": "DEBIT", "account_id": "30b0feba-fd40-4e4b-bdf4-3a95b8f58355", "amount_minor": 700, "account_version": 1}], "envelope": {"event_id": "4805d7c5-3b03-4e83-8f78-b0ab689dda95", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394794810861, "recorded_at": 1798394794819889, "aggregate_id": "252253f2-0ad6-4ce3-a5fc-05cdee8bc50f", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "0f1da84c-1bf3-4f7c-b3a1-29b1191eb94d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "booking_seq": 28, "description": {"string": "Bank line FIX-3 of 2026-12-27"}, "effective_at": 1798394794810861, "transaction_id": "252253f2-0ad6-4ce3-a5fc-05cdee8bc50f", "external_reference": {"string": "bank-line:7562fe39-b6d5-452c-a7bf-6faca5b72cc4"}, "adjusts_transaction_id": null, "reverses_transaction_id": null}	2026-12-27 18:06:34.785292+00	\N	0	\N
5cebe123-a45d-47bf-9079-96f27c274412	81	RECONCILIATION_BREAK	2e7d82c6-322c-4c56-ab6b-181e9110768b	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	6ee02145-058f-4d07-b74f-40e3c0c6732c	ledgerline.reconciliation	2e7d82c6-322c-4c56-ab6b-181e9110768b	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "UNEXPECTED_CREDIT", "file_id": {"string": "22a6d96c-1e38-42fa-a45a-0e3a91f770f9"}, "line_id": {"string": "c795eeec-e3f8-44b5-a3aa-1363521fb35d"}, "break_id": "2e7d82c6-322c-4c56-ab6b-181e9110768b", "currency": "USD", "envelope": {"event_id": "5cebe123-a45d-47bf-9079-96f27c274412", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798394794829524, "recorded_at": 1798394794832945, "aggregate_id": "2e7d82c6-322c-4c56-ab6b-181e9110768b", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "0f1da84c-1bf3-4f7c-b3a1-29b1191eb94d", "schema_version": 1, "aggregate_version": 1}, "file_kind": "BANK_STATEMENT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "opened_at": 1798394794829524, "subject_id": {"string": "c795eeec-e3f8-44b5-a3aa-1363521fb35d"}, "actual_minor": {"long": 1}, "subject_type": "STATEMENT_LINE", "expected_minor": null, "rule_set_version": "recon-2"}	2026-12-27 18:06:34.785292+00	\N	0	\N
806c43b9-c057-4a2c-a968-a2fe2aa8da81	82	RECONCILIATION_BREAK	1cd434a0-ff20-4491-8307-b84b08dfc17c	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	92ab23e4-0505-45a3-946d-bbe9a31811d7	ledgerline.reconciliation	1cd434a0-ff20-4491-8307-b84b08dfc17c	ReconciliationBreakOpened	com.ledgerline.events.v1.ReconciliationBreakOpened	{"kind": "CASH_BALANCE_DIFFERENCE", "file_id": {"string": "22a6d96c-1e38-42fa-a45a-0e3a91f770f9"}, "line_id": null, "break_id": "1cd434a0-ff20-4491-8307-b84b08dfc17c", "currency": "USD", "envelope": {"event_id": "806c43b9-c057-4a2c-a968-a2fe2aa8da81", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakOpened", "occurred_at": 1798394794841400, "recorded_at": 1798394794845607, "aggregate_id": "1cd434a0-ff20-4491-8307-b84b08dfc17c", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "0f1da84c-1bf3-4f7c-b3a1-29b1191eb94d", "schema_version": 1, "aggregate_version": 1}, "file_kind": "BANK_STATEMENT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "opened_at": 1798394794841400, "subject_id": null, "actual_minor": {"long": 159463}, "subject_type": "BANK_CASH", "expected_minor": {"long": 106963}, "rule_set_version": "recon-2"}	2026-12-27 18:06:34.785292+00	\N	0	\N
0f938a93-85e1-4cce-a6ca-875357c977f1	83	INBOUND_FILE	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	8b4e8734-191a-417e-90fb-f7566038a8ea	ledgerline.reconciliation	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	InboundFileIngested	com.ledgerline.events.v1.InboundFileIngested	{"kind": "BANK_STATEMENT", "sha256": "6e82c849e40e4e0de8c37af78ae088fb9b49a676b23fe7cff2e6b7bdd53bd31b", "source": "SIMBANK", "status": "RECONCILED", "file_id": "22a6d96c-1e38-42fa-a45a-0e3a91f770f9", "currency": {"string": "USD"}, "envelope": {"event_id": "0f938a93-85e1-4cce-a6ca-875357c977f1", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "InboundFileIngested", "occurred_at": 1798394794846661, "recorded_at": 1798394794851965, "aggregate_id": "22a6d96c-1e38-42fa-a45a-0e3a91f770f9", "aggregate_type": "INBOUND_FILE", "correlation_id": "0f1da84c-1bf3-4f7c-b3a1-29b1191eb94d", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "line_count": {"int": 3}, "occurred_at": 1798394794846661, "breaks_opened": {"int": 2}, "business_date": {"int": 20814}, "reject_reason": null, "matched_line_count": {"int": 2}}	2026-12-27 18:06:34.785292+00	\N	0	\N
c47c000d-d8d9-44aa-adde-d0414afb0d3f	88	APPROVAL_REQUEST	73701424-0b03-4d4d-a351-e5c999bae6bc	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	approval_events	060597e9-94ec-469c-b6fd-300da3bdbec9	ledgerline.approvals	73701424-0b03-4d4d-a351-e5c999bae6bc	ApprovalRequested	com.ledgerline.events.v1.ApprovalRequested	{"action": "ADJUSTMENT", "reason": "pending bank correction", "break_id": null, "envelope": {"event_id": "c47c000d-d8d9-44aa-adde-d0414afb0d3f", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ApprovalRequested", "occurred_at": 1798394795065134, "recorded_at": 1798394795071031, "aggregate_id": "73701424-0b03-4d4d-a351-e5c999bae6bc", "aggregate_type": "APPROVAL_REQUEST", "correlation_id": "39800aa1-8027-462d-bbb5-e4a99b352634", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "expires_at": 1798653995065134, "candidate_id": null, "requested_at": 1798394795065134, "requested_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "rule_set_version": null, "approval_request_id": "73701424-0b03-4d4d-a351-e5c999bae6bc"}	2026-12-27 18:06:35.062963+00	\N	0	\N
3af819c9-7e20-49d4-9561-3b8d13dc038c	85	LEDGER_TRANSACTION	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	1	b8d499ec-541b-4798-b1e4-ddc98812df1a	ledger_transactions	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	ledgerline.ledger.transactions	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	LedgerTransactionPosted	com.ledgerline.events.v1.LedgerTransactionPosted	{"kind": "ADJUSTMENT", "reason": {"string": "unidentified bank credit"}, "entries": [{"currency": "USD", "entry_id": "f4457391-c182-4814-9990-2e4080e4faf3", "direction": "DEBIT", "account_id": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "amount_minor": 1, "account_version": 8}, {"currency": "USD", "entry_id": "84dc1f5b-c5fc-4235-9904-10bc924b4322", "direction": "CREDIT", "account_id": "72ba73c2-8403-4c9d-835a-261af76bb88d", "amount_minor": 1, "account_version": 2}], "envelope": {"event_id": "3af819c9-7e20-49d4-9561-3b8d13dc038c", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "LedgerTransactionPosted", "occurred_at": 1798394794991820, "recorded_at": 1798394795000252, "aggregate_id": "1b92b73d-0fee-4c55-bd1b-3484c75f2aff", "aggregate_type": "LEDGER_TRANSACTION", "correlation_id": "477a4801-135f-4623-a023-d7c4940437bc", "schema_version": 1, "aggregate_version": 1}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "created_by": "b9c09416-b610-4eb5-a90d-dceec671f592", "booking_seq": 29, "description": {"string": "unidentified bank credit"}, "effective_at": 1798394794991820, "transaction_id": "1b92b73d-0fee-4c55-bd1b-3484c75f2aff", "external_reference": null, "adjusts_transaction_id": {"string": "d5cafcb0-21b1-4c38-90e2-1debcf49a4b8"}, "reverses_transaction_id": null}	2026-12-27 18:06:34.984361+00	\N	0	\N
edba9ba1-0d62-4f90-b8bb-5d726563c8a7	86	RECONCILIATION_BREAK	2e7d82c6-322c-4c56-ab6b-181e9110768b	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	reconciliation_events	4416e587-940b-493c-b501-ab7512736c0f	ledgerline.reconciliation	2e7d82c6-322c-4c56-ab6b-181e9110768b	ReconciliationBreakResolved	com.ledgerline.events.v1.ReconciliationBreakResolved	{"kind": "UNEXPECTED_CREDIT", "break_id": "2e7d82c6-322c-4c56-ab6b-181e9110768b", "currency": "USD", "envelope": {"event_id": "edba9ba1-0d62-4f90-b8bb-5d726563c8a7", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ReconciliationBreakResolved", "occurred_at": 1798394795004720, "recorded_at": 1798394795008424, "aggregate_id": "2e7d82c6-322c-4c56-ab6b-181e9110768b", "aggregate_type": "RECONCILIATION_BREAK", "correlation_id": "477a4801-135f-4623-a023-d7c4940437bc", "schema_version": 1, "aggregate_version": 2}, "file_kind": "BANK_STATEMENT", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "resolution": "WRITTEN_OFF", "resolved_at": 1798394795004720, "resolved_by": "b9c09416-b610-4eb5-a90d-dceec671f592", "rule_set_version": "recon-2", "approval_request_id": {"string": "009dcadb-d0ca-44c7-8d59-e149684e7495"}, "adjustment_transaction_id": {"string": "1b92b73d-0fee-4c55-bd1b-3484c75f2aff"}}	2026-12-27 18:06:34.984361+00	\N	0	\N
c9827c75-775c-4851-80d6-255d867a61e5	87	APPROVAL_REQUEST	009dcadb-d0ca-44c7-8d59-e149684e7495	2	b8d499ec-541b-4798-b1e4-ddc98812df1a	approval_events	ca5951e4-acdb-409c-a486-4782d3eec685	ledgerline.approvals	009dcadb-d0ca-44c7-8d59-e149684e7495	ApprovalDecided	com.ledgerline.events.v1.ApprovalDecided	{"action": "WRITE_OFF", "status": "APPROVED", "envelope": {"event_id": "c9827c75-775c-4851-80d6-255d867a61e5", "producer": "ledger-service", "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "event_type": "ApprovalDecided", "occurred_at": 1798394794986823, "recorded_at": 1798394795016497, "aggregate_id": "009dcadb-d0ca-44c7-8d59-e149684e7495", "aggregate_type": "APPROVAL_REQUEST", "correlation_id": "477a4801-135f-4623-a023-d7c4940437bc", "schema_version": 1, "aggregate_version": 2}, "ledger_id": "b8d499ec-541b-4798-b1e4-ddc98812df1a", "decided_at": 1798394794986823, "decided_by": {"string": "b9c09416-b610-4eb5-a90d-dceec671f592"}, "requested_by": "eaf5a179-d889-42e5-a0cb-2012ca071fd8", "decision_note": {"string": "credit accepted"}, "executed_match_id": null, "approval_request_id": "009dcadb-d0ca-44c7-8d59-e149684e7495", "executed_transaction_id": {"string": "1b92b73d-0fee-4c55-bd1b-3484c75f2aff"}}	2026-12-27 18:06:34.984361+00	\N	0	\N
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
d311c625-5217-45e2-b1ed-e6df0e88ebba	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	AUTHORIZE	SEND	pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_authorize_1	1	10000	2026-12-27 18:06:29.926864+00	2026-12-27 18:06:30.021891+00	SUCCEEDED	\N	CALLBACK	0	2026-12-27 18:06:29.860413+00	\N
3b69aaa9-1b99-4eb8-a809-8346925679aa	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	CAPTURE	SEND	pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_capture_1	2	10000	2026-12-27 18:06:30.074979+00	2026-12-27 18:06:30.111889+00	SUCCEEDED	200	\N	4	2026-12-27 18:06:30.059951+00	\N
9d524845-56e1-48a4-b878-b62a42becaa8	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	REFUND	SEND	pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_refund_03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5_1	3	3000	2026-12-27 18:06:30.308318+00	2026-12-27 18:06:30.358575+00	SUCCEEDED	200	\N	3	2026-12-27 18:06:30.300231+00	03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5
1e54dce8-42d6-4d39-8dbc-7e6d34174064	98354ef7-e0b6-4742-a3be-e793cac3e089	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	AUTHORIZE	SEND	pay_98354ef7-e0b6-4742-a3be-e793cac3e089_authorize_1	1	2000	2026-12-27 18:06:30.487073+00	2026-12-27 18:06:30.507999+00	SUCCEEDED	200	\N	4	2026-12-27 18:06:30.468783+00	\N
a602c4ba-31d8-4a55-bde8-5122302b0486	98354ef7-e0b6-4742-a3be-e793cac3e089	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	CAPTURE	SEND	pay_98354ef7-e0b6-4742-a3be-e793cac3e089_capture_1	2	2000	2026-12-27 18:06:30.531725+00	2026-12-27 18:06:30.547388+00	SUCCEEDED	200	\N	2	2026-12-27 18:06:30.523125+00	\N
20f07fcd-a998-48d7-a67c-f0bd8c97ee6b	98354ef7-e0b6-4742-a3be-e793cac3e089	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	REFUND	SEND	pay_98354ef7-e0b6-4742-a3be-e793cac3e089_refund_7326a40b-d9a8-43ef-aba9-2d52a1574dc9_1	3	2000	2026-12-27 18:06:30.635954+00	2026-12-27 18:06:30.657546+00	SUCCEEDED	200	\N	2	2026-12-27 18:06:30.632823+00	7326a40b-d9a8-43ef-aba9-2d52a1574dc9
58c8a1ce-2ac9-4fe3-a346-eac0f5c88396	9e31a889-b640-4bcc-97e5-cfb618fdef8d	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	AUTHORIZE	SEND	pay_9e31a889-b640-4bcc-97e5-cfb618fdef8d_authorize_1	1	5000	2026-12-27 18:06:30.737536+00	2026-12-27 18:06:30.752908+00	SUCCEEDED	200	\N	2	2026-12-27 18:06:30.722866+00	\N
76034962-5a42-48e7-886b-439ee091c5f5	9e31a889-b640-4bcc-97e5-cfb618fdef8d	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	CAPTURE	SEND	pay_9e31a889-b640-4bcc-97e5-cfb618fdef8d_capture_1	2	3500	2026-12-27 18:06:30.816761+00	2026-12-27 18:06:30.832632+00	SUCCEEDED	200	\N	2	2026-12-27 18:06:30.809301+00	\N
f82b5273-e1a2-49a4-ab14-c0db42786409	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	AUTHORIZE	SEND	pay_73faeb00-ceb2-4b44-8768-4bdfbdf65d93_authorize_1	1	1500	2026-12-27 18:06:30.921466+00	2026-12-27 18:06:30.934793+00	SUCCEEDED	200	\N	2	2026-12-27 18:06:30.906498+00	\N
b3fe778c-26ef-44de-9bb1-07cafe2c1963	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	CANCEL	SEND	pay_73faeb00-ceb2-4b44-8768-4bdfbdf65d93_cancel_1	2	\N	2026-12-27 18:06:30.989359+00	2026-12-27 18:06:31.00236+00	SUCCEEDED	200	\N	2	2026-12-27 18:06:30.983573+00	\N
2173369d-d3d2-4737-9e8d-c8a0a1608598	d0b2867b-95c8-4868-aa86-2f6dc76e38df	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	AUTHORIZE	SEND	pay_d0b2867b-95c8-4868-aa86-2f6dc76e38df_authorize_1	1	6000	2026-12-27 18:06:31.05909+00	2026-12-27 18:06:31.072149+00	SUCCEEDED	200	\N	2	2026-12-27 18:06:31.045914+00	\N
376ef30b-a95c-4e27-9da1-9a0881c33017	812a9935-9b37-469d-9123-6452ebe28a6e	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	AUTHORIZE	SEND	pay_812a9935-9b37-469d-9123-6452ebe28a6e_authorize_1	1	2000	2026-12-27 18:06:31.13468+00	2026-12-27 18:06:31.149508+00	DECLINED	200	\N	2	2026-12-27 18:06:31.1198+00	\N
\.


--
-- Data for Name: payment_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_events (id, payment_id, ledger_id, seq, from_status, to_status, cause, attempt_id, principal_api_key_id, recorded_at) FROM stdin;
d7567168-e7bd-49e7-a975-f59b10c5d95e	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:29.860413+00
e1513f12-8c23-4afe-9162-13b0b5bfbcaf	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	d311c625-5217-45e2-b1ed-e6df0e88ebba	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:29.860413+00
bc472dbb-a13e-48df-9fdd-bdebe9c028bc	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZING	AUTHORIZED	CALLBACK_SUCCEEDED	d311c625-5217-45e2-b1ed-e6df0e88ebba	00000000-0000-0000-0000-000000000000	2026-12-27 18:06:30.002407+00
9384ab66-db15-4068-9cc2-bd5b38a4e245	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	3b69aaa9-1b99-4eb8-a809-8346925679aa	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.059951+00
fdb9df63-1ce2-4d6a-96c9-8909ef17f644	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	3b69aaa9-1b99-4eb8-a809-8346925679aa	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.108158+00
2008e299-97c4-4518-bf74-2c27c6d9725c	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	6	CAPTURED	CAPTURED	REFUND_SENT	9d524845-56e1-48a4-b878-b62a42becaa8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.300231+00
a9a66da8-58bc-42a7-adfa-282d750143a8	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	7	CAPTURED	PARTIALLY_REFUNDED	REFUND_SUCCEEDED	9d524845-56e1-48a4-b878-b62a42becaa8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.351474+00
93b5dd03-b979-40fa-8097-a6ff6707581e	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.468783+00
7bae4329-6b61-4dda-b398-3da0c27557d6	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	1e54dce8-42d6-4d39-8dbc-7e6d34174064	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.468783+00
89eadf35-8331-4fc8-baa9-6318a230232e	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	1e54dce8-42d6-4d39-8dbc-7e6d34174064	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.504725+00
02b21d44-ceee-4e7d-a5cb-2205f2186ec9	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	a602c4ba-31d8-4a55-bde8-5122302b0486	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.523125+00
bb17d111-7c9b-4e61-8836-545b342b5f9c	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	a602c4ba-31d8-4a55-bde8-5122302b0486	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.544687+00
4168fe40-4edb-480b-9743-a12d7944dab4	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	6	CAPTURED	CAPTURED	REFUND_SENT	20f07fcd-a998-48d7-a67c-f0bd8c97ee6b	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.632823+00
fd264841-9f34-4d65-8180-f3766d58241f	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	7	CAPTURED	REFUNDED	REFUND_SUCCEEDED	20f07fcd-a998-48d7-a67c-f0bd8c97ee6b	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.654624+00
d3466b45-afe7-4f6c-835b-9ec2cfde011c	9e31a889-b640-4bcc-97e5-cfb618fdef8d	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.722866+00
78e5697e-41a1-4ea6-9a93-82a744923325	9e31a889-b640-4bcc-97e5-cfb618fdef8d	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	58c8a1ce-2ac9-4fe3-a346-eac0f5c88396	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.722866+00
e06ade9a-3fe2-4522-8cd7-015591223883	9e31a889-b640-4bcc-97e5-cfb618fdef8d	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	58c8a1ce-2ac9-4fe3-a346-eac0f5c88396	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.750728+00
4d36f3fd-6d1f-49de-939b-9058ff2294c4	9e31a889-b640-4bcc-97e5-cfb618fdef8d	b8d499ec-541b-4798-b1e4-ddc98812df1a	4	AUTHORIZED	CAPTURING	CAPTURE_SENT	76034962-5a42-48e7-886b-439ee091c5f5	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.809301+00
319d6ffa-b288-4b81-aeb3-22ab2dc9ec8d	9e31a889-b640-4bcc-97e5-cfb618fdef8d	b8d499ec-541b-4798-b1e4-ddc98812df1a	5	CAPTURING	CAPTURED	CAPTURE_SUCCEEDED	76034962-5a42-48e7-886b-439ee091c5f5	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.830017+00
00806abf-7ec5-434c-a0aa-104dfc3aa3dc	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.906498+00
6fce93f8-f93b-472f-b2d7-9f3885309dba	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	f82b5273-e1a2-49a4-ab14-c0db42786409	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.906498+00
87401d97-9f1d-4cb1-9edd-a4085042c22f	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	f82b5273-e1a2-49a4-ab14-c0db42786409	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.933326+00
8f84247a-b901-4060-bdfc-c7fe08bb5069	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	b8d499ec-541b-4798-b1e4-ddc98812df1a	4	AUTHORIZED	CANCELING	CANCEL_SENT	b3fe778c-26ef-44de-9bb1-07cafe2c1963	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.983573+00
554ea25a-7a73-47ee-8f18-ac4c9d9ffb55	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	b8d499ec-541b-4798-b1e4-ddc98812df1a	5	CANCELING	CANCELED	CANCEL_SUCCEEDED	b3fe778c-26ef-44de-9bb1-07cafe2c1963	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.000797+00
1d2ff725-9e95-4e8e-9991-de682f82fb62	d0b2867b-95c8-4868-aa86-2f6dc76e38df	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.045914+00
49604a96-e4f9-428b-9528-229d0c7157ef	d0b2867b-95c8-4868-aa86-2f6dc76e38df	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	2173369d-d3d2-4737-9e8d-c8a0a1608598	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.045914+00
26ab0b4b-ab17-40a0-8b99-52838d9fc9ee	d0b2867b-95c8-4868-aa86-2f6dc76e38df	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZING	AUTHORIZED	AUTHORIZE_SUCCEEDED	2173369d-d3d2-4737-9e8d-c8a0a1608598	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.070119+00
28940c19-607c-4e03-a154-5d2cce2e44ef	812a9935-9b37-469d-9123-6452ebe28a6e	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.1198+00
e7a7c19b-3bd4-4084-9a27-7ba4ff09bc2d	812a9935-9b37-469d-9123-6452ebe28a6e	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZING	AUTHORIZE_SENT	376ef30b-a95c-4e27-9da1-9a0881c33017	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.1198+00
404e61a3-8afc-4214-9b35-5e70be24c439	812a9935-9b37-469d-9123-6452ebe28a6e	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZING	DECLINED	AUTHORIZE_DECLINED	376ef30b-a95c-4e27-9da1-9a0881c33017	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.147533+00
657ca23e-85cb-4431-9145-74cb27516e03	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.201859+00
25a290d9-8fb8-4d2f-ae79-76424f197db0	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.201859+00
2f9d9644-cd98-4885-891e-1b4d1a4c4963	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZED	CAPTURED	WALLET_HOLD_CAPTURED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.242816+00
b10c4744-3d73-4497-96b7-577d0af250f8	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	b8d499ec-541b-4798-b1e4-ddc98812df1a	4	CAPTURED	PARTIALLY_REFUNDED	WALLET_REFUND_SUCCEEDED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.350563+00
465a45d2-b73e-48c8-b0d6-d28379587087	c60bba68-a1b5-42b5-9d30-4ad562c3c003	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.416008+00
e6989884-f79c-437c-8988-b8ca8935c481	c60bba68-a1b5-42b5-9d30-4ad562c3c003	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.416008+00
17f6db95-a873-46e1-ba1a-5f64d31b3d7c	e7a24acb-bdbe-410f-afbe-296c08fd10df	b8d499ec-541b-4798-b1e4-ddc98812df1a	1	\N	CREATED	CREATED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.480656+00
9c20fc4f-cb65-4b06-94c5-46517a0d01de	e7a24acb-bdbe-410f-afbe-296c08fd10df	b8d499ec-541b-4798-b1e4-ddc98812df1a	2	CREATED	AUTHORIZED	WALLET_HOLD_AUTHORIZED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.480656+00
a2969b9e-1d48-41a6-8df0-68056bfe8280	e7a24acb-bdbe-410f-afbe-296c08fd10df	b8d499ec-541b-4798-b1e4-ddc98812df1a	3	AUTHORIZED	CANCELED	WALLET_HOLD_RELEASED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.549145+00
\.


--
-- Data for Name: payment_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation, payment_id, request_fingerprint, created_at, refund_id) FROM stdin;
eaf5a179-d889-42e5-a0cb-2012ca071fd8	abae7986-33a2-4dca-b1da-86b0ae0ecc62	CREATE_PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	\\xe56dba95f5a5c9aa8797239e9ad4ad75f048151a8b6822af29d05dbf1cd85a2e	2026-12-27 18:06:29.860413+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	a47e8ab4-d360-4e31-8dbf-f0aa15af92dc	REFUND_PAYMENT	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	\\x85471a2110263bd598b34e973a4e10ede7e02f2f4bd85da002586ade54ba8d04	2026-12-27 18:06:30.300231+00	03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5
eaf5a179-d889-42e5-a0cb-2012ca071fd8	21ac51be-9f7f-45c2-8148-17072f9bcb42	CREATE_PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	\\x769bdae6d434d17821e2507e94dc244256f1853f529cee884b65e4f8d887b40e	2026-12-27 18:06:30.468783+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	6fcc913d-f5df-4493-8c0e-e0179ada079e	REFUND_PAYMENT	98354ef7-e0b6-4742-a3be-e793cac3e089	\\xa470d51ac700c2b2baa0a55bd9d34fef75a9cba951343e1497a28d7d2fb8ec68	2026-12-27 18:06:30.632823+00	7326a40b-d9a8-43ef-aba9-2d52a1574dc9
eaf5a179-d889-42e5-a0cb-2012ca071fd8	17e74053-ad8a-48a4-8850-1dfa30747581	CREATE_PAYMENT	9e31a889-b640-4bcc-97e5-cfb618fdef8d	\\xffefb2dd27d445aa2041000077580eaf8adb7b285c7d950ee80f24307aaea08e	2026-12-27 18:06:30.722866+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	f88c6081-2191-481b-bfc8-f28c9ec2009f	CAPTURE_PAYMENT	9e31a889-b640-4bcc-97e5-cfb618fdef8d	\\x0664ac7c2d52b4b7df6017fb7d4489d9c231c6b4b4b3ae066718728f82850281	2026-12-27 18:06:30.809301+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	07a8c186-60f9-4cfd-815b-620d37c44919	CREATE_PAYMENT	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	\\x5be04de93c316c699e1abfd7f07f50da188f64e44729bf8e4b60ec81a9547f0e	2026-12-27 18:06:30.906498+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	06e5a42e-98a4-4375-8442-7867d07e9b91	CANCEL_PAYMENT	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	\\x7c70cb5d804bfd711763757ebc64a766cbb07f5139ff0a553a8f83049938cf30	2026-12-27 18:06:30.983573+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	013de368-2e17-473d-9bf0-e1303f459bdf	CREATE_PAYMENT	d0b2867b-95c8-4868-aa86-2f6dc76e38df	\\xee74dd05d32bb9d40cae8b7f2cddeb913e0c1bc2c6cac49bb1c6e13d4a53f386	2026-12-27 18:06:31.045914+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	1be1ea9e-68ff-46dc-b6f7-bbc79b10d531	CREATE_PAYMENT	812a9935-9b37-469d-9123-6452ebe28a6e	\\x4f813149fe840998d87db020661994cc628de4e4aa8aa94f37250a7e9adcf1e9	2026-12-27 18:06:31.1198+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	6bdcd6b7-d5f4-4745-b32e-921d7a3fb1ee	CREATE_PAYMENT	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	\\x8c2a31be58a5822b27139369fd35492fe06459ea3bf48537dbfd6538b7f7b62d	2026-12-27 18:06:31.201859+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	7e542bf2-dafe-4c52-9050-ee6b5c4502b9	REFUND_PAYMENT	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	\\xe22331a4e0006edddf1346e8db130f15ce73db994d9227c8c38adb1a689c30ba	2026-12-27 18:06:31.350563+00	bcc90a9b-37d3-4eed-944a-4a9e6316d61a
eaf5a179-d889-42e5-a0cb-2012ca071fd8	0cca345f-a1ff-4a1d-a6fe-47a85a483692	CREATE_PAYMENT	c60bba68-a1b5-42b5-9d30-4ad562c3c003	\\x58a94d8cb27b341c091c1fd003170013bce4450786c3678410b1a6465534b46e	2026-12-27 18:06:31.416008+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	10d85580-ddd8-4ac1-bf30-664b44345048	CREATE_PAYMENT	e7a24acb-bdbe-410f-afbe-296c08fd10df	\\xaefce44f637e8549ec44c1015c2446ea807fe812b57fece8628c5330d51853dc	2026-12-27 18:06:31.480656+00	\N
eaf5a179-d889-42e5-a0cb-2012ca071fd8	3d4fb7ac-6934-4503-9b5c-581ce6babe6c	CANCEL_PAYMENT	e7a24acb-bdbe-410f-afbe-296c08fd10df	\\xf665913322b121fab8c66953273a0de726d012e0150885dbb563e1f3443d285f	2026-12-27 18:06:31.549145+00	\N
\.


--
-- Data for Name: payment_intents; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token, wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code, fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id, capture_transaction_id, fee_transaction_id, description, external_reference, next_resolution_at, created_by_api_key_id, created_at, updated_at, version, fence_state, authorization_expires_at) FROM stdin;
2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CARD	10000	USD	AUTOMATIC	tok_visa_ok	\N	\N	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	auth_2_6d66a02f36c92e87a126df22663b6d36	PARTIALLY_REFUNDED	\N	290	30	10000	320	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	2df4c47a-6a4a-470c-a5af-8df34712d94a	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:29.860413+00	2026-12-27 18:06:30.351474+00	5	\N	2027-01-03 18:06:29.926864+00
98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CARD	2000	USD	AUTOMATIC	tok_visa_ok	\N	\N	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUNDED	\N	290	30	2000	88	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	09ce5205-91d4-48e4-ae92-a203eee0fda0	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.468783+00	2026-12-27 18:06:30.654624+00	5	\N	2027-01-03 18:06:30.487073+00
9e31a889-b640-4bcc-97e5-cfb618fdef8d	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CARD	5000	USD	MANUAL	tok_visa_ok	\N	\N	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURED	\N	290	30	3500	132	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.722866+00	2026-12-27 18:06:30.830017+00	4	\N	2027-01-03 18:06:30.737536+00
73faeb00-ceb2-4b44-8768-4bdfbdf65d93	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CARD	1500	USD	MANUAL	tok_visa_ok	\N	\N	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	auth_2_f5f817eb73afed79363f2efd2c4e0380	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.906498+00	2026-12-27 18:06:31.000797+00	4	\N	2027-01-03 18:06:30.921466+00
d0b2867b-95c8-4868-aa86-2f6dc76e38df	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CARD	6000	USD	MANUAL	tok_visa_ok	\N	\N	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	auth_2_f574603afb8dcfa1c8dbdc2a6627bde5	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.045914+00	2026-12-27 18:06:31.070119+00	2	\N	2027-01-03 18:06:31.05909+00
812a9935-9b37-469d-9123-6452ebe28a6e	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CARD	2000	USD	AUTOMATIC	tok_sim_authorize_decline	\N	\N	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	\N	DECLINED	DECLINED_DO_NOT_HONOR	290	30	\N	\N	\N	\N	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.1198+00	2026-12-27 18:06:31.147533+00	2	\N	\N
785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	WALLET	4000	USD	AUTOMATIC	\N	d650a269-df85-44a9-9696-9603c1c36c67	fec6f3e1-b6ec-41d8-8269-44c65bc95167	\N	\N	PARTIALLY_REFUNDED	\N	290	30	4000	146	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	\N	05a7c235-6f96-41a0-998c-d844cd6e05a5	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.201859+00	2026-12-27 18:06:31.350563+00	3	\N	2027-01-03 18:06:31.214291+00
c60bba68-a1b5-42b5-9d30-4ad562c3c003	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	WALLET	800	USD	MANUAL	\N	d650a269-df85-44a9-9696-9603c1c36c67	3ffc2beb-137f-4ccd-a029-bdaefbc4ca2b	\N	\N	AUTHORIZED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.416008+00	2026-12-27 18:06:31.416008+00	1	\N	2027-01-03 18:06:31.426272+00
e7a24acb-bdbe-410f-afbe-296c08fd10df	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	WALLET	600	USD	MANUAL	\N	d650a269-df85-44a9-9696-9603c1c36c67	74d882f3-7dd6-4c4b-8b5a-cebbcce15ec4	\N	\N	CANCELED	\N	290	30	\N	\N	\N	\N	\N	\N	\N	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.480656+00	2026-12-27 18:06:31.549145+00	2	\N	2027-01-03 18:06:31.492927+00
\.


--
-- Data for Name: payment_refunds; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id, next_resolution_at, created_by_api_key_id, created_at, completed_at, updated_at) FROM stdin;
03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	b8d499ec-541b-4798-b1e4-ddc98812df1a	3000	customer request	SUCCEEDED	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.308318+00	2026-12-27 18:06:30.382233+00	2026-12-27 18:06:30.351474+00
7326a40b-d9a8-43ef-aba9-2d52a1574dc9	98354ef7-e0b6-4742-a3be-e793cac3e089	b8d499ec-541b-4798-b1e4-ddc98812df1a	2000	customer request	SUCCEEDED	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:30.635954+00	2026-12-27 18:06:30.674907+00	2026-12-27 18:06:30.654624+00
bcc90a9b-37d3-4eed-944a-4a9e6316d61a	785aba30-cdb1-4d24-bc39-eaa8cc1b1e30	b8d499ec-541b-4798-b1e4-ddc98812df1a	1000	customer request	SUCCEEDED	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:31.352378+00	2026-12-27 18:06:31.368479+00	2026-12-27 18:06:31.350563+00
\.


--
-- Data for Name: payout_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_events (id, payout_id, ledger_id, merchant_id, status, occurred_at, created_at) FROM stdin;
558b660b-21f6-49ea-b242-b634e291fa94	b52409c2-8a65-44d0-9254-37f79f17ade8	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CREATED	2026-12-27 18:06:33.576505+00	2026-12-27 18:06:33.551229+00
717c04a2-21ce-4288-a464-c31cc7ba5b3e	b52409c2-8a65-44d0-9254-37f79f17ade8	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	SUBMITTED	2026-12-27 18:06:33.646469+00	2026-12-27 18:06:33.635731+00
e84d8216-24dd-44b3-8b9e-5f7c702c03b0	b52409c2-8a65-44d0-9254-37f79f17ade8	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	RETURNED	2026-12-27 18:06:33.696816+00	2026-12-27 18:06:33.693869+00
159ee82b-9927-4b15-8084-b7e1d26b7c72	d9e0115a-2ef8-4965-978f-7fd1f803f160	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	CREATED	2026-12-27 18:06:33.757498+00	2026-12-27 18:06:33.74624+00
05b4f08a-76e6-4231-b8ec-a39bee01ec69	d9e0115a-2ef8-4965-978f-7fd1f803f160	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	SUBMITTED	2026-12-27 18:06:33.788352+00	2026-12-27 18:06:33.786418+00
0354b9c9-6d46-4544-a2c5-56835b6781ec	d9e0115a-2ef8-4965-978f-7fd1f803f160	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	PAID	2026-12-27 18:06:33.816128+00	2026-12-27 18:06:33.815868+00
\.


--
-- Data for Name: payout_files; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_files (id, ledger_id, currency, payout_date, file_sequence, format_version, payout_count, total_minor, sha256, created_by_api_key_id, created_at) FROM stdin;
9b7948b8-4bf5-354a-b790-a417377b052e	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	2026-12-28	1	LLPAYOUT-1	1	12814	f6cbaa86854de4f1b45de10eadf1ba758bab2fb2950f8f5a383358a1cd6dccd8	00000000-0000-0000-0000-000000000000	2026-12-27 18:06:33.646469+00
366d49fd-582c-37aa-b46d-bb4f1a771fbc	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	2026-12-29	1	LLPAYOUT-1	1	12814	6b1d2181c8914336fd47bc0986a1139746f0c384569b888b4c515199775329fd	00000000-0000-0000-0000-000000000000	2026-12-27 18:06:33.788352+00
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
4d42b45e-e61d-4fa8-b576-1c79bdcddc8e	b52409c2-8a65-44d0-9254-37f79f17ade8	2df4c47a-6a4a-470c-a5af-8df34712d94a	CAPTURE	9680	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
322732a7-c46b-4e0d-9660-9d65f76bfeb5	b52409c2-8a65-44d0-9254-37f79f17ade8	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	REFUND	-3000	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
5dc4be71-b428-484f-b35b-c5599664f2e0	b52409c2-8a65-44d0-9254-37f79f17ade8	09ce5205-91d4-48e4-ae92-a203eee0fda0	CAPTURE	1912	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
5bcef742-8684-4ae6-b63a-070df83fed35	b52409c2-8a65-44d0-9254-37f79f17ade8	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	REFUND	-2000	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
07543f76-89bc-4a0c-8311-53791a6b3577	b52409c2-8a65-44d0-9254-37f79f17ade8	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	CAPTURE	3368	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
12545611-5363-45a1-8b79-58e709ac9b98	b52409c2-8a65-44d0-9254-37f79f17ade8	05a7c235-6f96-41a0-998c-d844cd6e05a5	FEE	-146	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
e09eb8a1-6f4d-4eaf-a055-ecc1ea033c41	b52409c2-8a65-44d0-9254-37f79f17ade8	17ab38ab-2912-4992-a872-1b128b451834	CAPTURE	4000	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
4d285f94-ba44-4eb6-8901-d30af90b644b	b52409c2-8a65-44d0-9254-37f79f17ade8	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	REFUND	-1000	f	2026-12-27 18:06:33.551229+00	2026-12-27 18:06:33.696816+00
7430a268-eceb-479e-9e28-013f5a03892f	d9e0115a-2ef8-4965-978f-7fd1f803f160	2df4c47a-6a4a-470c-a5af-8df34712d94a	CAPTURE	9680	t	2026-12-27 18:06:33.74624+00	\N
a0695db6-7a4f-4795-8a59-fbf1086c04a5	d9e0115a-2ef8-4965-978f-7fd1f803f160	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	REFUND	-3000	t	2026-12-27 18:06:33.74624+00	\N
39b71e19-6627-4ae6-907f-898ee363cdcf	d9e0115a-2ef8-4965-978f-7fd1f803f160	09ce5205-91d4-48e4-ae92-a203eee0fda0	CAPTURE	1912	t	2026-12-27 18:06:33.74624+00	\N
91a917d9-40e7-45d0-aa92-f9453e565255	d9e0115a-2ef8-4965-978f-7fd1f803f160	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	REFUND	-2000	t	2026-12-27 18:06:33.74624+00	\N
d1c48e3f-2bb6-445d-a3b3-4e203ee1c216	d9e0115a-2ef8-4965-978f-7fd1f803f160	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	CAPTURE	3368	t	2026-12-27 18:06:33.74624+00	\N
ccded165-ab00-40c4-a31c-6bfc8f1bdd89	d9e0115a-2ef8-4965-978f-7fd1f803f160	05a7c235-6f96-41a0-998c-d844cd6e05a5	FEE	-146	t	2026-12-27 18:06:33.74624+00	\N
b3b4f704-7575-4220-8efe-29f4bd20a6a7	d9e0115a-2ef8-4965-978f-7fd1f803f160	17ab38ab-2912-4992-a872-1b128b451834	CAPTURE	4000	t	2026-12-27 18:06:33.74624+00	\N
e324ca30-b48a-42da-bdfb-bd567eaa8a91	d9e0115a-2ef8-4965-978f-7fd1f803f160	569e29f8-dab6-4ff8-8cba-28090cc0a0b5	REFUND	-1000	t	2026-12-27 18:06:33.74624+00	\N
\.


--
-- Data for Name: payout_status_lines; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payout_status_lines (id, file_id, line_no, payout_id, status, amount_minor, return_reason, classification, classified_at, rule_set_version) FROM stdin;
02753602-699a-4b9c-ac7b-05a85902e013	287b5666-59ba-42f2-9773-8b6985c51f31	3	d9e0115a-2ef8-4965-978f-7fd1f803f160	PAID	12814	\N	ALREADY_RECORDED	2026-12-27 18:06:34.222034+00	recon-2
\.


--
-- Data for Name: payouts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.payouts (id, ledger_id, merchant_id, currency, payout_date, expected_arrival_date, status, amount_minor, item_count, destination_token, destination_last4, payout_transaction_id, reversal_transaction_id, payout_file_id, return_reason, created_by_api_key_id, outcome_by_api_key_id, created_at, submitted_at, paid_at, returned_at, canceled_at) FROM stdin;
b52409c2-8a65-44d0-9254-37f79f17ade8	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	USD	2026-12-28	2026-12-29	RETURNED	12814	8	dtok_fixturefixturefixture000	4242	0ae76d0b-4010-4cda-a919-c3966c855d3c	3f9b571f-6d9a-4e55-a650-ddbdb2bb7b70	9b7948b8-4bf5-354a-b790-a417377b052e	ACCOUNT_CLOSED	00000000-0000-0000-0000-000000000000	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.576505+00	2026-12-27 18:06:33.646469+00	\N	2026-12-27 18:06:33.696816+00	\N
d9e0115a-2ef8-4965-978f-7fd1f803f160	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	USD	2026-12-29	2026-12-30	PAID	12814	8	dtok_fixturefixturefixture001	4242	51814651-ac28-43ee-8201-d7fc9f77ea74	\N	366d49fd-582c-37aa-b46d-bb4f1a771fbc	\N	00000000-0000-0000-0000-000000000000	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.757498+00	2026-12-27 18:06:33.788352+00	2026-12-27 18:06:33.816128+00	\N	\N
\.


--
-- Data for Name: period_closing_balances; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.period_closing_balances (period_id, account_id, currency, posted_debits, posted_credits) FROM stdin;
39f09a75-367c-4d5e-872e-3646e834c6e4	2a3487ea-d37c-4424-a238-9e26c7b66c54	USD	2500	0
39f09a75-367c-4d5e-872e-3646e834c6e4	30b0feba-fd40-4e4b-bdf4-3a95b8f58355	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	5a93dd0b-5c80-4a62-8a2d-5c8a563cbee8	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	72ba73c2-8403-4c9d-835a-261af76bb88d	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	76ec2a26-9ef9-4b19-a1f9-5c79890ecef1	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	7c27b471-2061-441a-9e50-36553711f213	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	9d220a4b-d345-44bd-b3ca-e1a315fa8162	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	bbea8371-a57d-4e15-8396-32d7b9b0d267	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	ca8d0609-9a2e-463f-84c8-5b49a2879314	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	cfcdd58a-525e-431c-841d-27e6c74e4606	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	d650a269-df85-44a9-9696-9603c1c36c67	USD	0	2500
39f09a75-367c-4d5e-872e-3646e834c6e4	dfa2323b-bdeb-4983-bf0a-b2cf388ab418	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	f50d46db-9750-4437-ba0e-bf189f93b0c9	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	fa1eddaf-fd6e-4040-81bd-e835c0269156	USD	0	0
39f09a75-367c-4d5e-872e-3646e834c6e4	fd04abf2-63cf-4f61-b5e5-b429e77ff1e4	USD	0	0
\.


--
-- Data for Name: processor_callbacks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_callbacks (id, processor_code, processor_event_id, received_at, signature_verified, raw_body, status, processor_id, payment_id, attempt_id, processing_attempts, next_retry_at, processed_at, note, integration_id) FROM stdin;
328513e5-843b-4a35-af3d-f3e23783cb31	SIM-A	evt_ef05c8bcf7154b0ea14f502141cdbf5b	2026-12-27 18:06:30.002407+00	t	{"eventId":"evt_ef05c8bcf7154b0ea14f502141cdbf5b","operation":"AUTHORIZE","idempotencyKey":"pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_6d66a02f36c92e87a126df22663b6d36","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-27T18:06:29.978565400Z"}	APPLIED	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	d311c625-5217-45e2-b1ed-e6df0e88ebba	1	\N	2026-12-27 18:06:30.002407+00	applied as the outcome of AUTHORIZE	592d79b9-acf9-4747-bc76-735c5408de95
49610258-2c42-41a6-a113-e44437fd2e76	SIM-A	evt_97a16ce42c7f4c1994bd8e2c5c3f9404	2026-12-27 18:06:30.116131+00	t	{"eventId":"evt_97a16ce42c7f4c1994bd8e2c5c3f9404","operation":"CAPTURE","idempotencyKey":"pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_capture_1","outcome":"SUCCEEDED","reference":"cap_2_3063976349354e470b23771c8d7066bd","amountMinor":10000,"currency":"USD","occurredAt":"2026-12-27T18:06:30.104089300Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	3b69aaa9-1b99-4eb8-a809-8346925679aa	1	\N	2026-12-27 18:06:30.116131+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
45316585-eb81-4bee-a694-a38470fb2eb5	SIM-A	evt_19695287255842c189a3e712c7f9acda	2026-12-27 18:06:30.355077+00	t	{"eventId":"evt_19695287255842c189a3e712c7f9acda","operation":"REFUND","idempotencyKey":"pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_refund_03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5_1","outcome":"SUCCEEDED","reference":"ref_2_ab85add3fb496c2c5af2eda53cf834b7","amountMinor":3000,"currency":"USD","occurredAt":"2026-12-27T18:06:30.346305300Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	9d524845-56e1-48a4-b878-b62a42becaa8	1	\N	2026-12-27 18:06:30.355077+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
e01eb594-b185-47b4-a470-69ecd763f2bb	SIM-A	evt_a13c12b94147453aab4c5c774d58f674	2026-12-27 18:06:30.508109+00	t	{"eventId":"evt_a13c12b94147453aab4c5c774d58f674","operation":"AUTHORIZE","idempotencyKey":"pay_98354ef7-e0b6-4742-a3be-e793cac3e089_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_2168382a8526dd8ba8c42c9ae85361b8","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-27T18:06:30.500345300Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	98354ef7-e0b6-4742-a3be-e793cac3e089	1e54dce8-42d6-4d39-8dbc-7e6d34174064	1	\N	2026-12-27 18:06:30.508109+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
d5c16365-7e0e-41e4-86c7-b22d2c79ebe9	SIM-A	evt_af7cfff577bd414a99fa8f851d0e5d52	2026-12-27 18:06:30.548474+00	t	{"eventId":"evt_af7cfff577bd414a99fa8f851d0e5d52","operation":"CAPTURE","idempotencyKey":"pay_98354ef7-e0b6-4742-a3be-e793cac3e089_capture_1","outcome":"SUCCEEDED","reference":"cap_2_67ecc5420afcdcec880550abb82f165a","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-27T18:06:30.541386400Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	98354ef7-e0b6-4742-a3be-e793cac3e089	a602c4ba-31d8-4a55-bde8-5122302b0486	1	\N	2026-12-27 18:06:30.548474+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
f7a0c103-8220-4e05-9abe-af467039dce4	SIM-A	evt_423c5e7ee24f4568bea290940427e932	2026-12-27 18:06:30.657464+00	t	{"eventId":"evt_423c5e7ee24f4568bea290940427e932","operation":"REFUND","idempotencyKey":"pay_98354ef7-e0b6-4742-a3be-e793cac3e089_refund_7326a40b-d9a8-43ef-aba9-2d52a1574dc9_1","outcome":"SUCCEEDED","reference":"ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0","amountMinor":2000,"currency":"USD","occurredAt":"2026-12-27T18:06:30.651497400Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	98354ef7-e0b6-4742-a3be-e793cac3e089	20f07fcd-a998-48d7-a67c-f0bd8c97ee6b	1	\N	2026-12-27 18:06:30.657464+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
e2b7eccb-3a22-4cd0-81a1-8e24417fcc4f	SIM-A	evt_20389dac756547539823055b22fd8ac7	2026-12-27 18:06:30.753922+00	t	{"eventId":"evt_20389dac756547539823055b22fd8ac7","operation":"AUTHORIZE","idempotencyKey":"pay_9e31a889-b640-4bcc-97e5-cfb618fdef8d_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce","amountMinor":5000,"currency":"USD","occurredAt":"2026-12-27T18:06:30.747088Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	9e31a889-b640-4bcc-97e5-cfb618fdef8d	58c8a1ce-2ac9-4fe3-a346-eac0f5c88396	1	\N	2026-12-27 18:06:30.753922+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
c9bcc2a8-e475-4059-be2c-c75aac7a0e8a	SIM-A	evt_4e311fb06f8545b386c94fc0ed7e3eb2	2026-12-27 18:06:30.832666+00	t	{"eventId":"evt_4e311fb06f8545b386c94fc0ed7e3eb2","operation":"CAPTURE","idempotencyKey":"pay_9e31a889-b640-4bcc-97e5-cfb618fdef8d_capture_1","outcome":"SUCCEEDED","reference":"cap_2_8ec740491481b1e143562e8fbe6478e5","amountMinor":3500,"currency":"USD","occurredAt":"2026-12-27T18:06:30.826800600Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	9e31a889-b640-4bcc-97e5-cfb618fdef8d	76034962-5a42-48e7-886b-439ee091c5f5	1	\N	2026-12-27 18:06:30.832666+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
e41aa868-44c3-4441-9b8e-c52755260447	SIM-A	evt_3049147135ca425e8b1321292098283a	2026-12-27 18:06:30.935952+00	t	{"eventId":"evt_3049147135ca425e8b1321292098283a","operation":"AUTHORIZE","idempotencyKey":"pay_73faeb00-ceb2-4b44-8768-4bdfbdf65d93_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f5f817eb73afed79363f2efd2c4e0380","amountMinor":1500,"currency":"USD","occurredAt":"2026-12-27T18:06:30.930652Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	f82b5273-e1a2-49a4-ab14-c0db42786409	1	\N	2026-12-27 18:06:30.935952+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
b207ed6c-a73f-4504-bbc1-aae9b1050aba	SIM-A	evt_a11846a695084fe5845a777b3bc1af33	2026-12-27 18:06:31.002927+00	t	{"eventId":"evt_a11846a695084fe5845a777b3bc1af33","operation":"CANCEL","idempotencyKey":"pay_73faeb00-ceb2-4b44-8768-4bdfbdf65d93_cancel_1","outcome":"SUCCEEDED","reference":"can_2_3c6e9bdb68625bb9ef9f09b9cd73a212","occurredAt":"2026-12-27T18:06:30.997577800Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	73faeb00-ceb2-4b44-8768-4bdfbdf65d93	b3fe778c-26ef-44de-9bb1-07cafe2c1963	1	\N	2026-12-27 18:06:31.002927+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
d01a7427-7856-4415-b633-8404562a4e83	SIM-A	evt_ad5119f772504ed6ac10f1153b97e5ee	2026-12-27 18:06:31.073369+00	t	{"eventId":"evt_ad5119f772504ed6ac10f1153b97e5ee","operation":"AUTHORIZE","idempotencyKey":"pay_d0b2867b-95c8-4868-aa86-2f6dc76e38df_authorize_1","outcome":"SUCCEEDED","reference":"auth_2_f574603afb8dcfa1c8dbdc2a6627bde5","amountMinor":6000,"currency":"USD","occurredAt":"2026-12-27T18:06:31.066969900Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	d0b2867b-95c8-4868-aa86-2f6dc76e38df	2173369d-d3d2-4737-9e8d-c8a0a1608598	1	\N	2026-12-27 18:06:31.073369+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
dcb6eacc-38aa-46d1-8ccb-90607e3cfc82	SIM-A	evt_1d7791d4723c4293a9e2cb9b088a0431	2026-12-27 18:06:31.150423+00	t	{"eventId":"evt_1d7791d4723c4293a9e2cb9b088a0431","operation":"AUTHORIZE","idempotencyKey":"pay_812a9935-9b37-469d-9123-6452ebe28a6e_authorize_1","outcome":"DECLINED","reference":"auth_2_449a65cd3fb2fef277f8977dc4622653","occurredAt":"2026-12-27T18:06:31.144114Z"}	NO_OP	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	812a9935-9b37-469d-9123-6452ebe28a6e	376ef30b-a95c-4e27-9da1-9a0881c33017	1	\N	2026-12-27 18:06:31.150423+00	agrees with the recorded outcome	592d79b9-acf9-4747-bc76-735c5408de95
\.


--
-- Data for Name: processor_fee_schedules; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_fee_schedules (integration_id, currency, fee_bps, fee_fixed_minor, refund_fee_policy, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
592d79b9-acf9-4747-bc76-735c5408de95	USD	150	10	NONE	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.273427+00	2026-12-27 18:06:33.273427+00
\.


--
-- Data for Name: processor_integrations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at) FROM stdin;
592d79b9-acf9-4747-bc76-735c5408de95	SIM-A	http://localhost:55822	SIM-A	t	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:28.678324+00
6eebb63f-4188-4b3a-9fc1-b033beef33d5	SIM-B	http://localhost:55827	SIM-B	t	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:28.740596+00
\.


--
-- Data for Name: processors; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.processors (id, ledger_id, code, currency, receivable_account_id, priority, enabled, created_by_api_key_id, created_at, integration_id) FROM stdin;
d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	b8d499ec-541b-4798-b1e4-ddc98812df1a	SIM-A	USD	bbea8371-a57d-4e15-8396-32d7b9b0d267	0	t	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:28.711729+00	592d79b9-acf9-4747-bc76-735c5408de95
6082a396-453f-4aac-8391-6e08727bc975	b8d499ec-541b-4798-b1e4-ddc98812df1a	SIM-B	USD	7c27b471-2061-441a-9e50-36553711f213	1	t	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:28.761188+00	6eebb63f-4188-4b3a-9fc1-b033beef33d5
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
merchant-activity	1	\N	2026-12-27 18:06:20.252098+00
\.


--
-- Data for Name: reconciliation_breaks; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_breaks (id, ledger_id, currency, file_kind, kind, file_id, line_id, subject_type, subject_id, expected_minor, actual_minor, detail, dedupe_key, status, resolution, resolution_note, adjustment_transaction_id, opened_at, resolved_at, resolved_by_api_key_id, rule_set_version, approval_request_id) FROM stdin;
341033fd-fa08-46b7-93bd-17dd087e4246	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	SETTLEMENT_REPORT	AMOUNT_MISMATCH	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	ec078cff-fa36-4bb0-965e-83dc2a4cae88	SETTLEMENT_ITEM	f16067e3-d078-46a9-af99-17b41fad44c4	3500	3577	gross differs	SR:ec078cff-fa36-4bb0-965e-83dc2a4cae88	OPEN	\N	\N	\N	2026-12-27 18:06:34.018642+00	\N	\N	recon-2	\N
5c64bc0d-920b-45ed-850c-c442cc15da07	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	BANK_STATEMENT	AMBIGUOUS_MATCH	f9d4e081-03a3-4c83-9dfb-9ea117385576	d394fce5-1c20-4e74-8afc-50f0f53729bb	STATEMENT_LINE	d394fce5-1c20-4e74-8afc-50f0f53729bb	\N	10238	1 candidate; best: COMPOSITE SETTLEMENT_BATCH [66b8ace1-ef44-4c1b-9392-53694bed5636]	BS:d394fce5-1c20-4e74-8afc-50f0f53729bb	OPEN	\N	\N	\N	2026-12-27 18:06:34.469619+00	\N	\N	recon-2	\N
ae029bf2-751c-47d5-ac07-b07a5e425135	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	BANK_STATEMENT	CASH_BALANCE_DIFFERENCE	f9d4e081-03a3-4c83-9dfb-9ea117385576	\N	BANK_CASH	\N	120476	172976	closing 120476; bank cash 52500 + first opening 100000 + unrecognized lines 20476 = 172976	CASH:f9d4e081-03a3-4c83-9dfb-9ea117385576	OPEN	\N	\N	\N	2026-12-27 18:06:34.48205+00	\N	\N	recon-2	\N
56643cda-b1a1-4e82-849a-89b58f90cd66	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	BANK_STATEMENT	AMBIGUOUS_MATCH	f9d4e081-03a3-4c83-9dfb-9ea117385576	c6640be8-5352-4813-a02d-0867335b473e	STATEMENT_LINE	c6640be8-5352-4813-a02d-0867335b473e	\N	10238	1 candidate; best: COMPOSITE SETTLEMENT_BATCH [66b8ace1-ef44-4c1b-9392-53694bed5636]	BS:c6640be8-5352-4813-a02d-0867335b473e	RESOLVED	MATCHED_MANUALLY	matched to candidate 1 by approval 7c5d7460-92dd-4e71-8165-642468a32b8f	\N	2026-12-27 18:06:34.459234+00	2026-12-27 18:06:34.659353+00	3523cfa9-3082-4ee7-8687-a519731b38ab	recon-2	7c5d7460-92dd-4e71-8165-642468a32b8f
1cd434a0-ff20-4491-8307-b84b08dfc17c	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	BANK_STATEMENT	CASH_BALANCE_DIFFERENCE	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	\N	BANK_CASH	\N	106963	159463	closing 106963; bank cash 49224 + first opening 100000 + unrecognized lines 10239 = 159463	CASH:22a6d96c-1e38-42fa-a45a-0e3a91f770f9	OPEN	\N	\N	\N	2026-12-27 18:06:34.8414+00	\N	\N	recon-2	\N
2e7d82c6-322c-4c56-ab6b-181e9110768b	b8d499ec-541b-4798-b1e4-ddc98812df1a	USD	BANK_STATEMENT	UNEXPECTED_CREDIT	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	c795eeec-e3f8-44b5-a3aa-1363521fb35d	STATEMENT_LINE	c795eeec-e3f8-44b5-a3aa-1363521fb35d	\N	1	no matching key	BS:c795eeec-e3f8-44b5-a3aa-1363521fb35d	RESOLVED	WRITTEN_OFF	unidentified bank credit	1b92b73d-0fee-4c55-bd1b-3484c75f2aff	2026-12-27 18:06:34.829524+00	2026-12-27 18:06:35.00472+00	b9c09416-b610-4eb5-a90d-dceec671f592	recon-2	009dcadb-d0ca-44c7-8d59-e149684e7495
\.


--
-- Data for Name: reconciliation_events; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_events (id, ledger_id, kind, file_id, break_id, occurred_at) FROM stdin;
759aa385-19bb-40de-8297-6220a9285a3d	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_OPENED	\N	341033fd-fa08-46b7-93bd-17dd087e4246	2026-12-27 18:06:34.018642+00
2b855560-fc6a-405c-83ca-cabc6c14a999	b8d499ec-541b-4798-b1e4-ddc98812df1a	FILE_INGESTED	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	\N	2026-12-27 18:06:34.042839+00
aaafc7e1-8684-4203-a097-8a5be6220c3a	b8d499ec-541b-4798-b1e4-ddc98812df1a	FILE_INGESTED	287b5666-59ba-42f2-9773-8b6985c51f31	\N	2026-12-27 18:06:34.2247+00
517ad7f8-f9a1-4ca2-839d-5e563715bc7b	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_OPENED	\N	56643cda-b1a1-4e82-849a-89b58f90cd66	2026-12-27 18:06:34.459234+00
a8266df6-4d0a-4a6c-960b-273fcb45119e	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_OPENED	\N	5c64bc0d-920b-45ed-850c-c442cc15da07	2026-12-27 18:06:34.469619+00
f9f65cc0-dcaf-4f8b-97a0-ca7d2502962e	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_OPENED	\N	ae029bf2-751c-47d5-ac07-b07a5e425135	2026-12-27 18:06:34.48205+00
39e1ff70-5c96-4345-be1f-c82da633eee3	b8d499ec-541b-4798-b1e4-ddc98812df1a	FILE_INGESTED	f9d4e081-03a3-4c83-9dfb-9ea117385576	\N	2026-12-27 18:06:34.485685+00
39bc6923-0034-46eb-970d-c695ceb86e72	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_RESOLVED	\N	56643cda-b1a1-4e82-849a-89b58f90cd66	2026-12-27 18:06:34.659353+00
6ee02145-058f-4d07-b74f-40e3c0c6732c	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_OPENED	\N	2e7d82c6-322c-4c56-ab6b-181e9110768b	2026-12-27 18:06:34.829524+00
92ab23e4-0505-45a3-946d-bbe9a31811d7	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_OPENED	\N	1cd434a0-ff20-4491-8307-b84b08dfc17c	2026-12-27 18:06:34.8414+00
8b4e8734-191a-417e-90fb-f7566038a8ea	b8d499ec-541b-4798-b1e4-ddc98812df1a	FILE_INGESTED	22a6d96c-1e38-42fa-a45a-0e3a91f770f9	\N	2026-12-27 18:06:34.846661+00
4416e587-940b-493c-b501-ab7512736c0f	b8d499ec-541b-4798-b1e4-ddc98812df1a	BREAK_RESOLVED	\N	2e7d82c6-322c-4c56-ab6b-181e9110768b	2026-12-27 18:06:35.00472+00
\.


--
-- Data for Name: reconciliation_expectations; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_expectations (subject_type, subject_id, ledger_id, currency, source, file_id, expected_on, expected_minor, status, break_id, created_at, updated_at, rule_set_version) FROM stdin;
\.


--
-- Data for Name: reconciliation_match_candidates; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.reconciliation_match_candidates (id, break_id, rank, pass, subject_type, subject_ids, amount_minor, score, rule_set_version, created_at) FROM stdin;
73ab37dd-ee77-49c0-9b51-a244b48532c8	56643cda-b1a1-4e82-849a-89b58f90cd66	1	COMPOSITE	SETTLEMENT_BATCH	{66b8ace1-ef44-4c1b-9392-53694bed5636}	10238	{"amount": "EXACT", "subjects": 1, "pool_limit": 12, "max_subjects": 3, "integration_matched": false, "window_business_days": 2, "reverse_candidate_lines": 2, "date_distance_business_days": 0}	recon-2	2026-12-27 18:06:34.465071+00
4673b256-eeca-461f-ba9d-e5696f70f5ea	5c64bc0d-920b-45ed-850c-c442cc15da07	1	COMPOSITE	SETTLEMENT_BATCH	{66b8ace1-ef44-4c1b-9392-53694bed5636}	10238	{"amount": "EXACT", "subjects": 1, "pool_limit": 12, "max_subjects": 3, "integration_matched": false, "window_business_days": 2, "reverse_candidate_lines": 2, "date_distance_business_days": 0}	recon-2	2026-12-27 18:06:34.474072+00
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
1	1	2026-12-27 18:06:19.237149+00
\.


--
-- Data for Name: settlement_batches; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_batches (id, integration_id, ledger_id, processor_id, currency, settlement_date, status, gross_minor, fee_minor, net_minor, item_count, settlement_transaction_id, closed_by_api_key_id, created_at, closed_at) FROM stdin;
66b8ace1-ef44-4c1b-9392-53694bed5636	592d79b9-acf9-4747-bc76-735c5408de95	b8d499ec-541b-4798-b1e4-ddc98812df1a	d680ae17-ae90-4fd2-a4fd-8bf95e19b0f6	USD	2026-12-28	CLOSED	10500	262	10238	5	c37410ad-4ab0-4c66-951e-691afb3aa889	00000000-0000-0000-0000-000000000000	2026-12-27 18:06:33.381781+00	2026-12-27 18:06:33.456568+00
\.


--
-- Data for Name: settlement_items; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_items (id, batch_id, payment_id, refund_id, source_transaction_id, kind, gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, late, created_at) FROM stdin;
67f101dc-f3a4-4b8c-8c45-5929873313f7	66b8ace1-ef44-4c1b-9392-53694bed5636	2e01c05a-a2b1-47d9-a07f-2b1cc93190b0	\N	2df4c47a-6a4a-470c-a5af-8df34712d94a	CAPTURE	10000	160	9840	2026-12-27 18:06:30.124375+00	f	2026-12-27 18:06:33.381781+00
429f08ee-1803-4b64-88d9-60066a04276f	66b8ace1-ef44-4c1b-9392-53694bed5636	\N	03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5	9a8eee62-e0e9-4c8e-9d42-ee9559179b75	REFUND	-3000	0	-3000	2026-12-27 18:06:30.365958+00	f	2026-12-27 18:06:33.381781+00
6d305822-5769-4d4a-867b-73b9c7aa2ef0	66b8ace1-ef44-4c1b-9392-53694bed5636	98354ef7-e0b6-4742-a3be-e793cac3e089	\N	09ce5205-91d4-48e4-ae92-a203eee0fda0	CAPTURE	2000	40	1960	2026-12-27 18:06:30.551911+00	f	2026-12-27 18:06:33.381781+00
e66de8ae-6f08-4efa-94e3-19e1d46b949f	66b8ace1-ef44-4c1b-9392-53694bed5636	\N	7326a40b-d9a8-43ef-aba9-2d52a1574dc9	cccf23d1-4022-46e8-826b-8bf43d9e6d4c	REFUND	-2000	0	-2000	2026-12-27 18:06:30.661276+00	f	2026-12-27 18:06:33.381781+00
f16067e3-d078-46a9-af99-17b41fad44c4	66b8ace1-ef44-4c1b-9392-53694bed5636	9e31a889-b640-4bcc-97e5-cfb618fdef8d	\N	599a0deb-c723-4e6b-8332-5c4aefa0f0ad	CAPTURE	3500	62	3438	2026-12-27 18:06:30.836957+00	f	2026-12-27 18:06:33.381781+00
\.


--
-- Data for Name: settlement_report_lines; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_report_lines (id, file_id, line_no, settlement_date, batch_reference, processor_reference, merchant_reference, authorization_reference, operation, gross_minor, fee_minor, net_minor, currency, captured_at, classification, matched_item_id, classified_at, rule_set_version) FROM stdin;
27ebaea9-85d2-436b-8454-90d79570956b	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	3	2026-12-28	SIM-USD-20261228	cap_2_3063976349354e470b23771c8d7066bd	pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_capture_1	auth_2_6d66a02f36c92e87a126df22663b6d36	CAPTURE	10000	160	9840	USD	2026-12-27 18:06:30.104089+00	MATCHED	67f101dc-f3a4-4b8c-8c45-5929873313f7	2026-12-27 18:06:33.997783+00	recon-2
8561d128-160c-46b6-b42a-9a2a68a5d0bb	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	4	2026-12-28	SIM-USD-20261228	ref_2_ab85add3fb496c2c5af2eda53cf834b7	pay_2e01c05a-a2b1-47d9-a07f-2b1cc93190b0_refund_03c79ed8-b3b7-4ce1-abf2-c7b85817eaa5_1	auth_2_6d66a02f36c92e87a126df22663b6d36	REFUND	-3000	0	-3000	USD	2026-12-27 18:06:30.346305+00	MATCHED	429f08ee-1803-4b64-88d9-60066a04276f	2026-12-27 18:06:34.003735+00	recon-2
48e0bc28-5938-447d-b972-8216d6339f88	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	5	2026-12-28	SIM-USD-20261228	cap_2_67ecc5420afcdcec880550abb82f165a	pay_98354ef7-e0b6-4742-a3be-e793cac3e089_capture_1	auth_2_2168382a8526dd8ba8c42c9ae85361b8	CAPTURE	2000	40	1960	USD	2026-12-27 18:06:30.541386+00	MATCHED	6d305822-5769-4d4a-867b-73b9c7aa2ef0	2026-12-27 18:06:34.007427+00	recon-2
6849d933-1e18-4f7a-9998-d4ede15ebf12	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	6	2026-12-28	SIM-USD-20261228	ref_2_fe07b0c7c75ec1fe58aa641d9dc573c0	pay_98354ef7-e0b6-4742-a3be-e793cac3e089_refund_7326a40b-d9a8-43ef-aba9-2d52a1574dc9_1	auth_2_2168382a8526dd8ba8c42c9ae85361b8	REFUND	-2000	0	-2000	USD	2026-12-27 18:06:30.651497+00	MATCHED	e66de8ae-6f08-4efa-94e3-19e1d46b949f	2026-12-27 18:06:34.011108+00	recon-2
ec078cff-fa36-4bb0-965e-83dc2a4cae88	5b11cee9-bff9-4d09-9c3a-ed3658be7e0d	7	2026-12-28	SIM-USD-20261228	cap_2_8ec740491481b1e143562e8fbe6478e5	pay_9e31a889-b640-4bcc-97e5-cfb618fdef8d_capture_1	auth_2_5209ffa94b6e6d01eb98ba2405a9c4ce	CAPTURE	3577	62	3515	USD	2026-12-27 18:06:30.8268+00	AMOUNT_MISMATCH	f16067e3-d078-46a9-af99-17b41fad44c4	2026-12-27 18:06:34.014794+00	recon-2
\.


--
-- Data for Name: settlement_terms; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.settlement_terms (integration_id, currency, calendar_code, cutoff_local_time, settlement_lag_business_days, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
592d79b9-acf9-4747-bc76-735c5408de95	USD	FIX-UTC	23:59:00	0	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:33.250307+00	2026-12-27 18:06:33.250307+00
\.


--
-- Data for Name: verification_runs; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.verification_runs (id, ledger_id, trigger_kind, requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation, transactions_checked, entries_checked, accounts_checked, violation_count, violations, warnings) FROM stdin;
0395a60c-92cf-4ae3-a21d-3d7e87611ffb	b8d499ec-541b-4798-b1e4-ddc98812df1a	ON_DEMAND	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:35.088032+00	2026-12-27 18:06:35.244945+00	PASSED	repeatable read, read only	29	64	17	0	[]	[{"check": "cash_balance_difference", "detail": {"kind": "CASH_BALANCE_DIFFERENCE", "since": "2026-12-27T18:06:34.482050Z", "reason": "CLOSING_BALANCE_DIFFERS", "breakId": "ae029bf2-751c-47d5-ac07-b07a5e425135", "currency": "USD"}, "severity": "HIGH"}, {"check": "cash_balance_difference", "detail": {"kind": "CASH_BALANCE_DIFFERENCE", "since": "2026-12-27T18:06:34.841400Z", "reason": "CLOSING_BALANCE_DIFFERS", "breakId": "1cd434a0-ff20-4491-8307-b84b08dfc17c", "currency": "USD"}, "severity": "HIGH"}, {"check": "bank_cash_other_movements", "detail": {"reason": "BANK_CASH_MOVED_WITHOUT_STATEMENT", "currency": "USD", "accountId": "2a3487ea-d37c-4424-a238-9e26c7b66c54", "otherMinor": "52500"}, "severity": "MEDIUM"}]
\.


--
-- Data for Name: webhook_deliveries; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_deliveries (id, endpoint_id, event_id, event_type, payload, status, attempt_count, cycle_attempts, redeliveries, next_attempt_at, lease_id, lease_until, last_http_status, last_error_class, created_at, completed_at, max_attempts) FROM stdin;
946ddef8-9f6d-4c7b-b816-5f5b77969467	e3f6e8bc-12fc-4e3f-a5e0-a2bb2027ab9b	7d05c7da-4b27-4e6e-8ad5-ba7b7e859c6b	webhook.ping	{"id":"7d05c7da-4b27-4e6e-8ad5-ba7b7e859c6b","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-27T18:06:32.798952Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"e3f6e8bc-12fc-4e3f-a5e0-a2bb2027ab9b","merchant_id":"4b2f0c85-f19a-4559-a529-4d060cba145c"}}}	PENDING	1	1	0	2026-12-27 18:07:21.146837+00	\N	\N	500	\N	2026-12-27 18:06:32.80043+00	\N	9
470df036-2a91-4f8a-aad4-6341b6ba9603	d5869568-84a4-4545-b5cc-a508a4045221	ed01e2ea-89e4-4479-9ac8-07a22798efe8	webhook.ping	{"id":"ed01e2ea-89e4-4479-9ac8-07a22798efe8","type":"webhook.ping","api_version":"2026-12-01","created":"2026-12-27T18:06:32.781669Z","aggregate_version":0,"data":{"object":{"object":"webhook_endpoint","id":"d5869568-84a4-4545-b5cc-a508a4045221","merchant_id":"4b2f0c85-f19a-4559-a529-4d060cba145c"}}}	SUCCEEDED	1	1	0	\N	\N	\N	200	\N	2026-12-27 18:06:32.780801+00	2026-12-27 18:06:32.886838+00	9
\.


--
-- Data for Name: webhook_delivery_attempts; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id, signed_with, started_at, finished_at, http_status, latency_ms, error_class, response_excerpt) FROM stdin;
d068365f-2d0f-43b7-bd70-3cdfecddec2f	946ddef8-9f6d-4c7b-b816-5f5b77969467	1	0c192d42-6d35-4409-a06b-3f632de2c7c6	{fecd067a-34c4-4e5f-87a9-6b00d0afc170}	2026-12-27 18:06:32.807294+00	2026-12-27 18:06:32.886837+00	500	52	\N	{"received":true,"status":500}
b68601b9-a21b-4ba8-aaf2-4f3ab1cb4b23	470df036-2a91-4f8a-aad4-6341b6ba9603	1	071b30b9-37ad-4e39-9b70-75580a2f54a9	{8c245dca-32d0-4e90-b717-507c52aac663,436ec659-1e1e-4cc0-9e7f-60f9da16e2a3}	2026-12-27 18:06:32.807294+00	2026-12-27 18:06:32.886838+00	200	52	\N	{"received":true,"status":200}
\.


--
-- Data for Name: webhook_endpoints; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_endpoints (id, ledger_id, merchant_id, url, enabled_events, status, disabled_reason, created_by_api_key_id, updated_by_api_key_id, created_at, updated_at) FROM stdin;
d5869568-84a4-4545-b5cc-a508a4045221	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	http://127.0.0.1:55975/ok	{payment.captured,refund.succeeded}	ENABLED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:32.666936+00	2026-12-27 18:06:32.666936+00
e3f6e8bc-12fc-4e3f-a5e0-a2bb2027ab9b	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	http://127.0.0.1:55975/retry	{payment.refunded}	ENABLED	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:32.74205+00	2026-12-27 18:06:32.74205+00
30d18741-bebb-46bd-bde7-19060574df56	b8d499ec-541b-4798-b1e4-ddc98812df1a	4b2f0c85-f19a-4559-a529-4d060cba145c	http://127.0.0.1:55975/off	{payment.canceled}	DISABLED	MANUAL	eaf5a179-d889-42e5-a0cb-2012ca071fd8	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:32.762637+00	2026-12-27 18:06:33.128546+00
\.


--
-- Data for Name: webhook_idempotency_keys; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_idempotency_keys (api_key_id, idempotency_key, operation, request_fingerprint, resource_id, response_status, response_body, response_location, created_at, completed_at) FROM stdin;
eaf5a179-d889-42e5-a0cb-2012ca071fd8	904573e4-35ce-47bc-866f-a6de2ef890ab	CREATE_ENDPOINT	\\x8644d68351a711a710bd3ccbc7c1d62917ae0ce55ee61e15cf2ea9c372d85886	d5869568-84a4-4545-b5cc-a508a4045221	201	{"endpoint":{"id":"d5869568-84a4-4545-b5cc-a508a4045221","merchantId":"4b2f0c85-f19a-4559-a529-4d060cba145c","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","url":"http://127.0.0.1:55975/ok","enabledEvents":["payment.captured","refund.succeeded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"436ec659-1e1e-4cc0-9e7f-60f9da16e2a3","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T18:06:32.666936Z"}],"createdAt":"2026-12-27T18:06:32.666936Z","updatedAt":"2026-12-27T18:06:32.666936Z"},"secret":null}	/v1/webhook-endpoints/d5869568-84a4-4545-b5cc-a508a4045221	2026-12-27 18:06:32.666936+00	2026-12-27 18:06:32.666936+00
eaf5a179-d889-42e5-a0cb-2012ca071fd8	0ba2d292-2d06-4e2f-9cc6-b6388d89fc5b	ROTATE_SECRET	\\xaec026c357d78071abdfccd81b6cb2c44757481abbcfcd1b1a181bde0be453d7	8c245dca-32d0-4e90-b717-507c52aac663	201	{"endpointId":"d5869568-84a4-4545-b5cc-a508a4045221","secretId":"8c245dca-32d0-4e90-b717-507c52aac663","secrets":[{"id":"8c245dca-32d0-4e90-b717-507c52aac663","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T18:06:32.715999Z"},{"id":"436ec659-1e1e-4cc0-9e7f-60f9da16e2a3","status":"RETIRING","retiresAt":"2026-12-28T18:06:32.715999Z","createdAt":"2026-12-27T18:06:32.666936Z"}],"secret":null}	/v1/webhook-endpoints/d5869568-84a4-4545-b5cc-a508a4045221	2026-12-27 18:06:32.715999+00	2026-12-27 18:06:32.715999+00
eaf5a179-d889-42e5-a0cb-2012ca071fd8	c1a3b7c4-bd46-4200-a7e0-ee49f73091d5	CREATE_ENDPOINT	\\x39cc6a7766f9ae30d3ba7838bc5c8fb96b5b59e1c89b6dfb10a791ce37353e9a	e3f6e8bc-12fc-4e3f-a5e0-a2bb2027ab9b	201	{"endpoint":{"id":"e3f6e8bc-12fc-4e3f-a5e0-a2bb2027ab9b","merchantId":"4b2f0c85-f19a-4559-a529-4d060cba145c","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","url":"http://127.0.0.1:55975/retry","enabledEvents":["payment.refunded"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"fecd067a-34c4-4e5f-87a9-6b00d0afc170","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T18:06:32.742050Z"}],"createdAt":"2026-12-27T18:06:32.742050Z","updatedAt":"2026-12-27T18:06:32.742050Z"},"secret":null}	/v1/webhook-endpoints/e3f6e8bc-12fc-4e3f-a5e0-a2bb2027ab9b	2026-12-27 18:06:32.74205+00	2026-12-27 18:06:32.74205+00
eaf5a179-d889-42e5-a0cb-2012ca071fd8	fa903172-8403-4101-b985-815da88737f3	CREATE_ENDPOINT	\\xa60a4a7e52b91573cf90da804ee5f779d4040b22424d75be360a7f2c2f7fea9e	30d18741-bebb-46bd-bde7-19060574df56	201	{"endpoint":{"id":"30d18741-bebb-46bd-bde7-19060574df56","merchantId":"4b2f0c85-f19a-4559-a529-4d060cba145c","ledgerId":"b8d499ec-541b-4798-b1e4-ddc98812df1a","url":"http://127.0.0.1:55975/off","enabledEvents":["payment.canceled"],"status":"ENABLED","disabledReason":null,"secrets":[{"id":"fa87ce7c-dcdc-4378-82f3-3645106588da","status":"ACTIVE","retiresAt":null,"createdAt":"2026-12-27T18:06:32.762637Z"}],"createdAt":"2026-12-27T18:06:32.762637Z","updatedAt":"2026-12-27T18:06:32.762637Z"},"secret":null}	/v1/webhook-endpoints/30d18741-bebb-46bd-bde7-19060574df56	2026-12-27 18:06:32.762637+00	2026-12-27 18:06:32.762637+00
\.


--
-- Data for Name: webhook_secrets; Type: TABLE DATA; Schema: ledger; Owner: ledgerline_owner
--

COPY ledger.webhook_secrets (id, endpoint_id, key_id, nonce, secret_ciphertext, status, retires_at, created_by_api_key_id, created_at) FROM stdin;
436ec659-1e1e-4cc0-9e7f-60f9da16e2a3	d5869568-84a4-4545-b5cc-a508a4045221	test	\\xa6dca59f921a389164ecceb1	\\x0117b7e9d549589691d4e0855d3c6c9cf726ea3854d8f9c1cc2f8715e87a50e8d857c09458501aebde37d3661d349ee99ad55fe9b14a2628ae3126b57f8601e798	RETIRING	2026-12-28 18:06:32.715999+00	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:32.666936+00
8c245dca-32d0-4e90-b717-507c52aac663	d5869568-84a4-4545-b5cc-a508a4045221	test	\\x8ab8850be8e7458b131d0550	\\x9e45ecf11d1a3468edda0c3500a14a46c2882052d24a681c5331cf5b807f2482b7f0cf36b0ece9478c490f2c2cdb2d405609f4bf40ed7563f981b25eebee5a5437	ACTIVE	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:32.715999+00
fecd067a-34c4-4e5f-87a9-6b00d0afc170	e3f6e8bc-12fc-4e3f-a5e0-a2bb2027ab9b	test	\\xc0bfa7db2936db6c9e777c2c	\\x33883ce22c2dc4e6f4ff378d43efe2347b7e23f01af1604680bead8974db5f747cb915acb8590dbb6adfabbe5802de3fe60c8bf2e65e33c7d88777994468abce6d	ACTIVE	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:32.74205+00
fa87ce7c-dcdc-4378-82f3-3645106588da	30d18741-bebb-46bd-bde7-19060574df56	test	\\x5ae04373d9849038a225c243	\\x661a3794711fa48845afec2bbc9f4a1db33ffd9568739d68d6b2276482d0758c1362e55ff402c9370216864175c8c58819a2171217721310d216ed09766afed155	ACTIVE	\N	eaf5a179-d889-42e5-a0cb-2012ca071fd8	2026-12-27 18:06:32.762637+00
\.


--
-- Name: batch_job_execution_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_job_execution_seq', 5, true);


--
-- Name: batch_job_instance_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_job_instance_seq', 5, true);


--
-- Name: batch_step_execution_seq; Type: SEQUENCE SET; Schema: batch; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('batch.batch_step_execution_seq', 10, true);


--
-- Name: ledger_transactions_booking_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.ledger_transactions_booking_seq_seq', 29, true);


--
-- Name: outbox_events_seq_seq; Type: SEQUENCE SET; Schema: ledger; Owner: ledgerline_owner
--

SELECT pg_catalog.setval('ledger.outbox_events_seq_seq', 88, true);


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
-- Name: approval_events approval_events_one_per_status; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_events
    ADD CONSTRAINT approval_events_one_per_status UNIQUE (approval_request_id, status);


--
-- Name: approval_events approval_events_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_events
    ADD CONSTRAINT approval_events_pkey PRIMARY KEY (id);


--
-- Name: approval_policy approval_policy_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_policy
    ADD CONSTRAINT approval_policy_pkey PRIMARY KEY (id);


--
-- Name: approval_requests approval_requests_match_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_match_key UNIQUE (executed_match_id);


--
-- Name: approval_requests approval_requests_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_pkey PRIMARY KEY (id);


--
-- Name: approval_requests approval_requests_transaction_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_transaction_key UNIQUE (executed_transaction_id);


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
-- Name: bank_statement_lines bank_statement_lines_manual_approval_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.bank_statement_lines
    ADD CONSTRAINT bank_statement_lines_manual_approval_key UNIQUE (manual_approval_id);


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
-- Name: ledger_transactions ledger_transactions_approval_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_approval_key UNIQUE (approval_request_id);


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
-- Name: reconciliation_breaks reconciliation_breaks_approval_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_approval_key UNIQUE (approval_request_id);


--
-- Name: reconciliation_breaks reconciliation_breaks_approved; Type: CHECK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ledger.reconciliation_breaks
    ADD CONSTRAINT reconciliation_breaks_approved CHECK (((approval_request_id IS NOT NULL) = COALESCE((resolution = ANY (ARRAY['WRITTEN_OFF'::text, 'MATCHED_MANUALLY'::text])), false))) NOT VALID;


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
-- Name: reconciliation_match_candidates reconciliation_match_candidates_pkey; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_match_candidates
    ADD CONSTRAINT reconciliation_match_candidates_pkey PRIMARY KEY (id);


--
-- Name: reconciliation_match_candidates reconciliation_match_candidates_rank_key; Type: CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_match_candidates
    ADD CONSTRAINT reconciliation_match_candidates_rank_key UNIQUE (break_id, rank);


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
-- Name: approval_requests_ledger_created; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX approval_requests_ledger_created ON ledger.approval_requests USING btree (ledger_id, created_at, id);


--
-- Name: approval_requests_one_live_per_break; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE UNIQUE INDEX approval_requests_one_live_per_break ON ledger.approval_requests USING btree (break_id) WHERE ((break_id IS NOT NULL) AND (status = ANY (ARRAY['PROPOSED'::text, 'APPROVED'::text, 'EXECUTED'::text])));


--
-- Name: approval_requests_proposed; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX approval_requests_proposed ON ledger.approval_requests USING btree (expires_at) WHERE (status = 'PROPOSED'::text);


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
-- Name: reconciliation_match_candidates_subjects; Type: INDEX; Schema: ledger; Owner: ledgerline_owner
--

CREATE INDEX reconciliation_match_candidates_subjects ON ledger.reconciliation_match_candidates USING gin (subject_ids);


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
-- Name: approval_events approval_events_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER approval_events_guarded BEFORE DELETE OR UPDATE ON ledger.approval_events FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();


--
-- Name: approval_events approval_events_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER approval_events_no_truncate BEFORE TRUNCATE ON ledger.approval_events FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: approval_events approval_events_outbox_complete; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER approval_events_outbox_complete AFTER INSERT ON ledger.approval_events DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('approval_events');


--
-- Name: approval_policy approval_policy_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER approval_policy_guarded BEFORE DELETE OR UPDATE ON ledger.approval_policy FOR EACH ROW EXECUTE FUNCTION ledger.guard_reconciliation_record();


--
-- Name: approval_policy approval_policy_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER approval_policy_no_truncate BEFORE TRUNCATE ON ledger.approval_policy FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


--
-- Name: approval_requests approval_requests_consistent; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER approval_requests_consistent AFTER INSERT OR UPDATE OF status ON ledger.approval_requests DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_approval_request();


--
-- Name: approval_requests approval_requests_event_recorded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER approval_requests_event_recorded AFTER INSERT OR UPDATE OF status ON ledger.approval_requests DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_approval_event();


--
-- Name: approval_requests approval_requests_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER approval_requests_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.approval_requests FOR EACH ROW EXECUTE FUNCTION ledger.guard_approval_request();


--
-- Name: approval_requests approval_requests_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER approval_requests_no_truncate BEFORE TRUNCATE ON ledger.approval_requests FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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

CREATE TRIGGER bank_statement_lines_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.bank_statement_lines FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line('classification', 'matched_batch_id', 'matched_payout_id', 'transaction_id', 'late', 'classified_at', 'rule_set_version');


--
-- Name: bank_statement_lines bank_statement_lines_manual_match_approved; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER bank_statement_lines_manual_match_approved AFTER UPDATE OF manual_approval_id ON ledger.bank_statement_lines DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_manual_match_line();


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
-- Name: ledger_transactions ledger_transactions_protected_adjustment; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER ledger_transactions_protected_adjustment AFTER INSERT ON ledger.ledger_transactions DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = 'ADJUSTMENT'::text)) EXECUTE FUNCTION ledger.check_protected_adjustment();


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

CREATE TRIGGER payout_status_lines_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.payout_status_lines FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line('classification', 'classified_at', 'rule_set_version');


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
-- Name: reconciliation_breaks reconciliation_breaks_ambiguous_candidates; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER reconciliation_breaks_ambiguous_candidates AFTER INSERT ON ledger.reconciliation_breaks DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((new.kind = 'AMBIGUOUS_MATCH'::text)) EXECUTE FUNCTION ledger.check_ambiguous_break_candidates();


--
-- Name: reconciliation_breaks reconciliation_breaks_approval_checked; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE CONSTRAINT TRIGGER reconciliation_breaks_approval_checked AFTER UPDATE OF status ON ledger.reconciliation_breaks DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION ledger.check_break_approval();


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
-- Name: reconciliation_match_candidates reconciliation_match_candidates_guarded; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_match_candidates_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.reconciliation_match_candidates FOR EACH ROW EXECUTE FUNCTION ledger.guard_match_candidate();


--
-- Name: reconciliation_match_candidates reconciliation_match_candidates_no_truncate; Type: TRIGGER; Schema: ledger; Owner: ledgerline_owner
--

CREATE TRIGGER reconciliation_match_candidates_no_truncate BEFORE TRUNCATE ON ledger.reconciliation_match_candidates FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();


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

CREATE TRIGGER settlement_report_lines_guarded BEFORE INSERT OR DELETE OR UPDATE ON ledger.settlement_report_lines FOR EACH ROW EXECUTE FUNCTION ledger.guard_staged_line('classification', 'matched_item_id', 'classified_at', 'rule_set_version');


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
-- Name: approval_events approval_events_approval_request_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_events
    ADD CONSTRAINT approval_events_approval_request_id_fkey FOREIGN KEY (approval_request_id) REFERENCES ledger.approval_requests(id);


--
-- Name: approval_events approval_events_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_events
    ADD CONSTRAINT approval_events_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: approval_requests approval_requests_break_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_break_id_fkey FOREIGN KEY (break_id) REFERENCES ledger.reconciliation_breaks(id);


--
-- Name: approval_requests approval_requests_candidate_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_candidate_id_fkey FOREIGN KEY (candidate_id) REFERENCES ledger.reconciliation_match_candidates(id);


--
-- Name: approval_requests approval_requests_decided_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_decided_by_api_key_id_fkey FOREIGN KEY (decided_by_api_key_id) REFERENCES ledger.api_keys(id);


--
-- Name: approval_requests approval_requests_ledger_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_ledger_id_fkey FOREIGN KEY (ledger_id) REFERENCES ledger.ledgers(id);


--
-- Name: approval_requests approval_requests_requested_by_api_key_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.approval_requests
    ADD CONSTRAINT approval_requests_requested_by_api_key_id_fkey FOREIGN KEY (requested_by_api_key_id) REFERENCES ledger.api_keys(id);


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
-- Name: reconciliation_match_candidates reconciliation_match_candidates_break_id_fkey; Type: FK CONSTRAINT; Schema: ledger; Owner: ledgerline_owner
--

ALTER TABLE ONLY ledger.reconciliation_match_candidates
    ADD CONSTRAINT reconciliation_match_candidates_break_id_fkey FOREIGN KEY (break_id) REFERENCES ledger.reconciliation_breaks(id);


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
-- Name: FUNCTION check_ambiguous_break_candidates(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_ambiguous_break_candidates() FROM PUBLIC;


--
-- Name: FUNCTION check_approval_event(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_approval_event() FROM PUBLIC;


--
-- Name: FUNCTION check_approval_request(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_approval_request() FROM PUBLIC;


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
-- Name: FUNCTION check_break_approval(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_break_approval() FROM PUBLIC;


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
-- Name: FUNCTION check_manual_match_line(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_manual_match_line() FROM PUBLIC;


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
-- Name: FUNCTION check_protected_adjustment(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.check_protected_adjustment() FROM PUBLIC;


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
-- Name: FUNCTION guard_approval_request(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_approval_request() FROM PUBLIC;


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
-- Name: FUNCTION guard_match_candidate(); Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

REVOKE ALL ON FUNCTION ledger.guard_match_candidate() FROM PUBLIC;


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
-- Name: TABLE approval_events; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.approval_events TO ledgerline_app;


--
-- Name: TABLE approval_policy; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.approval_policy TO ledgerline_app;


--
-- Name: TABLE approval_policy_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.approval_policy_view TO ledgerline_app;


--
-- Name: TABLE approval_requests; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: COLUMN approval_requests.status; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(status) ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: COLUMN approval_requests.decided_by_api_key_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(decided_by_api_key_id) ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: COLUMN approval_requests.decided_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(decided_at) ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: COLUMN approval_requests.decision_note; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(decision_note) ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: COLUMN approval_requests.executed_transaction_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(executed_transaction_id) ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: COLUMN approval_requests.executed_match_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(executed_match_id) ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: COLUMN approval_requests.executed_at; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(executed_at) ON TABLE ledger.approval_requests TO ledgerline_app;


--
-- Name: TABLE approval_requests_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.approval_requests_view TO ledgerline_app;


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
-- Name: COLUMN bank_statement_lines.rule_set_version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(rule_set_version) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


--
-- Name: COLUMN bank_statement_lines.manual_approval_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(manual_approval_id) ON TABLE ledger.bank_statement_lines TO ledgerline_app;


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
-- Name: COLUMN reconciliation_breaks.approval_request_id; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(approval_request_id) ON TABLE ledger.reconciliation_breaks TO ledgerline_app;


--
-- Name: TABLE approved_resolutions_view; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT ON TABLE ledger.approved_resolutions_view TO ledgerline_app;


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
-- Name: COLUMN payout_status_lines.rule_set_version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(rule_set_version) ON TABLE ledger.payout_status_lines TO ledgerline_app;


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
-- Name: TABLE reconciliation_match_candidates; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT SELECT,INSERT ON TABLE ledger.reconciliation_match_candidates TO ledgerline_app;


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
-- Name: COLUMN settlement_report_lines.rule_set_version; Type: ACL; Schema: ledger; Owner: ledgerline_owner
--

GRANT UPDATE(rule_set_version) ON TABLE ledger.settlement_report_lines TO ledgerline_app;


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

\unrestrict XzkpF5yjn7bhcjsPP5gAubNhxHGG4Kf1UvP6nfgIKcwI7d8U0QkXSNyfBZ9nkv7

