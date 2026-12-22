-- Error codes raised here (SQLSTATE class LL):
--   LL080 FX conversion record missing for an FX_CONVERSION transaction, or present for another kind
--   LL081 FX conversion legs differ from the record (four POSTED entries: source debit, source-currency
--         FX position credit, target-currency FX position debit, target credit)
--   LL082 no FX position account (system role FX_POSITION) for a currency of the conversion
--   LL083 unrounded target differs from source amount x rate x 10^(target exponent - source exponent)
--   LL084 target amount plus residual differs from the unrounded target, or |residual| > 0.5
--   LL085 target amount is not the HALF_EVEN rounding of the unrounded target
--   LL086 FX conversion record update or delete rejected
--   LL087 account system role changed

-- System roles identify accounts the ledger itself relies on, so clients never need chart codes.
ALTER TABLE ledger.accounts
    ADD COLUMN system_role text,
    ADD CONSTRAINT accounts_system_role_valid CHECK (system_role IN ('FX_POSITION')),
    ADD CONSTRAINT accounts_fx_position_allows_negative CHECK (
        system_role IS DISTINCT FROM 'FX_POSITION' OR allow_negative);

UPDATE ledger.accounts
SET system_role = 'FX_POSITION'
WHERE code = 'FX_POSITION_' || currency AND allow_negative;

CREATE UNIQUE INDEX accounts_ledger_currency_system_role_key
    ON ledger.accounts (ledger_id, currency, system_role)
    WHERE system_role IS NOT NULL;

CREATE FUNCTION ledger.guard_account_system_role() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.system_role IS DISTINCT FROM OLD.system_role THEN
        RAISE EXCEPTION 'the system role of account % is immutable', OLD.id
            USING ERRCODE = 'LL087';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER accounts_system_role_immutable
    BEFORE UPDATE ON ledger.accounts
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_account_system_role();

CREATE TABLE ledger.fx_conversions (
    id                     uuid        PRIMARY KEY,
    ledger_id              uuid        NOT NULL REFERENCES ledger.ledgers (id),
    transaction_id         uuid        NOT NULL,
    source_account_id      uuid        NOT NULL,
    target_account_id      uuid        NOT NULL,
    source_currency        char(3)     NOT NULL REFERENCES ledger.currencies (code),
    target_currency        char(3)     NOT NULL REFERENCES ledger.currencies (code),
    source_amount_minor    bigint      NOT NULL,
    target_amount_minor    bigint      NOT NULL,
    rate                   numeric     NOT NULL,
    unrounded_target_minor numeric     NOT NULL,
    rounding_mode          text        NOT NULL,
    residual_minor         numeric     NOT NULL,
    rate_source            text        NOT NULL,
    quote_reference        text        NOT NULL,
    created_by_api_key_id  uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at             timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT fx_conversions_transaction_key UNIQUE (transaction_id),
    CONSTRAINT fx_conversions_transaction_fk FOREIGN KEY (transaction_id, ledger_id)
        REFERENCES ledger.ledger_transactions (id, ledger_id),
    CONSTRAINT fx_conversions_source_fk FOREIGN KEY (source_account_id, ledger_id, source_currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT fx_conversions_target_fk FOREIGN KEY (target_account_id, ledger_id, target_currency)
        REFERENCES ledger.accounts (id, ledger_id, currency),
    CONSTRAINT fx_conversions_currencies_differ CHECK (source_currency <> target_currency),
    CONSTRAINT fx_conversions_amounts_positive CHECK (
        source_amount_minor > 0 AND target_amount_minor > 0),
    CONSTRAINT fx_conversions_rate_valid CHECK (rate > 0 AND rate < 1e9 AND scale(rate) <= 12),
    CONSTRAINT fx_conversions_rounding_mode_valid CHECK (rounding_mode IN ('HALF_EVEN')),
    CONSTRAINT fx_conversions_rate_source_length CHECK (length(rate_source) BETWEEN 1 AND 64),
    CONSTRAINT fx_conversions_quote_reference_length CHECK (
        length(quote_reference) BETWEEN 1 AND 128)
);

COMMENT ON TABLE ledger.fx_conversions IS
    'One record per FX_CONVERSION transaction: rate (target units per source unit), exact unrounded'
    ' target in target minor units, HALF_EVEN rounding and the residual it left. Append-only.';

CREATE INDEX fx_conversions_ledger_idx ON ledger.fx_conversions (ledger_id, created_at);

-- At commit, an FX_CONVERSION transaction has exactly one conversion record, its four posted legs
-- match the record, and the record's arithmetic is exact with HALF_EVEN rounding.
CREATE FUNCTION ledger.check_fx_conversion(p_transaction_id uuid) RETURNS void
    LANGUAGE plpgsql AS
$$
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

CREATE FUNCTION ledger.check_fx_conversion_record_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_fx_conversion(NEW.transaction_id);
    RETURN NULL;
END;
$$;

CREATE FUNCTION ledger.check_fx_conversion_transaction_row() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    PERFORM ledger.check_fx_conversion(NEW.id);
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER fx_conversions_consistent_with_transaction
    AFTER INSERT ON ledger.fx_conversions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.check_fx_conversion_record_row();

CREATE CONSTRAINT TRIGGER ledger_transactions_fx_conversion_recorded
    AFTER INSERT ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.kind = 'FX_CONVERSION')
    EXECUTE FUNCTION ledger.check_fx_conversion_transaction_row();

-- Entries appended to an FX conversion later, in another database transaction, are re-checked by
-- the shared entries trigger.
CREATE OR REPLACE FUNCTION ledger.check_linked_transaction_entry() RETURNS trigger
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
    ELSIF txn_kind = 'FX_CONVERSION' THEN
        PERFORM ledger.check_fx_conversion(NEW.transaction_id);
    END IF;
    RETURN NULL;
END;
$$;

CREATE FUNCTION ledger.guard_fx_conversion() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION 'FX conversion records are append-only; % of % rejected', TG_OP, OLD.id
        USING ERRCODE = 'LL086';
END;
$$;

CREATE TRIGGER fx_conversions_append_only
    BEFORE UPDATE OR DELETE ON ledger.fx_conversions
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_fx_conversion();

CREATE TRIGGER fx_conversions_no_truncate
    BEFORE TRUNCATE ON ledger.fx_conversions
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

ALTER TABLE ledger.idempotency_keys
    DROP CONSTRAINT idempotency_keys_operation_valid,
    ADD CONSTRAINT idempotency_keys_operation_valid CHECK (
        operation IN ('POST_TRANSACTION', 'REVERSE_TRANSACTION', 'AUTHORIZE_HOLD', 'CAPTURE_HOLD',
                      'RELEASE_HOLD', 'CONVERT_FX')),
    DROP CONSTRAINT idempotency_keys_resource_type_valid,
    ADD CONSTRAINT idempotency_keys_resource_type_valid CHECK (
        resource_type IS NULL OR resource_type IN ('TRANSACTION', 'HOLD', 'FX_CONVERSION'));

REVOKE ALL ON FUNCTION ledger.guard_account_system_role(), ledger.check_fx_conversion(uuid),
    ledger.check_fx_conversion_record_row(), ledger.check_fx_conversion_transaction_row(),
    ledger.guard_fx_conversion() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION ledger.check_fx_conversion(uuid) TO ledgerline_app;

REVOKE ALL ON ledger.fx_conversions FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.fx_conversions TO ledgerline_app;
