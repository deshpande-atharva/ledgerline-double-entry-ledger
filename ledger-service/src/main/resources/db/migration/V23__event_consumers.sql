-- Consumers of Ledgerline's own events. A consumer applies an event in one database transaction
-- together with its inbox row, so a redelivered event finds the row and has no second effect.
-- Events of one aggregate are applied in version order: an event that arrives ahead of a missing
-- version is parked until the gap fills.

CREATE TABLE ledger.consumed_events (
    consumer_name     text        NOT NULL,
    event_id          uuid        NOT NULL,
    aggregate_type    text        NOT NULL,
    aggregate_id      uuid        NOT NULL,
    aggregate_version bigint      NOT NULL,
    topic             text        NOT NULL,
    kafka_partition   integer     NOT NULL,
    kafka_offset      bigint      NOT NULL,
    consumed_at       timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT consumed_events_pkey PRIMARY KEY (consumer_name, event_id),
    CONSTRAINT consumed_events_consumer_format CHECK (consumer_name ~ '^[a-z0-9][a-z0-9.-]{0,63}$'),
    CONSTRAINT consumed_events_version_positive CHECK (aggregate_version > 0),
    CONSTRAINT consumed_events_position CHECK (kafka_partition >= 0 AND kafka_offset >= 0)
);

COMMENT ON TABLE ledger.consumed_events IS
    'Inbox of each event consumer: one row per event applied (or skipped as stale), written in the'
    ' same transaction as the effect.';

CREATE TABLE ledger.consumer_positions (
    consumer_name  text        NOT NULL,
    aggregate_type text        NOT NULL,
    aggregate_id   uuid        NOT NULL,
    last_version   bigint      NOT NULL,
    updated_at     timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT consumer_positions_pkey PRIMARY KEY (consumer_name, aggregate_type, aggregate_id),
    CONSTRAINT consumer_positions_version_positive CHECK (last_version > 0)
);

COMMENT ON TABLE ledger.consumer_positions IS
    'The latest aggregate version each consumer has applied, per aggregate.';

CREATE FUNCTION ledger.guard_consumer_position() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    IF NEW.consumer_name <> OLD.consumer_name OR NEW.aggregate_type <> OLD.aggregate_type
       OR NEW.aggregate_id <> OLD.aggregate_id OR NEW.last_version <= OLD.last_version THEN
        RAISE EXCEPTION 'consumer % position of % % only moves forward', OLD.consumer_name,
            OLD.aggregate_type, OLD.aggregate_id USING ERRCODE = 'LL125';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER consumer_positions_forward_only
    BEFORE UPDATE ON ledger.consumer_positions
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_consumer_position();

CREATE TABLE ledger.parked_events (
    consumer_name     text        NOT NULL,
    event_id          uuid        NOT NULL,
    aggregate_type    text        NOT NULL,
    aggregate_id      uuid        NOT NULL,
    aggregate_version bigint      NOT NULL,
    topic             text        NOT NULL,
    kafka_partition   integer     NOT NULL,
    kafka_offset      bigint      NOT NULL,
    payload           bytea       NOT NULL,
    parked_at         timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT parked_events_pkey PRIMARY KEY (consumer_name, event_id),
    CONSTRAINT parked_events_version_key
        UNIQUE (consumer_name, aggregate_type, aggregate_id, aggregate_version),
    CONSTRAINT parked_events_version_positive CHECK (aggregate_version > 1)
);

COMMENT ON TABLE ledger.parked_events IS
    'Events that arrived ahead of an earlier version of their aggregate, kept as received until the'
    ' missing version is applied.';

CREATE TABLE ledger.dead_letter_replays (
    dlt_topic              text        NOT NULL,
    kafka_partition        integer     NOT NULL,
    kafka_offset           bigint      NOT NULL,
    target_topic           text        NOT NULL,
    event_id               uuid,
    replay_id              uuid        NOT NULL,
    replayed_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    replayed_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT dead_letter_replays_pkey PRIMARY KEY (dlt_topic, kafka_partition, kafka_offset),
    CONSTRAINT dead_letter_replays_topics CHECK (dlt_topic = target_topic || '.dlt')
);

COMMENT ON TABLE ledger.dead_letter_replays IS
    'Dead-letter records already republished to their original topic, so a record is replayed once.';

-- Read model of payment activity per merchant, built only from payment events. Each rebuild writes
-- a new projection version; reads use the active version named in projection_state.
CREATE TABLE ledger.merchant_activity (
    projection_version    integer     NOT NULL,
    event_id              uuid        NOT NULL,
    merchant_id           uuid        NOT NULL,
    ledger_id             uuid        NOT NULL,
    payment_id            uuid        NOT NULL,
    aggregate_version     bigint      NOT NULL,
    event_type            text        NOT NULL,
    refund_id             uuid,
    refund_status         text,
    from_status           text,
    status                text        NOT NULL,
    cause                 text        NOT NULL,
    method                text        NOT NULL,
    amount_minor          bigint      NOT NULL,
    captured_amount_minor bigint,
    fee_minor             bigint,
    refund_amount_minor   bigint,
    refunded_minor        bigint      NOT NULL,
    currency              text        NOT NULL,
    occurred_at           timestamptz NOT NULL,
    applied_at            timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT merchant_activity_pkey PRIMARY KEY (projection_version, event_id),
    CONSTRAINT merchant_activity_version_key
        UNIQUE (projection_version, payment_id, aggregate_version),
    CONSTRAINT merchant_activity_event_type CHECK (
        event_type IN ('PaymentStatusChanged', 'RefundStatusChanged')),
    CONSTRAINT merchant_activity_refund CHECK (
        (event_type = 'RefundStatusChanged')
            = (refund_id IS NOT NULL AND refund_status IS NOT NULL AND refund_amount_minor IS NOT NULL))
);

-- Activity pages of one merchant, in keyset order.
CREATE INDEX merchant_activity_merchant_idx
    ON ledger.merchant_activity (projection_version, merchant_id, occurred_at, payment_id,
                                 aggregate_version);
-- The health check compares the latest projected event of each payment.
CREATE INDEX merchant_activity_payment_idx
    ON ledger.merchant_activity (projection_version, payment_id, aggregate_version);

CREATE TABLE ledger.projection_state (
    projection_name  text        NOT NULL,
    active_version   integer     NOT NULL,
    building_version integer,
    updated_at       timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT projection_state_pkey PRIMARY KEY (projection_name),
    CONSTRAINT projection_state_versions CHECK (
        active_version > 0 AND (building_version IS NULL OR building_version > active_version))
);

INSERT INTO ledger.projection_state (projection_name, active_version) VALUES ('merchant-activity', 1);

CREATE TABLE ledger.projection_rebuilds (
    id                      uuid        NOT NULL,
    projection_name         text        NOT NULL REFERENCES ledger.projection_state (projection_name),
    projection_version      integer     NOT NULL,
    status                  text        NOT NULL,
    requested_by_api_key_id uuid        NOT NULL REFERENCES ledger.api_keys (id),
    started_at              timestamptz NOT NULL DEFAULT now(),
    finished_at             timestamptz,
    CONSTRAINT projection_rebuilds_pkey PRIMARY KEY (id),
    CONSTRAINT projection_rebuilds_version_key UNIQUE (projection_name, projection_version),
    CONSTRAINT projection_rebuilds_status CHECK (status IN ('BUILDING', 'SWITCHED', 'ABANDONED')),
    CONSTRAINT projection_rebuilds_finished CHECK ((status = 'BUILDING') = (finished_at IS NULL))
);

-- At most one rebuild of a projection runs at a time.
CREATE UNIQUE INDEX projection_rebuilds_one_building ON ledger.projection_rebuilds (projection_name)
    WHERE status = 'BUILDING';

CREATE FUNCTION ledger.reject_change() RETURNS trigger
    LANGUAGE plpgsql AS
$$
BEGIN
    RAISE EXCEPTION '% rows are append-only; % rejected', TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'LL126';
END;
$$;

CREATE TRIGGER consumed_events_append_only
    BEFORE UPDATE OR DELETE ON ledger.consumed_events
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();

CREATE TRIGGER consumed_events_no_truncate
    BEFORE TRUNCATE ON ledger.consumed_events
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

CREATE TRIGGER dead_letter_replays_append_only
    BEFORE UPDATE OR DELETE ON ledger.dead_letter_replays
    FOR EACH ROW EXECUTE FUNCTION ledger.reject_change();

REVOKE ALL ON ledger.consumed_events, ledger.consumer_positions, ledger.parked_events,
    ledger.dead_letter_replays, ledger.merchant_activity, ledger.projection_state,
    ledger.projection_rebuilds FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.consumed_events, ledger.dead_letter_replays,
    ledger.projection_rebuilds TO ledgerline_app;
GRANT SELECT, INSERT, UPDATE (last_version, updated_at) ON ledger.consumer_positions
    TO ledgerline_app;
GRANT SELECT, INSERT, DELETE ON ledger.parked_events, ledger.merchant_activity TO ledgerline_app;
GRANT SELECT, UPDATE (active_version, building_version, updated_at) ON ledger.projection_state
    TO ledgerline_app;
GRANT UPDATE (status, finished_at) ON ledger.projection_rebuilds TO ledgerline_app;

REVOKE ALL ON FUNCTION ledger.guard_consumer_position(), ledger.reject_change() FROM PUBLIC;
