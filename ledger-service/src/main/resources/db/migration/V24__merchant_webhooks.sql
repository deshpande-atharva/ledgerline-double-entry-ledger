-- Signed webhooks to merchants. A merchant registers endpoints subscribed to public event types;
-- each endpoint has encrypted signing secrets, one ACTIVE and, during a rotation, RETIRING ones.
-- Payment events fan out into one delivery per subscribed endpoint and public event, holding the
-- exact body to send, so every attempt sends the same bytes. Deliveries move through a checked
-- state machine; every HTTP attempt is recorded, append-only except for its one completion.
--
-- Error codes:
--   LL127 webhook endpoint change not allowed (identity changed or illegal status change)
--   LL128 webhook secret change not allowed (only ACTIVE -> RETIRING -> RETIRED)
--   LL129 webhook delivery transition not allowed, or an immutable column changed
--   LL130 webhook delivery attempt change not allowed (finished once, append-only otherwise)
--   LL131 webhook idempotency key change not allowed (completed once, append-only otherwise)
--   LL126 delete of a webhook row rejected (rows are retained)

ALTER TABLE ledger.merchants
    ADD CONSTRAINT merchants_id_ledger_key UNIQUE (id, ledger_id);

CREATE FUNCTION ledger.webhook_event_types() RETURNS text[]
    LANGUAGE sql IMMUTABLE AS
$$
SELECT ARRAY['payment.authorized', 'payment.captured', 'payment.canceled', 'payment.declined',
             'payment.failed', 'payment.expired', 'payment.refunded',
             'payment.partially_refunded', 'refund.succeeded', 'refund.failed', 'webhook.ping']
$$;

CREATE TABLE ledger.webhook_endpoints (
    id                    uuid        PRIMARY KEY,
    ledger_id             uuid        NOT NULL,
    merchant_id           uuid        NOT NULL,
    url                   text        NOT NULL,
    enabled_events        text[]      NOT NULL,
    status                text        NOT NULL,
    disabled_reason       text,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    updated_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    updated_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT webhook_endpoints_merchant_fk FOREIGN KEY (merchant_id, ledger_id)
        REFERENCES ledger.merchants (id, ledger_id),
    CONSTRAINT webhook_endpoints_url_valid CHECK (
        length(url) BETWEEN 10 AND 2048 AND url ~ '^https?://[^/?#@]+'),
    CONSTRAINT webhook_endpoints_events_valid CHECK (
        cardinality(enabled_events) BETWEEN 1 AND 16
        AND enabled_events <@ ledger.webhook_event_types()
        AND NOT ('webhook.ping' = ANY (enabled_events))),
    CONSTRAINT webhook_endpoints_status_valid CHECK (status IN ('ENABLED', 'DISABLED')),
    CONSTRAINT webhook_endpoints_reason_valid CHECK (
        (status = 'ENABLED' AND disabled_reason IS NULL)
        OR (status = 'DISABLED' AND disabled_reason IS NOT NULL
            AND disabled_reason IN ('MANUAL', 'GONE', 'FAILING')))
);

CREATE INDEX webhook_endpoints_merchant_idx ON ledger.webhook_endpoints (merchant_id, status);

COMMENT ON TABLE ledger.webhook_endpoints IS
    'Merchant URLs that receive signed webhooks for the public event types they subscribe to.'
    ' Managed by ledger administrators until merchants have their own credentials.';

CREATE FUNCTION ledger.guard_webhook_endpoint() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER webhook_endpoints_guard
    BEFORE UPDATE ON ledger.webhook_endpoints
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_endpoint();

CREATE TRIGGER webhook_endpoints_retained
    BEFORE DELETE ON ledger.webhook_endpoints
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();

CREATE TRIGGER webhook_endpoints_no_truncate
    BEFORE TRUNCATE ON ledger.webhook_endpoints
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Signing secrets are stored only as AES-256-GCM ciphertext. key_id names the encryption key in
-- the service configuration; nonce is the 96-bit GCM nonce. The plaintext is shown once, when the
-- secret is created.
CREATE TABLE ledger.webhook_secrets (
    id                    uuid        PRIMARY KEY,
    endpoint_id           uuid        NOT NULL REFERENCES ledger.webhook_endpoints (id),
    key_id                text        NOT NULL,
    nonce                 bytea       NOT NULL,
    secret_ciphertext     bytea       NOT NULL,
    status                text        NOT NULL,
    retires_at            timestamptz,
    created_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    created_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT webhook_secrets_key_id_format CHECK (key_id ~ '^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$'),
    CONSTRAINT webhook_secrets_nonce_length CHECK (octet_length(nonce) = 12),
    CONSTRAINT webhook_secrets_ciphertext_length CHECK (
        octet_length(secret_ciphertext) BETWEEN 48 AND 512),
    CONSTRAINT webhook_secrets_status_valid CHECK (status IN ('ACTIVE', 'RETIRING', 'RETIRED')),
    CONSTRAINT webhook_secrets_retirement_consistent CHECK (
        (status = 'ACTIVE') = (retires_at IS NULL))
);

CREATE UNIQUE INDEX webhook_secrets_one_active ON ledger.webhook_secrets (endpoint_id)
    WHERE status = 'ACTIVE';
CREATE INDEX webhook_secrets_signing_idx ON ledger.webhook_secrets (endpoint_id)
    WHERE status IN ('ACTIVE', 'RETIRING');
CREATE INDEX webhook_secrets_retiring_idx ON ledger.webhook_secrets (retires_at)
    WHERE status = 'RETIRING';

CREATE FUNCTION ledger.guard_webhook_secret() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER webhook_secrets_guard
    BEFORE UPDATE ON ledger.webhook_secrets
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_secret();

CREATE TRIGGER webhook_secrets_retained
    BEFORE DELETE ON ledger.webhook_secrets
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();

CREATE TRIGGER webhook_secrets_no_truncate
    BEFORE TRUNCATE ON ledger.webhook_secrets
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- One delivery per endpoint and public event. The payload is the exact body sent on every attempt.
-- attempt_count counts every attempt ever made; cycle_attempts counts attempts since the delivery
-- was created or last redelivered by hand, and drives the retry schedule.
CREATE TABLE ledger.webhook_deliveries (
    id               uuid        PRIMARY KEY,
    endpoint_id      uuid        NOT NULL REFERENCES ledger.webhook_endpoints (id),
    event_id         uuid        NOT NULL,
    event_type       text        NOT NULL,
    payload          text        NOT NULL,
    status           text        NOT NULL,
    attempt_count    integer     NOT NULL DEFAULT 0,
    cycle_attempts   integer     NOT NULL DEFAULT 0,
    redeliveries     integer     NOT NULL DEFAULT 0,
    next_attempt_at  timestamptz,
    lease_id         uuid,
    lease_until      timestamptz,
    last_http_status integer,
    last_error_class text,
    created_at       timestamptz NOT NULL DEFAULT now(),
    completed_at     timestamptz,
    CONSTRAINT webhook_deliveries_endpoint_event_key UNIQUE (endpoint_id, event_id),
    CONSTRAINT webhook_deliveries_type_valid CHECK (event_type = ANY (ledger.webhook_event_types())),
    CONSTRAINT webhook_deliveries_payload_json CHECK (
        payload IS JSON OBJECT AND octet_length(payload) <= 65536),
    CONSTRAINT webhook_deliveries_status_valid CHECK (
        status IN ('PENDING', 'DELIVERING', 'SUCCEEDED', 'FAILED', 'CANCELED')),
    CONSTRAINT webhook_deliveries_counts_valid CHECK (
        attempt_count >= 0 AND cycle_attempts >= 0 AND cycle_attempts <= attempt_count
        AND redeliveries >= 0),
    CONSTRAINT webhook_deliveries_state_consistent CHECK (
        (status = 'PENDING' AND next_attempt_at IS NOT NULL AND lease_id IS NULL
            AND lease_until IS NULL AND completed_at IS NULL)
        OR (status = 'DELIVERING' AND lease_id IS NOT NULL AND lease_until IS NOT NULL
            AND completed_at IS NULL AND cycle_attempts > 0)
        OR (status IN ('SUCCEEDED', 'FAILED', 'CANCELED') AND lease_id IS NULL
            AND lease_until IS NULL AND next_attempt_at IS NULL AND completed_at IS NOT NULL)),
    CONSTRAINT webhook_deliveries_succeeded_attempted CHECK (
        status <> 'SUCCEEDED' OR attempt_count > 0)
);

CREATE INDEX webhook_deliveries_due_idx ON ledger.webhook_deliveries (next_attempt_at)
    WHERE status = 'PENDING';
CREATE INDEX webhook_deliveries_lease_idx ON ledger.webhook_deliveries (lease_until)
    WHERE status = 'DELIVERING';
CREATE INDEX webhook_deliveries_endpoint_idx
    ON ledger.webhook_deliveries (endpoint_id, created_at DESC, id DESC);
CREATE INDEX webhook_deliveries_endpoint_completed_idx
    ON ledger.webhook_deliveries (endpoint_id, completed_at DESC)
    WHERE completed_at IS NOT NULL;

COMMENT ON TABLE ledger.webhook_deliveries IS
    'One webhook per endpoint and public event, with the exact body sent on every attempt.';

CREATE FUNCTION ledger.webhook_delivery_transition_allowed(from_status text, to_status text)
    RETURNS boolean
    LANGUAGE sql IMMUTABLE AS
$$
SELECT (from_status, to_status) IN (
    ('PENDING', 'DELIVERING'), ('PENDING', 'CANCELED'),
    ('DELIVERING', 'DELIVERING'), ('DELIVERING', 'SUCCEEDED'), ('DELIVERING', 'PENDING'),
    ('DELIVERING', 'FAILED'), ('DELIVERING', 'CANCELED'),
    ('FAILED', 'PENDING'), ('CANCELED', 'PENDING'))
$$;

CREATE FUNCTION ledger.guard_webhook_delivery() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER webhook_deliveries_guard
    BEFORE UPDATE ON ledger.webhook_deliveries
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_delivery();

CREATE TRIGGER webhook_deliveries_retained
    BEFORE DELETE ON ledger.webhook_deliveries
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();

CREATE TRIGGER webhook_deliveries_no_truncate
    BEFORE TRUNCATE ON ledger.webhook_deliveries
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- One row per HTTP attempt, written when the attempt is claimed and completed once. signed_with
-- lists the secrets whose signatures the request carried; an attempt is never sent unsigned.
CREATE TABLE ledger.webhook_delivery_attempts (
    id               uuid        PRIMARY KEY,
    delivery_id      uuid        NOT NULL REFERENCES ledger.webhook_deliveries (id),
    attempt_no       integer     NOT NULL,
    lease_id         uuid        NOT NULL,
    signed_with      uuid[]      NOT NULL,
    started_at       timestamptz NOT NULL DEFAULT now(),
    finished_at      timestamptz,
    http_status      integer,
    latency_ms       integer,
    error_class      text,
    response_excerpt text,
    CONSTRAINT webhook_delivery_attempts_number_key UNIQUE (delivery_id, attempt_no),
    CONSTRAINT webhook_delivery_attempts_lease_key UNIQUE (lease_id),
    CONSTRAINT webhook_delivery_attempts_number_positive CHECK (attempt_no > 0),
    CONSTRAINT webhook_delivery_attempts_signed CHECK (cardinality(signed_with) BETWEEN 1 AND 8),
    CONSTRAINT webhook_delivery_attempts_outcome_consistent CHECK (
        (finished_at IS NULL AND http_status IS NULL AND latency_ms IS NULL
            AND error_class IS NULL AND response_excerpt IS NULL)
        OR (finished_at IS NOT NULL AND latency_ms IS NOT NULL AND latency_ms >= 0
            AND (http_status IS NOT NULL OR error_class IS NOT NULL))),
    CONSTRAINT webhook_delivery_attempts_status_range CHECK (
        http_status IS NULL OR http_status BETWEEN 100 AND 599),
    CONSTRAINT webhook_delivery_attempts_error_class_format CHECK (
        error_class IS NULL OR error_class ~ '^[A-Z][A-Z0-9_]{0,63}$'),
    CONSTRAINT webhook_delivery_attempts_excerpt_length CHECK (
        response_excerpt IS NULL OR octet_length(response_excerpt) <= 1024)
);

CREATE INDEX webhook_delivery_attempts_delivery_idx
    ON ledger.webhook_delivery_attempts (delivery_id, attempt_no);

CREATE FUNCTION ledger.guard_webhook_attempt() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER webhook_delivery_attempts_guard
    BEFORE UPDATE ON ledger.webhook_delivery_attempts
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_attempt();

CREATE TRIGGER webhook_delivery_attempts_retained
    BEFORE DELETE ON ledger.webhook_delivery_attempts
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();

CREATE TRIGGER webhook_delivery_attempts_no_truncate
    BEFORE TRUNCATE ON ledger.webhook_delivery_attempts
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- Idempotency keys of webhook administration. A replay returns the stored response, which never
-- contains a signing secret: the plaintext secret is part of the first response only.
CREATE TABLE ledger.webhook_idempotency_keys (
    api_key_id          uuid        NOT NULL REFERENCES ledger.api_keys (id),
    idempotency_key     text        NOT NULL,
    operation           text        NOT NULL,
    request_fingerprint bytea       NOT NULL,
    resource_id         uuid,
    response_status     integer,
    response_body       text,
    response_location   text,
    created_at          timestamptz NOT NULL DEFAULT now(),
    completed_at        timestamptz,
    CONSTRAINT webhook_idempotency_keys_pkey PRIMARY KEY (api_key_id, idempotency_key),
    CONSTRAINT webhook_idempotency_keys_key_format CHECK (idempotency_key ~ '^[\x21-\x7E]{1,255}$'),
    CONSTRAINT webhook_idempotency_keys_operation_valid CHECK (
        operation IN ('CREATE_ENDPOINT', 'ROTATE_SECRET', 'REDELIVER')),
    CONSTRAINT webhook_idempotency_keys_fingerprint_sha256 CHECK (
        octet_length(request_fingerprint) = 32),
    CONSTRAINT webhook_idempotency_keys_completion_consistent CHECK (
        (completed_at IS NULL AND resource_id IS NULL AND response_status IS NULL
            AND response_body IS NULL AND response_location IS NULL)
        OR (completed_at IS NOT NULL AND resource_id IS NOT NULL AND response_status IS NOT NULL
            AND response_body IS NOT NULL AND response_body IS JSON OBJECT
            AND response_location IS NOT NULL
            AND response_location ~ '^/v1/[A-Za-z0-9/_-]+$')),
    CONSTRAINT webhook_idempotency_keys_no_secret CHECK (
        response_body IS NULL OR position('whsec_' IN response_body) = 0)
);

CREATE FUNCTION ledger.guard_webhook_idempotency_key() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER webhook_idempotency_keys_guard
    BEFORE UPDATE ON ledger.webhook_idempotency_keys
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_webhook_idempotency_key();

CREATE TRIGGER webhook_idempotency_keys_retained
    BEFORE DELETE ON ledger.webhook_idempotency_keys
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();

CREATE TRIGGER webhook_idempotency_keys_no_truncate
    BEFORE TRUNCATE ON ledger.webhook_idempotency_keys
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

REVOKE ALL ON ledger.webhook_endpoints, ledger.webhook_secrets, ledger.webhook_deliveries,
    ledger.webhook_delivery_attempts, ledger.webhook_idempotency_keys FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.webhook_endpoints, ledger.webhook_secrets,
    ledger.webhook_deliveries, ledger.webhook_delivery_attempts, ledger.webhook_idempotency_keys
    TO ledgerline_app;
GRANT UPDATE (url, enabled_events, status, disabled_reason, updated_by_api_key_id, updated_at)
    ON ledger.webhook_endpoints TO ledgerline_app;
GRANT UPDATE (status, retires_at) ON ledger.webhook_secrets TO ledgerline_app;
GRANT UPDATE (status, attempt_count, cycle_attempts, redeliveries, next_attempt_at, lease_id,
              lease_until, last_http_status, last_error_class, completed_at)
    ON ledger.webhook_deliveries TO ledgerline_app;
GRANT UPDATE (finished_at, http_status, latency_ms, error_class, response_excerpt)
    ON ledger.webhook_delivery_attempts TO ledgerline_app;
GRANT UPDATE (resource_id, response_status, response_body, response_location, completed_at)
    ON ledger.webhook_idempotency_keys TO ledgerline_app;

REVOKE ALL ON FUNCTION ledger.guard_webhook_endpoint(), ledger.guard_webhook_secret(),
    ledger.guard_webhook_delivery(), ledger.guard_webhook_attempt(),
    ledger.guard_webhook_idempotency_key() FROM PUBLIC;
