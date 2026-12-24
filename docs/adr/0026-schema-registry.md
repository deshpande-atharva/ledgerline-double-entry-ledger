# ADR-0026: Confluent Schema Registry with Avro and FULL_TRANSITIVE compatibility

- Status: Accepted
- Date: 2026-12-24

## Context

Events leave the service and are read by consumers that are deployed independently. Their
schemas need a single source of truth, compatibility rules that are checked before a change
ships, and a compact binary encoding.

## Options

1. Confluent Schema Registry (`confluentinc/cp-schema-registry`) with the Confluent Avro serde.
2. Apicurio Registry with its Confluent-compatible API.
3. No registry: JSON events with documentation only.

## Decision

Option 1, pinned to `confluentinc/cp-schema-registry:8.2.5` with `apache/kafka:4.2.2` in KRaft
mode, and `io.confluent:kafka-avro-serializer:8.2.5` with Apache Avro 1.12.1.

- **Licensing.** The client libraries used in the service (`kafka-avro-serializer`,
  `kafka-schema-serializer`, `kafka-schema-registry-client`) declare the Apache License 2.0 in
  their POMs. The registry server is distributed under the Confluent Community License, which is
  not an OSI open-source licence: it may be run for one's own use but not offered as a competing
  hosted service. Ledgerline only runs it locally and in tests. The artifacts come from
  `packages.confluent.io`, and the serializer's own `kafka-clients` (`8.2.5-ccs`) is excluded in
  favour of the Apache `kafka-clients` managed by Spring Boot.
- **Why not Apicurio.** It is Apache 2.0 throughout and would avoid the Community License. It was
  not evaluated in practice; the Confluent serde and container are the most widely used
  combination and worked first time with Testcontainers. Switching later would change the
  registry container and the serde configuration, not the schemas or the outbox.
- **Subject naming: `RecordNameStrategy`.** `ledgerline.payments` carries two record types,
  `PaymentStatusChanged` and `RefundStatusChanged`, so that refund events share the payment's key
  and partition. `TopicNameStrategy` allows one schema per topic. Subjects are the full record
  names, for example `com.ledgerline.events.v1.PaymentStatusChanged`.
- **Compatibility: FULL_TRANSITIVE** for every subject (set on registration, and as the registry
  default in Compose and tests). A new schema must read data written with every earlier version,
  and every earlier version must read data written with it. Enum-like values (statuses, kinds,
  directions) are strings, so adding a value is not a schema change. This replaced the initial
  BACKWARD setting; see "Change: FULL_TRANSITIVE" below.
- **Schemas** live in `ledger-service/src/main/avro`, one file per event, namespace
  `com.ledgerline.events.v1`, compiled by a `buildSrc` task. The last registered version of each
  subject is kept in `src/main/avro-history`. A unit test fails if a schema differs from its
  history without a recorded new version, and an integration test registers the current schemas
  against a real registry and fails on an incompatible change. `./gradlew registerSchemas
  -PschemaRegistryUrl=...` registers them; the service never auto-registers.
- **Avro rules under FULL_TRANSITIVE, as tested.** Adding or removing a field that has a default
  is accepted. Adding a field without a default, removing a field without a default, and changing
  a field's type are rejected, as is a schema compatible with the latest version but not with an
  older one. The registrar checks every existing version of a subject in both directions with
  Avro's own resolution rules before it registers anything, then registers under
  FULL_TRANSITIVE, so the registry enforces the same rule again.

## Change: FULL_TRANSITIVE

The first version of this decision used BACKWARD. Under BACKWARD, removing a field is accepted
because a new reader ignores it in old data, so the build did not stop a removal that an older
consumer still needed. FULL_TRANSITIVE closes that gap for two reasons:

- Projection rebuilds replay a topic from the earliest offset, so the current consumers must read
  every historical version, not only the previous one (transitive).
- Consumers are deployed independently of the producer, so a consumer that has not been upgraded
  yet must read events written with the newer schema (forward as well as backward).

The cost is that a field can be added or removed only if it has a default; a required field can
never be removed, only deprecated by documentation.

## Consequences

- The registry is a runtime dependency of publication and consumption, not of the write path:
  the outbox stores JSON. A registry outage pauses the relay (tested). Consumers resolve writer
  schemas through the registry client's cache; consumption during an outage is not tested.
- Every schema change needs a history update reviewed with the code.

## Revisit when

- The Community License terms conflict with a deployment target: switch to Apicurio.
- A required field must be removed: that needs a new subject (a new record name or namespace
  version) and a migration plan for consumers, not a compatibility exception.
