# ADR-0025: Outbox relay leadership and ordering

- Status: Accepted
- Date: 2026-12-24

## Context

The relay copies outbox rows to Kafka. Consumers rely on per-aggregate order (a payment's events
in timeline order), and every committed row must be published at least once. Several instances
of the service may run against one database. Identity values (`seq`) are allocated at insert and
can commit out of order across transactions.

## Options

Leadership: (1) every instance publishes, with row locks (`FOR UPDATE SKIP LOCKED`); (2) one
leader elected through a PostgreSQL session advisory lock; (3) an external coordinator.

Selection: (1) a watermark, "rows with `seq` greater than the last published"; (2) every row with
`published_at IS NULL`, in `seq` order.

## Decision

- **Single leader through a session advisory lock** (`pg_try_advisory_lock(0x4c65646765724f75)`)
  held by a dedicated JDBC connection opened outside the pool. The leader confirms on every loop
  that its session still holds the lock. A passive instance retries every
  `relay.passive-poll` (default 2 s). If the leader stops, closes its connection or its backend is terminated,
  PostgreSQL releases the lock and a passive relay takes over on its next check. Two publishers
  never run at once, because the lock is held by a live session, so concurrent publication
  cannot interleave rows of one aggregate.
- **Select by `published_at IS NULL ORDER BY seq`**, in batches of `relay.batch-size` (default 200). A watermark
  would skip a row with a lower `seq` that commits after a higher one has been published. This is
  the booking-sequence caveat recorded in DOMAIN_RESEARCH, and a test commits such a row on
  purpose and requires it to be published.
- **Order.** Per aggregate, events are inserted under the aggregate's lock, so `seq` order equals
  version order equals commit order for one aggregate. The relay sends in `seq` order, keyed by
  aggregate id, so one aggregate always lands on one partition, in order.
- **Producer.** `enable.idempotence=true`, `acks=all`, `max.in.flight.requests.per.connection=5`
  (the maximum at which the idempotent producer keeps per-partition order), `linger.ms=5`,
  `delivery.timeout.ms` configurable (default 30 s) with `request.timeout.ms` derived to stay
  within it, `auto.register.schemas=false`.
- **Failure.** Rows are marked published only after their acknowledgements, up to the first
  failure. On a failure the producer is closed at once, so nothing behind the failed record is
  delivered ahead of it, and the batch restarts from the oldest unpublished row after a capped,
  jittered backoff. No database transaction is open while waiting for Kafka; marking is one short
  `UPDATE`.
- **At least once.** A crash after an acknowledgement and before marking publishes the row again.
  Consumers deduplicate by event id ([ADR-0027](0027-consumer-inbox-and-projections.md)).
- **Outages.** With the broker or the registry unreachable, the API keeps working, rows
  accumulate, and the backlog count and oldest age are exported as metrics. Publication resumes
  when the dependency returns.

## Consequences

- Throughput is bounded by one relay per database. That is enough for this system's scale; it is
  measured only as a smoke observation so far.
- A row that cannot be published blocks the rows behind it (head-of-line blocking), by design,
  to keep order. The runbook in OPERATIONS.md covers it.
- Failover takes up to one passive poll after the old leader's session ends; a leader whose
  connection hangs without closing keeps the lock until PostgreSQL notices the dead session.

## Revisit when

- Relay throughput limits publication: partition the outbox by aggregate hash with one leader
  per partition, or move to change data capture.
