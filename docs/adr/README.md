# Architecture Decision Records

Each record states the context, the options considered, the decision, its consequences and the
conditions under which it should be revisited. Records are not edited after acceptance except to
change their status; a changed decision gets a new record that supersedes the old one.

| ADR | Title | Status |
|---|---|---|
| [0001](0001-modular-monolith.md) | Modular monolith | Accepted |
| [0002](0002-postgresql-system-of-record.md) | PostgreSQL as system of record with database-enforced invariants | Accepted |
| [0003](0003-spring-jdbc-over-jpa.md) | Spring JDBC instead of JPA | Accepted |
| [0004](0004-integer-minor-units.md) | Money as integer minor units | Accepted |
| [0005](0005-ordered-pessimistic-locking.md) | Pessimistic ordered locking at Read Committed | Proposed |
| [0006](0006-transactional-outbox-and-inbox.md) | Transactional outbox and inbox dedupe for effectively-once processing | Accepted |
| [0007](0007-version-pins.md) | Version pins: Spring Boot 4.1, PostgreSQL 18, Java 21 | Accepted |
| [0008](0008-application-maintained-balances.md) | Application-maintained materialized balances | Accepted |
| [0009](0009-api-money-representation.md) | Money in the API as decimal strings | Accepted |
| [0010](0010-idempotency-semantics.md) | Idempotency keys record committed successes only | Accepted |
| [0011](0011-api-key-authentication.md) | Scoped API keys with hashed secrets | Accepted |
| [0012](0012-verifier-snapshot-isolation.md) | Invariant verifier on a single REPEATABLE READ snapshot | Accepted |
| [0013](0013-capture-as-separate-transaction.md) | Hold capture as a separate posted transaction | Accepted |
| [0014](0014-period-enforcement.md) | Accounting period enforcement and race-free close | Accepted |
| [0015](0015-database-timeout-defaults.md) | Database session timeout defaults | Accepted |
| [0016](0016-fx-conversion.md) | FX conversion through role-identified position accounts with database-verified rounding | Accepted |
| [0017](0017-scope-expansion-to-payments-infrastructure.md) | Scope expansion to payments infrastructure | Accepted |
| [0018](0018-payment-execution-protocol.md) | Payment execution protocol and uncertain outcomes | Accepted |
| [0019](0019-payment-idempotency.md) | Payment idempotency | Accepted |
| [0020](0020-processor-simulator-and-resilience.md) | Processor simulator, circuit breaker and contract tests | Accepted |
| [0021](0021-authorization-fencing.md) | Fencing failed authorizations | Accepted |
| [0022](0022-processor-callback-inbox.md) | Processor callbacks through a durable inbox | Accepted |
| [0023](0023-append-only-migrations.md) | Append-only database migrations | Accepted |
| [0024](0024-outbox-storage-and-completeness.md) | Outbox storage format and database-enforced completeness | Accepted |
| [0025](0025-relay-leadership-and-ordering.md) | Outbox relay leadership and ordering | Accepted |
| [0026](0026-schema-registry.md) | Confluent Schema Registry with Avro and FULL_TRANSITIVE compatibility | Accepted |
| [0027](0027-consumer-inbox-and-projections.md) | Idempotent consumers, dead letters and rebuildable projections | Accepted |
| [0028](0028-webhook-delivery.md) | Webhook delivery through durable records, leases and two transactions | Accepted |
| [0029](0029-webhook-secret-encryption.md) | Webhook signing secrets encrypted with AES-256-GCM under configured keys | Accepted |
| [0030](0030-webhook-ssrf-protection.md) | SSRF protection with send-time address validation and connection pinning | Accepted |
| [0031](0031-spring-batch-settlement-jobs.md) | Settlement jobs on Spring Batch with database-enforced idempotency | Accepted |
| [0032](0032-settlement-accounting.md) | Settlement accounting through clearing and processor fee expense | Accepted |
| [0033](0033-settlement-calendar-rules.md) | Settlement calendar rules | Accepted |
| [0034](0034-payout-eligibility-and-accounting.md) | Payout eligibility and accounting through payouts in transit | Accepted |
| [0035](0035-payout-files.md) | Deterministic payout instruction files | Accepted |
| [0036](0036-read-only-views-across-modules.md) | Read-only views for reads across modules | Accepted |
| [0037](0037-inbound-file-ingestion.md) | Inbound files registered once, validated whole and staged before reconciliation | Accepted |
| [0038](0038-matching-and-break-model.md) | Exact shared matching keys, expectations and a single break per finding | Accepted |
| [0039](0039-bank-cash-recognition.md) | Bank cash recognized only from matched statement lines | Accepted |
| [0040](0040-camt053-subset.md) | camt.053.001.08 subset with Ledgerline's own subset schema | Accepted |
| [0041](0041-degraded-reference-matching.md) | Matching degraded references under mutual uniqueness, with an ambiguity queue | Accepted |
| [0042](0042-maker-checker-approvals.md) | Maker-checker approvals for protected adjustments, write-offs and manual matches | Accepted |
| [0043](0043-fault-injection-and-correctness-oracle.md) | Fault injection against the running topology with one correctness oracle | Accepted |
| [0044](0044-container-image-hardening.md) | Hardened, reproducible container images | Accepted |
| [0045](0045-backup-and-point-in-time-recovery.md) | Base backups with continuous WAL archiving for point-in-time recovery | Accepted |
| [0046](0046-proof-over-asserted-state.md) | Proof over asserted state | Accepted (direction); implementation pending |
| [0047](0047-cutoff-and-reconciling-items.md) | Cutoff and reconciling-item model | Accepted (direction); implementation pending |
| [0048](0048-beneficial-ownership-and-titling-evidence.md) | Beneficial-ownership model and titling evidence | Accepted (direction); implementation pending |
| [0049](0049-independent-verifier-isolation.md) | Independent verifier isolation | Accepted (direction); implementation pending |
| [0050](0050-regulatory-positioning.md) | Regulatory positioning: proposed versus current requirements | Accepted (direction); implementation pending |
