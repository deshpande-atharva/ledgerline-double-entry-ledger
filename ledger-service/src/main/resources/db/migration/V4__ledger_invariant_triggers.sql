-- Error codes raised by these triggers (SQLSTATE class LL):
--   LL001 transaction lacks a debit or a credit entry
--   LL002 transaction does not balance in a currency for a status
--   LL003 transaction has fewer than two entries
--   LL010 entry delete rejected
--   LL011 entry update rejected
--   LL012 truncate rejected
--   LL020 transaction update rejected
--   LL021 transaction delete rejected

CREATE FUNCTION ledger.check_transaction_balanced() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE CONSTRAINT TRIGGER entries_transaction_balanced
    AFTER INSERT OR UPDATE ON ledger.entries
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_transaction_balanced();

CREATE FUNCTION ledger.check_transaction_has_entries() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE CONSTRAINT TRIGGER ledger_transactions_has_entries
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_transaction_has_entries();

CREATE FUNCTION ledger.guard_entry_immutability() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER entries_immutable
    BEFORE UPDATE OR DELETE ON ledger.entries
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_entry_immutability();

CREATE FUNCTION ledger.guard_transaction_immutability() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER ledger_transactions_immutable
    BEFORE UPDATE OR DELETE ON ledger.ledger_transactions
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_transaction_immutability();

CREATE FUNCTION ledger.reject_truncate() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION 'truncate of %.% rejected; the table is append-only', TG_TABLE_SCHEMA, TG_TABLE_NAME
        USING ERRCODE = 'LL012';
END;
$$;

CREATE TRIGGER entries_no_truncate
    BEFORE TRUNCATE ON ledger.entries
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE TRIGGER ledger_transactions_no_truncate
    BEFORE TRUNCATE ON ledger.ledger_transactions
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

REVOKE ALL ON FUNCTION ledger.check_transaction_balanced(), ledger.check_transaction_has_entries(),
    ledger.guard_entry_immutability(), ledger.guard_transaction_immutability(),
    ledger.reject_truncate() FROM PUBLIC;
