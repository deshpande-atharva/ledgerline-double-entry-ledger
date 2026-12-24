# ADR-0024: Outbox storage format and database-enforced completeness

- Status: Accepted
- Date: 2026-12-24

## Context

ADR-0006 chose a transactional outbox. Two things were still open: what the outbox stores, and
how to make sure that no code path commits a fact without its event. Events are Avro records
registered in a Schema Registry ([ADR-0026](0026-schema-registry.md)). A posting, a payment
transition, an FX conversion or a period close must not fail because the registry is slow or
down, and an operator must be able to read the outbox with SQL.

## Options

1. Store the Confluent wire-format bytes (magic byte, schema id, Avro binary) produced at write
   time.
2. Store the event as Avro JSON in a `jsonb` column and serialize to Avro binary at publish time.
3. Store a free-form JSON document and map it to Avro in the relay.

Completeness:

1. Rely on every service remembering to call the writer, checked by tests.
2. Deferred constraint triggers that, at commit, require exactly one outbox row for every new
   fact and a fact for every outbox row.

## Decision

- **Storage: option 2.** `outbox_events.payload_json` holds the event in Avro's JSON encoding,
  produced from the generated `SpecificRecord` by `OutboxWriter`. The relay decodes it with the
  same schema and serializes it with the Confluent serializer at publish time. Writes never touch
  the registry, the stored form is readable with SQL, and the database can check the envelope
  (`outbox_events_envelope` compares event id, type, aggregate, version and ledger with the
  columns). Money is `long` minor units plus a currency code; rates and other decimals are
  strings.
- **One writer.** `OutboxWriter.append` is the only way to write an event. It refuses to run
  outside a transaction, allocates `aggregate_version = max + 1` for the aggregate while the
  caller holds the aggregate's existing lock (payment row, the new transaction's insert, the FX
  conversion's insert, the period row), and builds the envelope. ArchUnit allows only the ledger
  and payment application services to use it.
- **Completeness: option 2.** `require_outbox_event` (`LL123`) is a deferred constraint trigger on
  new `POSTED` ledger transactions, `payment_events` rows, `fx_conversions` rows and period
  closes. `require_outbox_source` (`LL124`) rejects an outbox row whose fact does not exist.
  `UNIQUE (source_table, source_id)` allows at most one event per fact and
  `UNIQUE (aggregate_type, aggregate_id, aggregate_version)` one event per version.
- **Append-only.** Rows cannot be deleted (`LL120`) or truncated; a new row must be unpublished
  (`LL121`); only `published_at` (once), `publish_attempts` (never decreasing) and `last_error`
  may change (`LL122`). The runtime role has column-level `UPDATE` on those three columns only.
- **No backfill.** Publication starts with migration V22. Facts recorded earlier have no events.
  A historical export, if ever needed, would be a one-off job writing events with a distinct
  producer value in aggregate order, run before the relay starts; it is not built.
- **Retention is deferred.** Published rows are kept. A later policy may archive rows published
  more than N days ago; no deletion job exists.

## Consequences

- A fact and its event commit or roll back together, and the database refuses a commit that
  breaks the pairing even if application code is bypassed. Owner-role raw-SQL tests prove each
  rule.
- The relay pays the Avro encoding cost; the write path pays a JSON encoding and one insert per
  fact. Hot paths gain one row and one deferred trigger per fact.
- A row that cannot be decoded or serialized blocks publication until it is fixed (head-of-line
  blocking, see KNOWN_LIMITATIONS); the backlog metrics show it.

## Revisit when

- Outbox growth or write cost shows up in measurements: consider partitioning by `created_at`
  and an archive job.
- A consumer needs history before V22: build the export described above.
