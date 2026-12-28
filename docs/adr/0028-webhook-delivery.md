# ADR-0028: Webhook delivery through durable records, leases and two transactions

- Status: Accepted
- Date: 2026-12-24

## Context

Merchants need to learn about payment and refund changes without polling. Webhooks are the first
consumer of the event backbone that talks to systems Ledgerline does not control: receivers are
slow, fail, disappear, answer twice or not at all. Delivery must survive crashes, never hold a
database transaction or row lock across an HTTP call, never create a second delivery when the topic
is replayed, and never send a body that differs between attempts. A sender cannot know whether a
remote HTTP server processed a request whose answer was lost, so the target is at-least-once
delivery with a stable event id that receivers deduplicate by.

## Options

1. Send from the Kafka consumer directly. Couples consumer progress to receiver latency; a slow
   receiver blocks a partition, and retries over days do not fit a consumer.
2. Push delivery jobs to a separate queue. Adds infrastructure and a second source of truth for
   delivery state.
3. Fan out into durable delivery rows in PostgreSQL, dispatched by workers that claim rows with a
   lease. Delivery state lives next to the rest of the system's state and is queryable.

## Decision

Option 3.

- **Fan-out.** A consumer group `ledgerline.webhooks` on `ledgerline.payments` runs through the
  `IdempotentConsumer` (ADR-0027). In the consumer's transaction it maps the internal event to zero
  or more public events and inserts one `webhook_deliveries` row per enabled, subscribed endpoint
  with `ON CONFLICT (endpoint_id, event_id) DO NOTHING`. The rendered body is stored once and sent
  unchanged on every attempt. The inbox row prevents a second fan-out of a redelivered event; the
  unique key prevents a second delivery even when the topic is replayed under a new inbox name.
- **Public event ids** are derived deterministically from the internal event id and the public
  type (name-based UUID), so the same internal event always yields the same public ids.
- **Claim (transaction A).** First, `DELIVERING` rows whose lease expired and whose attempt cycle
  is used up (`cycle_attempts >= max_attempts`) are set to `FAILED` with error class
  `ATTEMPTS_EXHAUSTED_UNRECORDED`, without a request: their last attempt was sent but never
  recorded. Each is a CRITICAL review item. Then `SELECT ... FOR UPDATE OF d SKIP LOCKED` picks due
  `PENDING` rows and `DELIVERING` rows whose lease expired, of enabled endpoints, that still have
  an attempt left. Each is set to `DELIVERING` with a new lease id and
  `lease_until = now() + lease`, its attempt counters incremented, and an attempt row inserted
  naming the secrets it is signed with. Then commit.
- **Send.** Outside any transaction: decrypt the signing secrets in memory, sign, `POST` the stored
  bytes with a 10 s connect and 10 s total limit, no redirects, no retries in the client, reading at
  most 256 bytes of the response. The lease (60 s) is longer than connect plus request time.
- **Record (transaction B).** Lock the endpoint, then the delivery. Finish the attempt row. If the
  delivery is no longer `DELIVERING` under this lease id, another worker took over after the lease
  expired: record the attempt only. Otherwise apply the outcome: 2xx `SUCCEEDED`; 410 `FAILED` and
  the endpoint disabled (`GONE`); anything else `PENDING` with the next delay of the retry schedule
  (1 m, 5 m, 30 m, 2 h, 6 h, 12 h, 24 h, 24 h, each spread by up to 20%), or `FAILED` when the
  schedule or the delivery's attempt cap is used up; `CANCELED` if the endpoint was disabled
  meanwhile.
- **Auto-disable.** After a failed delivery, if the endpoint's last N completed deliveries (5) all
  failed and none succeeded within a period (72 h), the endpoint is disabled (`FAILING`) and its
  pending deliveries are canceled in the same transaction.
- **Redelivery** resets a `FAILED` or `CANCELED` delivery to `PENDING` with a new attempt cycle,
  keeping the attempt history and the body. **Test pings** are ordinary deliveries of type
  `webhook.ping`.
- **Lock order** within webhooks: endpoint row, then delivery row. The fan-out share-locks the
  subscribed endpoints, so disabling an endpoint (which locks it exclusively and cancels pending
  deliveries) cannot interleave with the creation of a new delivery. No ledger or payment lock is
  taken by the dispatcher.
- **Database enforcement.** Row triggers allow only the legal status transitions; a claim must
  increment the attempt count under a new lease; a redelivery must start a new cycle; counters
  change only with an attempt or a redelivery; completed deliveries are final; attempts are
  finished once and are otherwise append-only; no delete or truncate on any webhook table. The
  runtime role can update only the mutable columns.

## Consequences

- A worker that stops after the receiver answered but before transaction B causes a second send
  after the lease expires. The receiver sees the same event id and body twice. This is the
  documented at-least-once behavior; the `ledger.webhooks.lease.expirations` counter makes it
  visible.
- Ordering across deliveries is not guaranteed; receivers use `aggregate_version`.
- Several dispatcher threads and instances are safe: `SKIP LOCKED` plus leases mean a delivery is
  sent by one worker per lease.
- A receiver slower than the request limit is retried, never waited on; the request limit bounds
  how long a worker is occupied.
- Delivery rows are retained indefinitely, like other history. Retention is a later operational
  decision.

## Revisit when

- Delivery volume makes per-row claims a bottleneck (measure first).
- Merchants need ordered delivery per payment; that would need per-aggregate serialization of
  deliveries, at a cost in throughput and head-of-line blocking.
- Merchant-scoped API keys arrive; endpoint management then moves from `ledger:admin` to the
  merchant's own keys.

## Amendment: attempt cap enforced at claim

The first version capped attempts only when an outcome was recorded. A delivery whose outcome
could never be recorded (transaction B failing every time) stayed `DELIVERING`, was claimed again
after each lease expired, and was sent indefinitely. Two changes close this:

- Each delivery stores `max_attempts`, the attempt cap of its current cycle, taken from the retry
  schedule when the delivery is created and again when it is redelivered. The cap is stored rather
  than read from configuration so that the database can enforce it: the delivery guard (`LL132`)
  rejects entering `DELIVERING` beyond the cap and any change of the cap outside a redelivery. A
  configuration change applies to new cycles only.
- The claim never selects a delivery without an attempt left, and fails a lease-expired delivery
  at its cap without a request (`ATTEMPTS_EXHAUSTED_UNRECORDED`). Whether the receiver got the last
  request is unknown, so the delivery is a CRITICAL review item (`webhook_delivery_unrecorded`)
  until a person redelivers it.

The default schedule gained a second 24-hour delay: nine attempts over about 69 hours nominal (68.6 h), at most 82.3 hours with jitter.
