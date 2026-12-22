-- Error codes raised here (SQLSTATE class LL):
--   LL060 hold insert or state transition rejected (created AUTHORIZED; AUTHORIZED -> one terminal state)
--   LL061 hold delete rejected
--   LL062 hold inconsistent with its authorization or capture transaction at commit
--   LL063 hold authorization or capture transaction without a hold referencing it
--   LL064 archive requested for a transaction that is not a pending hold authorization

CREATE TABLE ledger.holds (
    id                           uuid        PRIMARY KEY,
    ledger_id                    uuid        NOT NULL REFERENCES ledger.ledgers (id),
    authorization_transaction_id uuid        NOT NULL,
    source_account_id            uuid        NOT NULL,
    destination_account_id       uuid        NOT NULL,
    currency                     char(3)     NOT NULL,
    authorized_amount_minor      bigint      NOT NULL,
    state                        text        NOT NULL,
    captured_amount_minor        bigint,
    capture_transaction_id       uuid,
    expires_at                   timestamptz NOT NULL,
    created_by_api_key_id        uuid        NOT NULL REFERENCES ledger.api_keys (id),
    closed_by_api_key_id         uuid        REFERENCES ledger.api_keys (id),
    created_at                   timestamptz NOT NULL DEFAULT now(),
    closed_at                    timestamptz,
    CONSTRAINT holds_authorized_amount_positive CHECK (authorized_amount_minor > 0),
    CONSTRAINT holds_state_valid CHECK (state IN ('AUTHORIZED', 'CAPTURED', 'RELEASED', 'EXPIRED')),
    CONSTRAINT holds_distinct_accounts CHECK (source_account_id <> destination_account_id),
    CONSTRAINT holds_state_consistent CHECK (
        (state = 'AUTHORIZED'
            AND captured_amount_minor IS NULL AND capture_transaction_id IS NULL
            AND closed_at IS NULL AND closed_by_api_key_id IS NULL)
        OR (state = 'CAPTURED'
            AND captured_amount_minor IS NOT NULL AND capture_transaction_id IS NOT NULL
            AND captured_amount_minor > 0 AND captured_amount_minor <= authorized_amount_minor
            AND closed_at IS NOT NULL AND closed_by_api_key_id IS NOT NULL)
        OR (state IN ('RELEASED', 'EXPIRED')
            AND captured_amount_minor IS NULL AND capture_transaction_id IS NULL
            AND closed_at IS NOT NULL AND closed_by_api_key_id IS NOT NULL)),
    CONSTRAINT holds_authorization_transaction_key UNIQUE (authorization_transaction_id),
    CONSTRAINT holds_capture_transaction_key UNIQUE (capture_transaction_id),
    CONSTRAINT holds_authorization_fk FOREIGN KEY (authorization_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT holds_capture_fk FOREIGN KEY (capture_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT holds_source_fk FOREIGN KEY (source_account_id, ledger_id, currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT holds_destination_fk FOREIGN KEY (destination_account_id, ledger_id, currency)
        REFERENCES ledger.accounts (id, ledger_id, currency)
);

-- The expiry job scans authorized holds by expiry time.
CREATE INDEX holds_authorized_expiry_idx ON ledger.holds (expires_at) WHERE state = 'AUTHORIZED';
CREATE INDEX holds_ledger_idx ON ledger.holds (ledger_id);

CREATE FUNCTION ledger.guard_hold_lifecycle() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER holds_lifecycle
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.holds
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_hold_lifecycle();

CREATE TRIGGER holds_no_truncate
    BEFORE TRUNCATE ON ledger.holds
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- At commit, a hold and its transactions agree:
--   AUTHORIZED: the authorization transaction is PENDING with exactly a pending debit of the source
--               and a pending credit of the destination for the authorized amount;
--   terminal:   the authorization transaction is ARCHIVED and all its entries are DISCARDED;
--   CAPTURED:   the capture transaction is a POSTED HOLD_CAPTURE moving exactly the captured
--               amount from source to destination.
CREATE FUNCTION ledger.check_hold(p_hold_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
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

CREATE FUNCTION ledger.check_hold_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_hold(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER holds_consistent_with_transactions
    AFTER INSERT OR UPDATE ON ledger.holds
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_hold_row();

-- A hold transaction exists only together with its hold, and archiving an authorization is only
-- valid together with closing the hold.
CREATE FUNCTION ledger.check_hold_transaction(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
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

CREATE FUNCTION ledger.check_hold_transaction_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_hold_transaction(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_transactions_hold_linked
    AFTER INSERT OR UPDATE ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind IN ('HOLD_AUTHORIZATION', 'HOLD_CAPTURE'))
    EXECUTE FUNCTION ledger.check_hold_transaction_row();

-- One entries trigger re-checks every linked transaction kind when entries are written, so entries
-- appended later in another database transaction cannot break a reversal or a hold.
DROP TRIGGER entries_reversal_mirrors_target ON ledger.entries;
DROP FUNCTION ledger.check_reversal_entry();

CREATE FUNCTION ledger.check_linked_transaction_entry() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    txn_kind text;
BEGIN
    SELECT kind INTO txn_kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id;
    IF txn_kind = 'REVERSAL' THEN
        PERFORM ledger.check_reversal(NEW.transaction_id);
    ELSIF txn_kind IN ('HOLD_AUTHORIZATION', 'HOLD_CAPTURE') THEN
        PERFORM ledger.check_hold_transaction(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER entries_linked_transaction_consistent
    AFTER INSERT OR UPDATE ON ledger.entries
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_linked_transaction_entry();

-- The runtime role has no UPDATE on entries or transactions. Closing a hold archives its pending
-- authorization through this function, which runs with the owner's rights, changes nothing but
-- those two statuses, and returns the discarded entries so the caller can adjust balances.
CREATE FUNCTION ledger.archive_hold_authorization(p_transaction_id uuid)
    RETURNS TABLE (discarded_account_id uuid, discarded_direction text, discarded_amount_minor bigint)
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp AS
$$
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

REVOKE ALL ON FUNCTION ledger.guard_hold_lifecycle(), ledger.check_hold(uuid),
    ledger.check_hold_row(), ledger.check_hold_transaction(uuid), ledger.check_hold_transaction_row(),
    ledger.check_linked_transaction_entry(), ledger.archive_hold_authorization(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ledger.archive_hold_authorization(uuid) TO ledgerline_app;
-- The deferred checks run with the privileges of the role whose change fired them, so the runtime
-- role calls these read-only check functions through its triggers.
GRANT EXECUTE ON FUNCTION ledger.check_reversal(uuid), ledger.check_hold(uuid),
    ledger.check_hold_transaction(uuid) TO ledgerline_app;

REVOKE ALL ON ledger.holds FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.holds TO ledgerline_app;
GRANT UPDATE (state, captured_amount_minor, capture_transaction_id, closed_by_api_key_id, closed_at)
    ON ledger.holds TO ledgerline_app;
