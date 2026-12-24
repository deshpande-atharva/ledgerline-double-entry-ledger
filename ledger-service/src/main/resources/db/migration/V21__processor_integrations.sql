-- Processor integrations. A processor integration is one external processor endpoint, shared by
-- every ledger that routes payments to it: its code is unique across the whole database, it holds
-- the base URL requests are sent to, and it names the configuration key of the callback signing
-- secret (the secret itself is never stored). The per-ledger processors table keeps what differs
-- per ledger (currency, receivable account, priority, enabled) and references an integration.
--
-- Callbacks are delivered to /v1/processor-callbacks/{integration code}, so every stored callback
-- belongs to exactly one integration, also when it matches no payment.
--
-- Existing processors get one integration per distinct code, with that code's base URL; the
-- callback secret reference is the code, which is the configuration key used until now. The
-- migration stops if processors sharing a code disagree on the base URL, since one integration
-- has one URL; such processors must be reconciled before upgrading. A callback stored under a code
-- that no processor uses gets a disabled integration with a placeholder URL.
--
-- Error codes raised here (SQLSTATE class LL):
--   LL091 processor integration update or delete rejected (shared with merchants and processors)

CREATE TABLE ledger.processor_integrations (
    id                    uuid        PRIMARY KEY,
    code                  text        NOT NULL,
    base_url              text        NOT NULL,
    callback_secret_ref   text        NOT NULL,
    enabled               boolean     NOT NULL,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT processor_integrations_code_key UNIQUE (code),
    CONSTRAINT processor_integrations_id_code_key UNIQUE (id, code),
    CONSTRAINT processor_integrations_code_format CHECK (code ~ '^[A-Z0-9][A-Z0-9_-]{0,31}$'),
    CONSTRAINT processor_integrations_base_url_format CHECK (
        base_url ~ '^https?://[^\s/?#]+(/[^\s?#]*)?$' AND length(base_url) <= 2048),
    CONSTRAINT processor_integrations_secret_ref_format CHECK (
        callback_secret_ref ~ '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$')
);

COMMENT ON TABLE ledger.processor_integrations IS
    'External processor endpoints shared by all ledgers. callback_secret_ref is the name of the'
    ' configuration key holding the callback signing secret, never the secret.';

CREATE TRIGGER processor_integrations_immutable
    BEFORE UPDATE OR DELETE ON ledger.processor_integrations
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_payment_party();
CREATE TRIGGER processor_integrations_no_truncate
    BEFORE TRUNCATE ON ledger.processor_integrations
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

DO $$
DECLARE
    conflicting text;
BEGIN
    SELECT string_agg(code, ', ' ORDER BY code) INTO conflicting
    FROM (SELECT code FROM ledger.processors GROUP BY code
          HAVING count(DISTINCT base_url) > 1) c;
    IF conflicting IS NOT NULL THEN
        RAISE EXCEPTION 'processors sharing a code have different base URLs: %', conflicting
            USING HINT = 'Give such processors distinct codes or one base URL before upgrading.';
    END IF;
END;
$$;

INSERT INTO ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled,
                                           created_by_api_key_id, created_at)
SELECT gen_random_uuid(), code, min(base_url), code, true,
       '00000000-0000-0000-0000-000000000000', min(created_at)
FROM ledger.processors
GROUP BY code;

INSERT INTO ledger.processor_integrations (id, code, base_url, callback_secret_ref, enabled,
                                           created_by_api_key_id, created_at)
SELECT gen_random_uuid(), c.processor_code, 'http://unconfigured.invalid', c.processor_code, false,
       '00000000-0000-0000-0000-000000000000', min(c.received_at)
FROM ledger.processor_callbacks c
WHERE NOT EXISTS (SELECT 1 FROM ledger.processor_integrations i WHERE i.code = c.processor_code)
GROUP BY c.processor_code;

ALTER TABLE ledger.processors ADD COLUMN integration_id uuid;
ALTER TABLE ledger.processor_callbacks ADD COLUMN integration_id uuid;

ALTER TABLE ledger.processors DISABLE TRIGGER processors_immutable;
UPDATE ledger.processors p
SET integration_id = i.id
FROM ledger.processor_integrations i
WHERE i.code = p.code;
ALTER TABLE ledger.processors ENABLE TRIGGER processors_immutable;

ALTER TABLE ledger.processor_callbacks DISABLE TRIGGER processor_callbacks_lifecycle;
UPDATE ledger.processor_callbacks c
SET integration_id = i.id
FROM ledger.processor_integrations i
WHERE i.code = c.processor_code;
ALTER TABLE ledger.processor_callbacks ENABLE TRIGGER processor_callbacks_lifecycle;

SET CONSTRAINTS ALL IMMEDIATE;

ALTER TABLE ledger.processors
    ALTER COLUMN integration_id SET NOT NULL,
    ADD CONSTRAINT processors_integration_fk FOREIGN KEY (integration_id, code)
        REFERENCES ledger.processor_integrations (id, code),
    DROP COLUMN base_url;

ALTER TABLE ledger.processor_callbacks
    ALTER COLUMN integration_id SET NOT NULL,
    ADD CONSTRAINT processor_callbacks_integration_fk FOREIGN KEY (integration_id, processor_code)
        REFERENCES ledger.processor_integrations (id, code);

CREATE INDEX processors_integration_idx ON ledger.processors (integration_id);
CREATE INDEX processor_callbacks_unmatched_idx ON ledger.processor_callbacks (integration_id)
    WHERE payment_id IS NULL;

REVOKE ALL ON ledger.processor_integrations FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.processor_integrations TO ledgerline_app;
