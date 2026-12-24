# Operations

How to watch Ledgerline and what to do when a signal fires. Metrics are scraped from
`/actuator/prometheus` (scope `ledger:admin`); the expressions below are PromQL. Thresholds are
starting points for a single deployment and should be tuned against observed traffic.

## Violations and review items

Ledgerline separates two kinds of findings:

- **Invariant violations** break a rule the system itself guarantees (double entry, balance
  materialization, refund limits, payment and ledger agreement; see
  [ENGINEERING_INVARIANTS](ENGINEERING_INVARIANTS.md)). Every violation is a defect or tampering
  and pages someone.
- **Review items** are conditions the system cannot settle by itself and that need a person, with
  a severity ([SYSTEM_ARCHITECTURE](SYSTEM_ARCHITECTURE.md#invariant-verifier)). They are reported
  as verifier warnings of a ledger, or per processor integration by
  `GET /v1/processor-integrations/{code}/review-items`, and counted by
  `ledger_review_items{severity}`.

## Alert conditions

| Alert | Condition | Severity | First response |
|---|---|---|---|
| Invariant violation | `max(ledger_invariant_violations) > 0` | Page | Open the ledger's latest verification run (`GET /v1/verification-runs/{id}`), stop manual changes to that ledger, and investigate the listed subjects. A balance drift can be checked with a `VERIFY` balance rebuild; `REPAIR` only after the cause is understood. |
| Contradicting callback | `delta(ledger_review_items{severity="CRITICAL"}[15m]) > 0`, or `ledger_review_items{severity="CRITICAL"} > 0` while the backlog is being worked | Page | A processor reports an outcome that contradicts a recorded definite one. Compare the callback (`processor_callbacks.raw_body`) with the payment's attempts and the processor's own records; the ledger was not changed by the callback. Correct a confirmed discrepancy with a reversal or adjustment. |
| Unconfirmed fence, unmatched callback or long-stuck payment | `ledger_review_items{severity="HIGH"} > 0` for 30 minutes | Ticket, same day | For a fence: the processor may still hold an authorization for a failed payment; ask the processor to void the authorization key. For an unmatched callback: find whether the processor key belongs to a payment of another integration or to a request Ledgerline never sent. For a payment in flight past the escalation threshold (`payment_in_flight_overdue`, `ESCALATED`): recovery has not run for hours; check the payment jobs as for late automatic handling, then the payment's attempts, and ask the processor for the operation's outcome by its key. |
| Late automatic handling | `ledger_review_items{severity="MEDIUM"} > 0` for 30 minutes | Ticket | Callbacks stay `PENDING` or payments stay in flight when the payment jobs are not running or keep failing: check `ledgerline.payments.jobs.enabled`, the application log for job errors, and processor reachability (`ledger_payments_processor_calls_seconds` by outcome). |
| Verifier not running | `sum(increase(ledger_verification_duration_seconds_count[30m])) == 0` | Ticket | The scheduled verification (`ledgerline.verification.schedule.*`) has stopped; check the scheduler log. |

CRITICAL items do not clear by themselves: a `CONFLICT` callback stays recorded, and there is no
review workflow yet, so alert on new ones (`delta`) once existing ones are known.

## Event backbone

Events are published from the transactional outbox by a single relay and consumed by idempotent
consumers ([SYSTEM_ARCHITECTURE](SYSTEM_ARCHITECTURE.md#event-backbone)). Kafka never feeds
balances: the ledger in PostgreSQL stays authoritative during any event outage, and nothing in
this section affects postings or payments.

### Event metrics

| Metric | Meaning |
|---|---|
| `ledger_outbox_backlog` | Outbox rows not yet published |
| `ledger_outbox_oldest_age_seconds` | Age of the oldest unpublished row |
| `ledger_outbox_relay_published_total` | Rows published |
| `ledger_outbox_relay_errors_total` | Failed publish batches |
| `ledger_outbox_relay_batch_seconds` | Batch publish latency |
| `ledger_outbox_relay_leader` | 1 on the instance whose relay holds leadership |
| `ledger_consumer_events_total{consumer,outcome}` | Consumed events by outcome: `APPLIED`, `DUPLICATE`, `STALE`, `PARKED` |
| `ledger_consumer_dead_letters_total{topic,consumer}` | Records sent to a dead-letter topic |
| `ledger_projection_lag{projection}` | Payment events published but not yet applied by the active projection version |
| `ledger_projection_parked{projection}` | Events held until an earlier version of their payment is applied |
| `kafka_consumer_fetch_manager_records_lag_max` and related | Kafka client consumer metrics, per client |

### Event alerts

| Alert | Condition | Severity | First response |
|---|---|---|---|
| Outbox backlog growing | `ledger_outbox_oldest_age_seconds > 300` | Ticket, same day; page after 1 hour | See "Growing outbox backlog". |
| No relay leader | `sum(ledger_outbox_relay_leader) == 0` for 5 minutes | Ticket, same day | See "Relay failover". |
| Dead letters | `increase(ledger_consumer_dead_letters_total[15m]) > 0` | Ticket | See "Dead-letter growth". |
| Projection behind | `ledger_projection_lag > 1000` for 15 minutes, or `ledger_projection_parked > 0` for 15 minutes | Ticket | Parked events wait for a dead-lettered predecessor: see "Dead-letter growth". Lag without parked events means the consumer is slow or stopped. |

### Broker outage

1. Confirm: `ledger_outbox_relay_errors_total` rises, `ledger_outbox_backlog` grows, and the
   relay log shows `Outbox relay batch failed` with the broker error as root cause. Postings and payments
   still succeed.
2. Restore the broker. The relay retries with a capped backoff (`ledgerline.events.relay.max-backoff`)
   and drains the backlog in insertion order without intervention.
3. Watch `ledger_outbox_backlog` return to 0 and `ledger_projection_lag` follow. Duplicates
   published around the outage are skipped by consumers (`outcome="DUPLICATE"`).

A Schema Registry outage looks the same from the relay (serialization fails before sending) and
recovers the same way.

### Growing outbox backlog

1. If `ledger_outbox_relay_errors_total` is flat and `ledger_outbox_relay_leader` is 0
   everywhere, no relay is running: see "Relay failover".
2. If errors rise, read the newest `last_error` values:
   `SELECT seq, event_type, publish_attempts, last_error FROM ledger.outbox_events
   WHERE published_at IS NULL ORDER BY seq LIMIT 20;`
   A broker or registry error means an outage (above). An error that repeats on the same `seq`
   while the broker is healthy means that one row cannot be published (for example a schema
   mismatch after a deployment). Publication stops at that row by design to preserve order;
   fix the cause (deploy the schema or the code), never delete or edit the row.
3. If there are no errors but the oldest age keeps rising, the relay is slower than the write rate:
   raise `ledgerline.events.relay.batch-size` and check broker latency
   (`ledger_outbox_relay_batch_seconds`).

### Dead-letter growth

1. List records: `GET /v1/admin/dead-letters?topic=ledgerline.payments` (admin) shows
   each record's original coordinates, failure class and message, and whether it was replayed.
2. Poison records (`PoisonEventException`, deserialization failures) are not valid events; keep
   them for analysis and do not replay them.
3. Handler failures need a code or data fix first. Successors of the failed event are parked
   (`ledger_projection_parked`), so the projection for that payment is stale until the replay.
4. After deploying the fix, replay: `POST /v1/admin/dead-letter-replays` with the original topic,
   the dead-letter partition and an offset range.
   Each record is replayed at most once; an event that was already applied is skipped by the
   inbox. Parked successors apply in order right after it.
5. If dead-letter publication itself fails (broker down), the record is retried in place and its
   partition does not advance until it succeeds.

### Projection rebuild

Use when the projection's logic changed or projection health reports mismatches.

1. `POST /v1/admin/projections/merchant-activity/rebuilds` (admin) returns 202 with the rebuild
   id; a second request while one runs returns 409.
2. The new version consumes the topic from the earliest offset under its own consumer group.
   Reads keep using the active version meanwhile.
3. When the new version has reached the live group's committed offsets and holds no parked events,
   reads switch in one update and the old version's rows are deleted.
4. `GET /v1/admin/projections/merchant-activity` shows the active and building versions, lag and
   parked counts; `GET /v1/admin/projections/merchant-activity/health?merchantId=...` compares
   the projection with the payment tables.

### Relay failover

Exactly one relay per database publishes, the one whose dedicated connection holds the session
advisory lock `0x4c65646765724f75`.

1. Find the holder:
   `SELECT pid, application_name, backend_start FROM pg_stat_activity
   WHERE pid IN (SELECT pid FROM pg_locks WHERE locktype = 'advisory'
   AND objid = x'65724f75'::int AND classid = x'4c656467'::int);`
2. If the holding instance is gone but its session lingers, terminate the backend
   (`SELECT pg_terminate_backend(<pid>)`, as a superuser). A passive relay takes over within
   `ledgerline.events.relay.passive-poll` and continues from the oldest unpublished row.
3. If no instance holds the lock, check that `ledgerline.events.relay.enabled` is true and that the
   relay can open its own database connection (it does not use the pool).
