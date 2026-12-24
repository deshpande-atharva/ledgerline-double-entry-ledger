-- Transactional outbox. Every domain fact that is published is written here in the same database
-- transaction as the fact itself; a relay publishes the rows to Kafka afterwards. Deferred
-- constraint triggers check at commit that each new fact has exactly one outbox row, and that each
-- outbox row describes a fact that exists. Publication starts with this migration: facts recorded
-- earlier have no outbox rows.

CREATE TABLE ledger.outbox_events (
    id                uuid        NOT NULL,
    seq               bigint      GENERATED ALWAYS AS IDENTITY,
    aggregate_type    text        NOT NULL,
    aggregate_id      uuid        NOT NULL,
    aggregate_version bigint      NOT NULL,
    ledger_id         uuid        NOT NULL REFERENCES ledger.ledgers (id),
    source_table      text        NOT NULL,
    source_id         uuid        NOT NULL,
    topic             text        NOT NULL,
    partition_key     text        NOT NULL,
    event_type        text        NOT NULL,
    schema_subject    text        NOT NULL,
    payload_json      jsonb       NOT NULL,
    created_at        timestamptz NOT NULL DEFAULT now(),
    published_at      timestamptz,
    publish_attempts  integer     NOT NULL DEFAULT 0,
    last_error        text,
    CONSTRAINT outbox_events_pkey PRIMARY KEY (id),
    CONSTRAINT outbox_events_seq_key UNIQUE (seq),
    CONSTRAINT outbox_events_aggregate_version_key
        UNIQUE (aggregate_type, aggregate_id, aggregate_version),
    CONSTRAINT outbox_events_source_key UNIQUE (source_table, source_id),
    CONSTRAINT outbox_events_version_positive CHECK (aggregate_version > 0),
    CONSTRAINT outbox_events_attempts_non_negative CHECK (publish_attempts >= 0),
    CONSTRAINT outbox_events_last_error_length CHECK (length(last_error) <= 1000),
    CONSTRAINT outbox_events_partition_key CHECK (partition_key = aggregate_id::text),
    CONSTRAINT outbox_events_subject CHECK (schema_subject = 'com.ledgerline.events.v1.' || event_type),
    CONSTRAINT outbox_events_kind CHECK (
        (aggregate_type, source_table, topic, event_type) IN (
            ('LEDGER_TRANSACTION', 'ledger_transactions', 'ledgerline.ledger.transactions',
                'LedgerTransactionPosted'),
            ('PAYMENT', 'payment_events', 'ledgerline.payments', 'PaymentStatusChanged'),
            ('PAYMENT', 'payment_events', 'ledgerline.payments', 'RefundStatusChanged'),
            ('FX_CONVERSION', 'fx_conversions', 'ledgerline.fx', 'FxConversionExecuted'),
            ('ACCOUNTING_PERIOD', 'accounting_periods', 'ledgerline.periods',
                'AccountingPeriodClosed'))),
    CONSTRAINT outbox_events_envelope CHECK (
        jsonb_typeof(payload_json) = 'object'
        AND payload_json #>> '{envelope,event_id}' = id::text
        AND payload_json #>> '{envelope,event_type}' = event_type
        AND payload_json #>> '{envelope,aggregate_type}' = aggregate_type
        AND payload_json #>> '{envelope,aggregate_id}' = aggregate_id::text
        AND payload_json #>> '{envelope,aggregate_version}' = aggregate_version::text
        AND payload_json #>> '{envelope,ledger_id}' = ledger_id::text)
);

COMMENT ON TABLE ledger.outbox_events IS
    'Events written in the same transaction as the fact they describe, published by the relay.'
    ' Rows are append-only except for the publication columns.';
COMMENT ON COLUMN ledger.outbox_events.seq IS
    'Insertion order. Identity values are not commit order, so the relay selects unpublished rows'
    ' by published_at IS NULL and never resumes from a last published seq.';
COMMENT ON COLUMN ledger.outbox_events.payload_json IS
    'The event in Avro JSON encoding against its registered schema; the relay converts it to Avro'
    ' binary when it publishes.';

-- The relay reads unpublished rows in seq order.
CREATE INDEX outbox_events_unpublished_idx ON ledger.outbox_events (seq)
    WHERE published_at IS NULL;

CREATE FUNCTION ledger.guard_outbox_event() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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

CREATE TRIGGER outbox_events_guard
    BEFORE INSERT OR UPDATE OR DELETE ON ledger.outbox_events
    FOR EACH ROW EXECUTE FUNCTION ledger.guard_outbox_event();

CREATE TRIGGER outbox_events_no_truncate
    BEFORE TRUNCATE ON ledger.outbox_events
    FOR EACH STATEMENT EXECUTE FUNCTION ledger.reject_truncate();

-- At commit, a fact has exactly one outbox row: the source unique key allows at most one, this
-- check requires one, and it must name the fact's aggregate and ledger.
CREATE FUNCTION ledger.require_outbox_event() RETURNS trigger
    LANGUAGE plpgsql AS
$$
DECLARE
    source     text := TG_ARGV[0];
    aggregate  uuid;
    ledger     uuid := NEW.ledger_id;
BEGIN
    IF source = 'payment_events' THEN
        aggregate := NEW.payment_id;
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

CREATE CONSTRAINT TRIGGER ledger_transactions_outbox_complete
    AFTER INSERT OR UPDATE OF status ON ledger.ledger_transactions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.status = 'POSTED')
    EXECUTE FUNCTION ledger.require_outbox_event('ledger_transactions');

CREATE CONSTRAINT TRIGGER payment_events_outbox_complete
    AFTER INSERT ON ledger.payment_events
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('payment_events');

CREATE CONSTRAINT TRIGGER fx_conversions_outbox_complete
    AFTER INSERT ON ledger.fx_conversions
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_event('fx_conversions');

CREATE CONSTRAINT TRIGGER accounting_periods_outbox_complete
    AFTER UPDATE OF status ON ledger.accounting_periods
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.status = 'CLOSED')
    EXECUTE FUNCTION ledger.require_outbox_event('accounting_periods');

-- At commit, every outbox row describes a fact that exists, in the right state.
CREATE FUNCTION ledger.require_outbox_source() RETURNS trigger
    LANGUAGE plpgsql AS
$$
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
        ELSE false
    END;
    IF NOT found THEN
        RAISE EXCEPTION 'outbox event % describes no % row %', NEW.id, NEW.source_table,
            NEW.source_id USING ERRCODE = 'LL124';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER outbox_events_source_exists
    AFTER INSERT ON ledger.outbox_events
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION ledger.require_outbox_source();

REVOKE ALL ON ledger.outbox_events FROM ledgerline_app;
GRANT SELECT, INSERT ON ledger.outbox_events TO ledgerline_app;
GRANT UPDATE (published_at, publish_attempts, last_error) ON ledger.outbox_events TO ledgerline_app;

REVOKE ALL ON FUNCTION ledger.guard_outbox_event(), ledger.require_outbox_event(),
    ledger.require_outbox_source() FROM PUBLIC;
