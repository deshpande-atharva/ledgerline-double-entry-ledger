-- A destination the bank reported as unusable is not paid again until the merchant gives a new one.

ALTER TABLE ledger.merchant_payout_settings
    ADD COLUMN destination_status                   text        NOT NULL DEFAULT 'VALID',
    ADD COLUMN destination_invalidated_by_payout_id uuid        REFERENCES ledger.payouts (id),
    ADD COLUMN destination_invalidated_at           timestamptz,
    ADD CONSTRAINT merchant_payout_settings_destination_status_valid CHECK (
        destination_status IN ('VALID', 'INVALID')),
    ADD CONSTRAINT merchant_payout_settings_destination_invalidation CHECK (
        (destination_status = 'INVALID')
            = (destination_invalidated_by_payout_id IS NOT NULL AND destination_invalidated_at IS NOT NULL));

COMMENT ON COLUMN ledger.merchant_payout_settings.destination_status IS
    'INVALID after a payout to this destination was returned as closed, invalid or frozen; only a'
    ' new destination token makes it VALID again.';

CREATE OR REPLACE FUNCTION ledger.guard_merchant_payout_settings() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

-- A payout whose merchant payable has no balance row is not funded.
CREATE OR REPLACE FUNCTION ledger.check_payout_funded() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

REVOKE ALL ON FUNCTION ledger.guard_merchant_payout_settings(), ledger.check_payout_funded()
    FROM PUBLIC;

GRANT UPDATE (destination_status, destination_invalidated_by_payout_id, destination_invalidated_at)
    ON ledger.merchant_payout_settings TO ledgerline_app;
