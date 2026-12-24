# ADR-0027: Idempotent consumers, dead letters and rebuildable projections

- Status: Accepted
- Date: 2026-12-24

## Context

Kafka delivers at least once. A consumer can see an event twice (relay republish, redelivery
after a crash before the offset commit, a rebalance) and can see events of one aggregate out of
order when an earlier one was dead-lettered and replayed. Read models built from events must be
correct regardless, and must be rebuildable from the topics.

Definition used throughout: **effectively-once business effects** means at-least-once delivery
plus idempotent consumers whose side effects and deduplication record commit in one database
transaction. End-to-end exactly-once delivery is not claimed.

## Decision

- **Inbox in the effect's transaction.** `IdempotentConsumer` runs each event in one READ
  COMMITTED transaction: lock the aggregate for this consumer (transaction-level advisory lock),
  skip if the event id is already in `consumed_events` or parked, compare the event's
  `aggregate_version` with the consumer's position in `consumer_positions`, insert the inbox row,
  apply the handler's effect, advance the position, then commit.
- **Acknowledge after commit.** Listener containers use `MANUAL_IMMEDIATE` acknowledgement and
  acknowledge only after the transaction has committed. A crash between commit and
  acknowledgement redelivers the event, and the inbox skips it.
- **Version policy.** An older or equal version is recorded as `STALE` with no effect. A version
  ahead of the position is parked in `parked_events`. When the missing version is applied, the
  parked successors are applied in order in the same transaction.
- **Errors.** Transient failures are retried in place with exponential backoff, bounded by
  `consumers.retries`, `consumers.initial-backoff` and `consumers.max-backoff`. A record that cannot be deserialized, or that still fails after the
  retries, is published to `<topic>.dlt` with the original key, value and headers plus the
  failure class, message and origin coordinates, and the offset is then committed. If the
  dead-letter publication itself fails, the record is retried and the partition does not advance
  (documented in KNOWN_LIMITATIONS).
- **Replay.** `POST /v1/admin/dead-letter-replays` (admin) republishes selected dead-letter
  records to their original topic and records each replay in `dead_letter_replays`, so a record is
  replayed at most once. The consumer's inbox makes a replayed event that was already applied a
  no-op.
- **Rebalancing** needs nothing extra: the inbox and per-aggregate lock make a second delivery to
  a new partition owner harmless. A test starts a second consumer in the group mid-stream and
  stops the first.
- **First projection: merchant activity.** `merchant_activity` rows are keyed by projection
  version and filled only from `ledgerline.payments`. Reads go through `projection_state`, which
  names the active version. A rebuild creates a new version with a new consumer group reading from
  the earliest offset; when its committed offsets have reached the live group's and nothing is
  parked, one `UPDATE` of `projection_state` switches reads, and the old version's rows are
  deleted afterwards. Readers therefore see the old or the new version, never a partial one.
- **Projection health** compares the projection with `payment_intents` and refunds for a merchant
  once the consumer has caught up. It is a separate report, not part of the invariant verifier,
  because the projection is eventually consistent by design.

## Consequences

- Each consumed event costs an inbox row, a position update and an advisory lock. The inbox needs
  a retention policy later.
- Ordering problems become visible as parked events and dead letters rather than silent
  misapplication.

## Revisit when

- A consumer has effects outside PostgreSQL (for example merchant webhooks): it needs an outbox
  of its own for the external call, with the same inbox for deduplication.
