-- Error codes raised here (SQLSTATE class LL):
--   LL040 reversal target is not reversible (not POSTED, a reversal itself, or effective later)
--   LL041 reversal entries are not the exact mirror of the target's posted entries

ALTER TABLE ledger.ledger_transactions
    ADD COLUMN kind text NOT NULL DEFAULT 'STANDARD',
    ADD COLUMN reverses_transaction_id uuid,
    ADD COLUMN adjusts_transaction_id uuid,
    ADD COLUMN reason text,
    ADD CONSTRAINT ledger_transactions_kind_valid CHECK (
        kind IN ('STANDARD', 'HOLD_AUTHORIZATION', 'HOLD_CAPTURE', 'REVERSAL', 'ADJUSTMENT',
                 'FX_CONVERSION')),
    ADD CONSTRAINT ledger_transactions_reversal_link CHECK (
        (kind = 'REVERSAL') = (reverses_transaction_id IS NOT NULL)),
    ADD CONSTRAINT ledger_transactions_adjustment_reason CHECK (
        kind <> 'ADJUSTMENT' OR (reason IS NOT NULL AND length(btrim(reason)) > 0)),
    ADD CONSTRAINT ledger_transactions_adjustment_link CHECK (
        adjusts_transaction_id IS NULL OR kind = 'ADJUSTMENT'),
    ADD CONSTRAINT ledger_transactions_reason_length CHECK (reason IS NULL OR length(reason) <= 500),
    ADD CONSTRAINT ledger_transactions_not_self_linked CHECK (
        reverses_transaction_id IS DISTINCT FROM id AND adjusts_transaction_id IS DISTINCT FROM id),
    -- Composite target: links carry the ledger, so a reversal or adjustment can only reference a
    -- transaction of its own ledger.
    ADD CONSTRAINT ledger_transactions_id_ledger_key UNIQUE (id, ledger_id);

ALTER TABLE ledger.ledger_transactions
    ADD CONSTRAINT ledger_transactions_reverses_fk FOREIGN KEY (reverses_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    ADD CONSTRAINT ledger_transactions_adjusts_fk FOREIGN KEY (adjusts_transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id);

-- Reversed at most once.
CREATE UNIQUE INDEX ledger_transactions_reverses_key
    ON ledger.ledger_transactions (reverses_transaction_id)
    WHERE reverses_transaction_id IS NOT NULL;

CREATE INDEX ledger_transactions_adjusts_idx
    ON ledger.ledger_transactions (adjusts_transaction_id)
    WHERE adjusts_transaction_id IS NOT NULL;

COMMENT ON COLUMN ledger.ledger_transactions.kind IS
    'Immutable. STANDARD and ADJUSTMENT come from the posting API; the other kinds only from their own operations.';

-- A reversal must mirror its target: the same multiset of (account, currency, amount) as the
-- target's POSTED entries, with every direction flipped, all POSTED. The target must be POSTED,
-- must not itself be a reversal, and must not be effective after the reversal.
CREATE FUNCTION ledger.check_reversal(p_reversal_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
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

CREATE FUNCTION ledger.check_reversal_on_insert() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_reversal(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_transactions_reversal_mirrors_target
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind = 'REVERSAL')
    EXECUTE FUNCTION ledger.check_reversal_on_insert();

-- Entries appended to a reversal later, in another database transaction, are checked as well: the
-- extra entries break the mirror.
CREATE FUNCTION ledger.check_reversal_entry() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF (SELECT kind FROM ledger.ledger_transactions WHERE id = NEW.transaction_id) = 'REVERSAL' THEN
        PERFORM ledger.check_reversal(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER entries_reversal_mirrors_target
    AFTER INSERT ON ledger.entries
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_reversal_entry();

REVOKE ALL ON FUNCTION ledger.check_reversal(uuid), ledger.check_reversal_on_insert(),
    ledger.check_reversal_entry() FROM PUBLIC;
