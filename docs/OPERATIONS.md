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
| Contradicting callback or unrecorded webhook | `delta(ledger_review_items{severity="CRITICAL"}[15m]) > 0`, or `ledger_review_items{severity="CRITICAL"} > 0` while the backlog is being worked | Page | A processor reports an outcome that contradicts a recorded definite one. Compare the callback (`processor_callbacks.raw_body`) with the payment's attempts and the processor's own records; the ledger was not changed by the callback. Correct a confirmed discrepancy with a reversal or adjustment. For `webhook_delivery_unrecorded`: see "Unrecorded webhook attempts". For `payout_integrity_incident`: see "Payout integrity incidents". |
| Unconfirmed fence, unmatched callback or long-stuck payment | `ledger_review_items{severity="HIGH"} > 0` for 30 minutes | Ticket, same day | For a fence: the processor may still hold an authorization for a failed payment; ask the processor to void the authorization key. For an unmatched callback: find whether the processor key belongs to a payment of another integration or to a request Ledgerline never sent. For a payment in flight past the escalation threshold (`payment_in_flight_overdue`, `ESCALATED`): recovery has not run for hours; check the payment jobs as for late automatic handling, then the payment's attempts, and ask the processor for the operation's outcome by its key. |
| Late automatic handling | `ledger_review_items{severity="MEDIUM"} > 0` for 30 minutes | Ticket | Callbacks stay `PENDING` or payments stay in flight when the payment jobs are not running or keep failing: check `ledgerline.payments.jobs.enabled`, the application log for job errors, and processor reachability (`ledger_payments_processor_calls_seconds` by outcome). |
| Verifier not running | `sum(increase(ledger_verification_duration_seconds_count[30m])) == 0` | Ticket | The scheduled verification (`ledgerline.verification.schedule.*`) has stopped; check the scheduler log. |

CRITICAL items do not clear by themselves: a `CONFLICT` callback stays recorded, an unrecorded
webhook delivery stays `FAILED` until it is redelivered, a payout integrity incident stays open
until it is resolved, and there is no general review workflow yet, so alert on new ones (`delta`)
once existing ones are known.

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

## Merchant webhooks

Webhooks are fanned out from `ledgerline.payments` into `webhook_deliveries` and sent by the
dispatcher ([SYSTEM_ARCHITECTURE](SYSTEM_ARCHITECTURE.md#merchant-webhooks)). A webhook problem
never affects payments or the ledger: at worst merchants learn of changes late. Delivery state and
every attempt are visible through `GET /v1/merchants/{id}/webhook-deliveries` and
`GET /v1/webhook-deliveries/{id}`.

### Webhook metrics

| Metric | Meaning |
|---|---|
| `ledger_webhooks_backlog_due` | Deliveries due now and not yet claimed |
| `ledger_webhooks_backlog_oldest_due_age` | Seconds the oldest due delivery has waited |
| `ledger_webhooks_deliveries_total{event_type,outcome}` | Finished attempts: `succeeded`, `retry`, `failed`, `canceled` |
| `ledger_webhooks_delivery_latency_seconds{result}` | Attempt latency by `2xx` to `5xx` or `error` |
| `ledger_webhooks_delivery_attempts` | Attempts per completed delivery |
| `ledger_webhooks_endpoints_disabled_total{reason}` | Endpoints disabled automatically: `gone` (410) or `failing` |
| `ledger_webhooks_lease_expirations_total` | Deliveries claimed again after a lease expired; each is a possible duplicate send |
| `ledger_webhooks_ssrf_rejections_total{stage,reason}` | URLs or addresses refused at registration or at send time |
| `ledger_webhooks_redirects_refused_total` | Receivers that answered with a redirect |
| `ledger_webhooks_attempts_exhausted_unrecorded_total` | Deliveries failed at claim without a request: their last attempt was sent but never recorded |

### Webhook alerts

| Alert | Condition | Severity | First response |
|---|---|---|---|
| Webhook backlog growing | `ledger_webhooks_backlog_oldest_due_age > 300` for 10 minutes | Ticket, same day | See "Growing webhook backlog". |
| Endpoints disabled | `increase(ledger_webhooks_endpoints_disabled_total[1h]) > 0` | Ticket | See "Auto-disabled endpoint". |
| Duplicate sends | `increase(ledger_webhooks_lease_expirations_total[15m]) > 0` | Ticket | Workers stopped mid-attempt or attempts outlasted the lease; check for restarts and for `lease` being shorter than connect plus request time. |
| Send-time SSRF rejections | `increase(ledger_webhooks_ssrf_rejections_total{stage="send"}[1h]) > 0` | Ticket, same day | A registered host now resolves to an internal address. Find the endpoint from delivery attempts with error class `BLOCKED_ADDRESS`, disable it and contact the merchant. |

### Unrecorded webhook attempts

A delivery whose outcome cannot be recorded (transaction B fails, for example because the database
rejects the update) is claimed again after each lease expiry until its attempt cycle is used up.
It is then `FAILED` with error class `ATTEMPTS_EXHAUSTED_UNRECORDED`, counted by
`ledger_webhooks_attempts_exhausted_unrecorded_total`, and reported as a CRITICAL verifier warning
`webhook_delivery_unrecorded`.

1. Find the cause in the application log: "Webhook delivery ... attempt was not recorded" lines
   name the delivery and the exception class. Fix it before redelivering, or the next cycle fails
   the same way.
2. Ask the merchant whether they received the event (`Ledgerline-Event-Id`); the attempt rows show
   when each request was sent.
3. Redeliver with `POST /v1/webhook-deliveries/{id}/redeliveries`. The receiver deduplicates by
   event id, so a redelivery is safe even if an earlier request arrived.

### Receiver outage

1. Confirm from the delivery list (filter `status=PENDING`, or an endpoint's recent deliveries)
   that failures are one endpoint's, with error classes such as `CONNECTION_REFUSED`, `TIMEOUT` or
   5xx statuses.
2. Nothing needs to be done while the outage lasts: deliveries retry on the schedule (1 m, 5 m,
   30 m, 2 h, 6 h, 12 h, 24 h, 24 h, each spread by up to 20%) and succeed once the receiver is
   back.
3. If the outage lasts long enough for the endpoint to be disabled (`FAILING`), follow
   "Auto-disabled endpoint" once the receiver is back.

### Growing webhook backlog

1. Check that the dispatcher runs: `ledgerline.webhooks.dispatcher.enabled`, and the application
   log for dispatcher errors.
2. Check `ledger_webhooks_delivery_latency_seconds`: slow receivers occupy dispatcher threads for
   up to the request limit (10 s). Raise `ledgerline.webhooks.dispatcher.threads` or run more
   instances; claims use `SKIP LOCKED`, so instances do not send the same delivery under one lease.
3. If one merchant's endpoint produces most of the backlog and keeps failing, disabling it
   (`PATCH /v1/webhook-endpoints/{id}` with `"status": "DISABLED"`) cancels its pending deliveries;
   they can be redelivered later.
4. If the backlog is empty but webhooks are missing, check the fan-out: the consumer group
   `ledgerline.webhooks` lag (`kafka_consumer_fetch_manager_records_lag_max`) and its dead letters
   (`ledger_consumer_dead_letters_total{consumer="webhooks"}`).

### Auto-disabled endpoint

1. Read the endpoint (`GET /v1/webhook-endpoints/{id}`): `disabledReason` is `GONE` (the receiver
   answered 410) or `FAILING` (its last deliveries all failed and none succeeded within the
   period).
2. Look at the latest attempts of its deliveries for the status codes, error classes and response
   excerpts, and agree with the merchant that the receiver is fixed.
3. Re-enable it with `PATCH /v1/webhook-endpoints/{id}` and `"status": "ENABLED"`, then send
   `POST /v1/webhook-endpoints/{id}/test` and confirm the ping succeeds.
4. Re-enabling does not restart canceled or failed deliveries. Redeliver the ones the merchant
   needs with `POST /v1/webhook-deliveries/{id}/redeliveries` (one `Idempotency-Key` each). They
   are sent with their original bodies and event ids.

### Secret rotation

1. `POST /v1/webhook-endpoints/{id}/secret-rotations` with an `Idempotency-Key`. Store the
   returned secret; it is shown only in this response.
2. During the overlap (`ledgerline.webhooks.rotation-overlap`, 24 h by default) every request is
   signed with the old and the new secret. The merchant deploys the new secret within the overlap.
3. After the overlap the maintenance job marks the old secret `RETIRED`; the endpoint's `secrets`
   list shows the statuses. A merchant who suspects a leaked secret should rotate and deploy
   immediately; the overlap cannot be shortened per endpoint.

### Encryption key rotation

Signing secrets are encrypted under the key named by `ledgerline.webhooks.active-key-id`
([ADR-0029](adr/0029-webhook-secret-encryption.md)).

1. Generate a 32-byte key (for example `openssl rand -base64 32`) and add it under a new key id,
   for example `LEDGERLINE_WEBHOOKS_ENCRYPTIONKEYS_K2`, keeping the old key configured.
2. Set `ledgerline.webhooks.active-key-id` to the new id and restart. New and rotated secrets use
   the new key; existing secrets stay readable under the old one.
3. To retire the old key, rotate the signing secret of every endpoint whose secrets use it
   (`webhook_secrets.key_id`), wait until those secrets are `RETIRED`, then remove the old key.
   Removing a key that still has `ACTIVE` or `RETIRING` secrets makes their deliveries fail with
   `SECRET_UNAVAILABLE`.

## Settlement

Settlement jobs assign captured and refunded card items to one batch per processor, currency and
settlement date and close the batch with one `SETTLEMENT` posting
([SYSTEM_ARCHITECTURE](SYSTEM_ARCHITECTURE.md#settlement), [ADR-0031](adr/0031-spring-batch-settlement-jobs.md)).
A settlement problem never changes payments: at worst the processor receivable stays high until
the batch closes. Batches are listed by `GET /v1/ledgers/{ledgerId}/settlement-batches` and shown
with their items by `GET /v1/settlement-batches/{batchId}`; job executions by
`GET /v1/settlement-jobs/{executionId}`.

### Settlement metrics

| Metric | Meaning |
|---|---|
| `ledger_settlement_job_executions_total{status}` | Finished job executions by Spring Batch status (`COMPLETED`, `FAILED`, ...) |
| `ledger_settlement_items_assigned_total{integration,currency}` | Items inserted into batches |
| `ledger_settlement_items_late_total{integration,currency}` | Items assigned to a batch later than their own settlement date |
| `ledger_settlement_items_deferred_total{integration,currency}` | Items found for a batch that had already closed; they wait for a later date |
| `ledger_settlement_batch_close_duration_seconds{integration,currency}` | Time to close and post a batch |
| `ledger_settlement_items_overdue` | Items still unassigned longer than `ledgerline.settlement.overdue-threshold` (default 2 days) past their settlement date, as of the last verifier run |

### Settlement alerts

| Alert | Condition | Severity | First response |
|---|---|---|---|
| Settlement job failed | `increase(ledger_settlement_job_executions_total{status="FAILED"}[1h]) > 0` | Ticket, same day | See "Failed settlement job". |
| Overdue settlement items | `ledger_settlement_items_overdue > 0` (also a HIGH review item `settlement_items_overdue`) | Ticket, same day | See "Overdue items". |
| Late items | `increase(ledger_settlement_items_late_total[1d]) > 0` | Information | Items captured before a cutoff committed after their batch closed, or a job ran late. They settle in the next batch; reconciliation will show them as timing differences against the processor's report. |

### Failed settlement job

1. Read the execution: `GET /v1/settlement-jobs/{executionId}` shows the failed step, its counts
   and the exit description; the application log has the exception.
2. Fix the cause. Common ones: missing settlement terms or fee schedule for the currency
   (`SETTLEMENT_TERMS_NOT_FOUND`, `FEE_SCHEDULE_NOT_FOUND`), no settlement clearing or processor
   fee expense account in the batch's currency (`SETTLEMENT_ACCOUNT_MISSING`: create it with
   `POST /v1/ledgers/{ledgerId}/accounts` and `systemRole`), or no open accounting period at the
   close time.
3. Restart with `POST /v1/settlement-jobs/{executionId}/restart`, or launch the same batch again
   with `POST /v1/settlement-jobs`. The job resumes at the failed step; items already assigned are
   not assigned again and a batch already closed is not posted again.
4. A launch answered with `SETTLEMENT_JOB_RUNNING` means another instance or the scheduler is
   running that batch now; wait and read its execution instead.
5. An execution can show `STARTED` although nothing runs it, when the process running it was
   killed. Every run holds the batch's PostgreSQL session advisory lock, which ends with the dead
   process's session, so the next launch or restart of that batch takes the lock, marks the
   abandoned execution `FAILED` (log line "was left STARTED by a process that ended") and resumes
   from its failed step. No manual change to the job repository is needed.

### Overdue items

An item is overdue when its settlement date is more than the threshold in the past and it is in no
batch. The review item names the processor, the latest settlement date concerned and the count.

1. Check that the scheduler is enabled (`ledgerline.settlement.scheduler.enabled`) and look for
   failed executions of that processor.
2. Check the integration's settlement terms and calendar: a processor without terms for the
   currency is never settled.
3. Launch the missing dates with `POST /v1/settlement-jobs` (only dates whose last cutoff has
   passed are accepted). The scheduler re-launches only `catch-up-days` business days back.

### Calendar changes

Holidays are added with `PUT /v1/business-calendars/{code}/holidays/{date}` and removed with
`DELETE` ([ADR-0033](adr/0033-settlement-calendar-rules.md)). A change never alters a closed
batch, and items already in an open batch stay there. Make holiday changes before the batches of
the affected dates are assembled, that is before the cutoff of the last trade day settling on
them. A holiday added afterwards leaves the batch already closed for that date in place: the
processor will report those items on another date, and reconciliation shows them as timing
differences. Settlement terms (cutoff, lag) changed with `PUT
/v1/processor-integrations/{code}/settlement-terms/{currency}` apply from the next job run in the
same way.

## Payouts

Payout jobs turn what the platform owes merchants into payouts and synthetic instruction files
([PAYOUTS.md](api/PAYOUTS.md), [ADR-0034](adr/0034-payout-eligibility-and-accounting.md),
[ADR-0035](adr/0035-payout-files.md)). A payout problem never changes payments or settlement: at
worst merchants are paid later. Payouts are listed by `GET /v1/ledgers/{ledgerId}/payouts` and shown
with their items by `GET /v1/payouts/{payoutId}`; job executions by `GET /v1/payout-jobs/{executionId}`;
what a merchant is owed by `GET /v1/merchants/{merchantId}/payout-balance`.

The scheduler (`ledgerline.payouts.scheduler.*`) runs every 15 minutes. For each ledger and currency
with payout settings it launches the assembly job, then the file job when the date has `CREATED`
payouts, for today (after `assemble-after`, 18:00 UTC by default) and the `catch-up-days`
(default 3) calendar days before. A completed date is a no-op.

### Payout metrics

| Metric | Meaning |
|---|---|
| `ledger_payouts_created_total{currency}` | Payouts created |
| `ledger_payouts_created_amount_minor_total{currency}` | Their amount in minor units |
| `ledger_payouts_carried_forward_total{currency,reason}` | Merchants due on a payout date that received no payout: `DISABLED`, `DESTINATION_INVALID`, `NO_ITEMS`, `NOT_POSITIVE`, `BELOW_MINIMUM`, `INSUFFICIENT_BALANCE` |
| `ledger_payouts_returned_total{currency,reason}` | Payouts returned by the bank, by return reason |
| `ledger_payouts_transitions_total{status}` | Payout status changes |
| `ledger_payouts_files_total{currency}` | Instruction files written |
| `ledger_payouts_job_executions_total{job,status}` | Finished payout job executions by Spring Batch status |
| `ledger_payouts_submitted_overdue` | Payouts submitted longer than `ledgerline.payouts.submitted-overdue-threshold` (default 3 days) without an outcome, as of the last verifier run |
| `ledger_payouts_eligible_overdue` | Enabled merchants with eligible items that a payout date should have paid more than `ledgerline.payouts.eligible-overdue-threshold` (default 2 days) ago, as of the last verifier run |

### Payout alerts

| Alert | Condition | Severity | First response |
|---|---|---|---|
| Payout job failed | `increase(ledger_payouts_job_executions_total{status="FAILED"}[1h]) > 0` | Ticket, same day | See "Failed payout job". |
| Submitted payouts without outcome | `ledger_payouts_submitted_overdue > 0` (also a HIGH review item `payout_submitted_overdue`) | Ticket, same day | Ask the bank for the outcome, then record it (see "Returned payout"). |
| Unpaid eligible items | `ledger_payouts_eligible_overdue > 0` (also a HIGH review item `payout_items_overdue`) | Ticket, same day | See "Unpaid eligible items". |
| Returns | `increase(ledger_payouts_returned_total[1d]) > 0` | Information | See "Returned payout". |
| Insufficient merchant balance | `increase(ledger_payouts_carried_forward_total{reason="INSUFFICIENT_BALANCE"}[1d]) > 0` | Information | The merchant's payable is lower than its eligible items, usually after refunds or adjustments posted outside payments. The items wait; check the merchant's account entries. |

### Failed payout job

1. Read the execution: `GET /v1/payout-jobs/{executionId}` shows the failed step and its exit
   description; the application log has the exception.
2. Fix the cause. Common ones: no payouts in transit account in the currency (create it with
   `POST /v1/ledgers/{ledgerId}/accounts` and `systemRole` `PAYOUTS_IN_TRANSIT`), no open accounting
   period at the posting time, or an unwritable `ledgerline.payouts.file-directory`.
3. Restart with `POST /v1/payout-jobs/{executionId}/restart` or launch the same date again with
   `POST /v1/payout-jobs`. Payouts already created are not created again: a source transaction is in
   at most one active payout, enforced by the database. A file already recorded is written again
   with the same bytes.
4. `PAYOUT_JOB_RUNNING` means a job of the same ledger, currency and date runs now; wait and read
   its execution instead. An execution left `STARTED` by a killed process is marked `FAILED` and
   resumed by the next launch or restart of that date, as for settlement jobs.

### Returned payout

Record the bank's answer with `POST /v1/payouts/{payoutId}/returned` and the reason. The return
posts a `PAYOUT_REVERSAL`, which puts the amount back on the merchant's payable, and releases the
payout's items: the next payout date pays them again. Before that date, fix the destination (`PUT
/v1/merchants/{merchantId}/payout-settings` with a new token), or set `payoutsEnabled` to `false`
if the merchant must not be paid until the destination is confirmed. A payout reported paid is
recorded with `POST /v1/payouts/{payoutId}/paid`; both calls answer 200 when repeated.

### Cancel before submission

A `CREATED` payout can be canceled with `POST /v1/payouts/{payoutId}/cancel` until the file job
submits it. The cancel posts a `PAYOUT_REVERSAL` and releases the items for a later payout. To keep
the merchant from being paid again on the next date, disable payouts first. A submitted payout
cannot be canceled (409 `INVALID_PAYOUT_TRANSITION`): wait for the bank's outcome.

### Disabling a merchant

`PUT /v1/merchants/{merchantId}/payout-settings` with `payoutsEnabled` `false`. Captures and
refunds keep accruing on the merchant payable and become eligible as usual, but assembly creates no
payout (carried forward with reason `DISABLED`) and the merchant leaves the overdue review. Payouts
already created are not affected: cancel a `CREATED` one if needed. Enabling payouts again pays
every eligible item on the next payout date.

### Payout integrity incidents

Every payout write (assembly, file recording, paid, returned, cancel) runs the payout checks the
database defers to commit before it returns. A payout that would leave the merchant payable
without enough balance (`LL155`) becomes 409 `INSUFFICIENT_MERCHANT_BALANCE`. A payout found
inconsistent with its items, postings, file or events (`LL152`) becomes 500
`PAYOUT_INTEGRITY_VIOLATION`: the write rolls back, an ERROR line names the operation, payout and
incident, and the incident is recorded in its own transaction. Both count in
`ledger_database_backstop_rejections_total` (`payouts_funded`, `payouts_consistent`), since the
application's own checks should have stopped them. In a payout job the error fails the chunk and
the execution can be restarted once the cause is fixed.

1. List open incidents with `GET /v1/ledgers/{ledgerId}/payout-incidents?open=true`; each names
   the operation, the payout and the database's message.
2. Run verification on the ledger: the incident is a CRITICAL `payout_integrity_incident`
   warning, and any data that disagrees is listed as a violation.
3. Repair the cause (for data changed outside the application, a reviewed migration or an
   adjustment), then retry the operation.
4. Record what was done with `POST /v1/payout-incidents/{incidentId}/resolve` and a `note`; the
   incident then stops counting as a review item. Incidents are never deleted.

### Invalid payout destination

A payout returned with `ACCOUNT_CLOSED`, `INVALID_DESTINATION` or `DESTINATION_FROZEN` marks the
merchant's destination `INVALID`; assembly carries the merchant forward with reason
`DESTINATION_INVALID` instead of sending money to the same destination again. Obtain a new
destination from the merchant and save it with `PUT /v1/merchants/{merchantId}/payout-settings`.
Saving a different `destinationToken` resets the status to `VALID`, and the next payout date pays
every released item once. Saving the same token keeps it `INVALID`.

### Unpaid eligible items

The review item names the merchant, the payout date that should have paid the items (`dueOn`),
the item count and the eligible amount in minor units.

1. Check `ledger_payouts_carried_forward_total` for that merchant's currency: `BELOW_MINIMUM`,
   `NOT_POSITIVE` and `INSUFFICIENT_BALANCE` are expected outcomes, not faults; `DESTINATION_INVALID`
   needs a new destination (see above).
2. Check that the scheduler is enabled and look for failed payout job executions.
3. Launch the missed dates with `POST /v1/payout-jobs` (dates after today are refused).

## Reconciliation

Inbound files (processor settlement reports, bank payout status files, bank statements) are
uploaded with `POST /v1/ledgers/{ledgerId}/inbound-files` or dropped into the poller directory,
validated whole, staged and reconciled by a job
([RECONCILIATION](api/RECONCILIATION.md), [ADR-0037](adr/0037-inbound-file-ingestion.md),
[ADR-0038](adr/0038-matching-and-break-model.md)). Bank cash moves only for statement lines that
match a settlement batch, a paid payout or a configured bank fee rule
([ADR-0039](adr/0039-bank-cash-recognition.md)). Every other difference is a break in the break
register: `GET /v1/ledgers/{ledgerId}/reconciliation-breaks`, and the day's counts in
`GET /v1/ledgers/{ledgerId}/reconciliation-summary`.

### Reconciliation metrics

| Metric | Meaning |
|---|---|
| `ledger_reconciliation_files{kind,status}` | Inbound files by kind and status, refreshed by the verifier |
| `ledger_reconciliation_files_finished_total{kind,status}` | Files that reached `RECONCILED` or `REJECTED` |
| `ledger_reconciliation_lines_matched_total{kind}` | Staged lines matched |
| `ledger_reconciliation_breaks_opened_total{kind}` / `ledger_reconciliation_breaks_resolved_total{kind,resolution}` | Break transitions |
| `ledger_reconciliation_breaks_open{kind,age}` | Open breaks by kind and age bucket |
| `ledger_reconciliation_unmatched_cash_minor` | Absolute sum of bank statement lines in open breaks (minor units, all currencies) |
| `ledger_reconciliation_cash_postings_total{kind,currency}` | `BANK_DEPOSIT`, `PAYOUT_CLEARED` and `BANK_FEE` postings |
| `ledger_reconciliation_job_executions_total{status}` | Finished reconciliation job executions |

### Reconciliation alerts

| Alert | Condition | Severity | First response |
|---|---|---|---|
| Rejected file | `increase(ledger_reconciliation_files_finished_total{status="REJECTED"}[1h]) > 0` | Ticket, same day | See "Rejected file". |
| Cash difference | HIGH review item `cash_balance_difference`, or a new `CASH_BALANCE_DIFFERENCE` break | Ticket, same day | See "Cash difference". |
| Undeposited settlement or uncleared payout | HIGH review items `deposit_not_reconciled` (batch closed more than `deposit-overdue-threshold`, 3 days, without a matched deposit) or `payout_debit_not_reconciled` (payout `PAID` more than 3 days without a matched debit) | Ticket, same day | Check that the bank statements for those days were ingested and reconciled; then look for the line among open breaks (`DEPOSIT_AMOUNT_MISMATCH`, `DEPOSIT_SPLIT`, `UNEXPECTED_CREDIT`). |
| Old breaks | HIGH review item `reconciliation_break_overdue` (open longer than `break-age-threshold`, 7 days) | Ticket | Work the break register oldest first. |
| Ambiguous matches waiting | HIGH review item `ambiguous_match_overdue` (an `AMBIGUOUS_MATCH` break open longer than `ambiguous-break-threshold`, 2 days) | Ticket, same day | See "Ambiguous match". |
| Approvals about to expire | MEDIUM review item `approval_expiring` | Ticket | Decide the request or let it expire; an expired request must be proposed again. |
| Failed job | `increase(ledger_reconciliation_job_executions_total{status="FAILED"}[1h]) > 0` | Ticket, same day | Read the file (`GET .../inbound-files/{fileId}`) and the application log; fix the cause and call `POST .../inbound-files/{fileId}/reconcile`. A failed step rolled back whole; the retry stages and posts each line once. A job left `STARTED` by a killed process is marked `FAILED` and resumed by the same call. |

### Rejected file

1. Read the file record: `GET /v1/ledgers/{ledgerId}/inbound-files/{fileId}` gives `rejectReason`
   (for example `TRAILER_TOTAL_MISMATCH`, `STATEMENT_UNBALANCED`, `NOT_TEXT`, `CHECKSUM_MISMATCH`).
   A rejected file staged nothing and changed nothing.
2. Ask the sender for a corrected file. The same bytes are accepted once only (SHA-256): uploading
   them again returns the existing rejected record, so a corrected file is always a new file.
3. Never edit the bytes by hand to make them pass; a manual correction is not evidence.

### Timing break

A `TIMING` break means the processor reported an item on another settlement date than Ledgerline
assigned. It resolves itself (`AUTO_TIMING`) when the report for the other date matches the item.
If it stays open past the grace period, the item becomes `MISSING_IN_REPORT`: ask the processor
for the item by its key, and resolve the break `EXTERNAL_FIX` or `FALSE_POSITIVE` with a note once
explained.

### Cash difference

A `CASH_BALANCE_DIFFERENCE` break means bank cash plus the opening balance plus open line breaks
does not equal the statement's closing balance. Ledgerline never adjusts cash by itself.

1. Check for a missing statement (a gap in business dates) or a statement of another account.
2. Compare the file's lines and their classifications with the bank's line list, and list the
   bank cash account's entries (`GET /v1/accounts/{accountId}/entries`).
3. If the bank moved money Ledgerline has no record of (interest, charges without a fee rule),
   decide whether it is real; then use "Write-off".

### Ambiguous match

An `AMBIGUOUS_MATCH` break is a line whose reference led nowhere and that has more than one
possible subject, or a subject also claimed by another line
([ADR-0041](adr/0041-degraded-reference-matching.md)). No money moved.

1. List its candidates: `GET /v1/reconciliation-breaks/{breakId}/candidates` (pass, subject,
   score). Compare with the bank's line detail and the subjects' dates.
2. For a bank statement line with a candidate that is right (one batch or payout, or a
   many-to-one candidate of several whose amounts sum to the line), propose a manual match: `POST /v1/reconciliation-breaks/{breakId}/manual-match-requests` with
   `{"candidateId","reason"}` and an idempotency key. A second key with `ledger:approve` approves
   it (see "Approvals"); the approval posts bank cash once for the line, exactly as an automatic
   match would, and records each subject against the line. A subject can be matched by one line
   only; if another line matched it meanwhile, the approval fails and the request stays
   `PROPOSED`, to be rejected with a note.
3. If no candidate is right, confirm with the bank, then resolve `EXTERNAL_FIX` with a note, and
   use "Write-off" if cash must move. An ambiguous settlement report line is resolved
   `EXTERNAL_FIX` or `FALSE_POSITIVE`.

### Write-off

A write-off settles a bank statement break with a correcting entry, and needs two keys:

1. Propose it: `POST /v1/ledgers/{ledgerId}/approval-requests` with an idempotency key and
   `{"action":"WRITE_OFF","breakId":"...","reason":"...","adjustment":{"description","entries"}}`;
   the entries move bank cash in the break's currency against the appropriate expense, income or
   suspense account.
2. A second key with `ledger:approve` approves it (`POST /v1/approval-requests/{id}/approve`). In
   one transaction the adjustment is posted and the break resolved `WRITTEN_OFF` with it; the
   database rejects a write-off without its executed approval.
3. Any manual `ADJUSTMENT` posted directly is refused (`422 ADJUSTMENT_REQUIRES_APPROVAL`)
   unless it touches no protected account (bank cash, settlement clearing, payouts in transit, a
   merchant payable) and is within its ledger's adjustment threshold; propose it with action
   `ADJUSTMENT` instead.

### Adjustment thresholds

By default every manual adjustment needs an approval. A ledger may exempt small adjustments of
unprotected accounts per currency. Only the database owner role can record a threshold; the
application cannot, and recorded thresholds are never changed or deleted. A new row takes effect
from its `effective_from` (default now) and supersedes earlier rows:

```sql
-- connected as ledgerline_owner
INSERT INTO ledger.adjustment_thresholds (ledger_id, currency, adjustment_threshold_minor, reason)
VALUES ('<ledger id>', 'USD', 500, 'small suspense clean-ups up to 5.00');
```

To withdraw an exemption, insert a threshold of 0. `set_by` records the database user.

### Approvals

Proposals wait in `PROPOSED` until a second key decides them
([ADR-0042](adr/0042-maker-checker-approvals.md)):
`GET /v1/ledgers/{ledgerId}/approval-requests?status=PROPOSED` lists them (scope `ledger:admin`
or `ledger:approve`). Approving re-checks everything; if the effect is no longer possible (for
example the subject was matched meanwhile) the approval fails and the request stays `PROPOSED`,
to be rejected with a note.

| Setting | Default | Meaning |
|---|---|---|
| `ledgerline.approvals.time-to-live` | `PT72H` | A request not decided by then expires |
| `ledgerline.approvals.expiry-warning` | `PT12H` | A `PROPOSED` request this close to its expiry is a MEDIUM review item (`approval_expiring`) |
| `ledgerline.approvals.expiry.enabled`, `.interval`, `.batch-size`, `.max-batches-per-run` | `true`, `PT1M`, `100`, `20` | The job moving overdue requests to `EXPIRED` |

`ledger_approvals_total{action,outcome}` counts proposals, approvals, rejections and expiries.
Approval keys are API keys: issue `ledger:approve` only to keys held by people who never hold the
requesting key for the same ledger.

### Matching settings

| Setting | Default | Meaning |
|---|---|---|
| `ledgerline.reconciliation.matching.window-business-days` | `2` | How far, in weekdays, a line's date may be from a subject's |
| `ledgerline.reconciliation.matching.max-subjects` | `3` | Most subjects one many-to-one candidate combines (1 disables many-to-one) |
| `ledgerline.reconciliation.matching.pool-limit` | `12` | Most subjects, nearest in date, a many-to-one search considers |
| `ledgerline.reconciliation.matching.max-candidates` | `10` | Most candidates stored with an ambiguous break |
| `ledgerline.reconciliation.ambiguous-break-threshold` | `2d` | An `AMBIGUOUS_MATCH` break open longer is a HIGH review item (`ambiguous_match_overdue`) |

Changing matching logic changes `RuleSet.VERSION`; rows keep the version that produced them.

## Verification scheduling

The scheduled verifier runs every `ledgerline.verification.schedule.interval` (default 5 minutes)
and verifies at most `max-ledgers-per-tick` ledgers (default 50) per tick, least recently verified
first, never-verified ledgers before all others. With N ledgers, every ledger is verified at least
once every ceil(N / max-ledgers-per-tick) ticks; raise the setting or shorten the interval when
that is too long.

## Failure recovery

What happens, and what to check, when a component fails. Each case below was exercised against the
Compose topology by the fault-injection suite (see TESTING_STRATEGY, "Fault injection and
recovery"); the recovery times quoted there are from one local host and are not service levels.

### Application process killed

Nothing needs to be repaired by hand. On restart:

- Payments with a processor request in flight (attempt `PENDING`) are found by crash recovery and
  resolved by inquiry or same-key resend to the same processor; clients that retry with their
  idempotency key receive the resolved outcome. A processor callback may resolve the operation
  first; the verifier counts an applied callback as confirmation.
- Unpublished outbox rows are published by whichever instance holds relay leadership; rows a dead
  relay had sent but not marked are sent again (consumers deduplicate by event id).
- Webhook deliveries whose lease expired are claimed again; a receiver can get a delivery twice and
  must deduplicate by event id.
- A settlement, payout or inbound file job that was running shows `STARTED` until the next launch
  or restart of the same batch, date or file, which marks it `FAILED` and resumes it (see "Failed
  settlement job" step 5).
- An approval whose execution was cut off stays `PROPOSED`; approving again with the same
  idempotency key executes it once.

Check afterwards: `ledger_invariant_violations` stays 0, the outbox backlog drains, and no payment
stays in flight past the escalation threshold.

### Database unavailable or restarted

The application keeps running. Requests wait for a connection up to the pool timeout and then fail
with 500 `INTERNAL_ERROR` (503 `TRANSIENT_FAILURE` only when lock timeouts exhaust the posting
retries); clients retry with the same idempotency key, which is safe because nothing committed. In the fault scenarios most requests
blocked until PostgreSQL returned and then succeeded. After a restart, in-flight payments are
resolved as above (an attempt interrupted by the lost connection becomes `UNKNOWN` and is resolved
by inquiry or callback). Check `pg_stat_archiver.failed_count` after any restart of the primary
(see "Disaster recovery").

### Processor unreachable, slow or not answering

Requests that were not sent fail definitely (`NOT_SENT`); requests that may have reached the
processor become `UNKNOWN` and are resolved later by inquiry, same-key resend or callback, never by
sending to another processor. While the circuit breaker is open, new payments route to the next
processor by priority, or answer 503 `NO_PROCESSOR_AVAILABLE` when none is left. Watch
`ledger_review_items{severity="MEDIUM"}` and `{severity="HIGH"}` for payments that stay in flight.

### Broker, Schema Registry or webhook receiver unavailable

See "Broker outage", "Relay failover" and "Receiver outage". Domain transactions keep committing;
events wait in the outbox and are published in order once the broker and registry are reachable.

### Job stuck as running

See "Failed settlement job" (settlement), "Failed payout job" (payouts) and the failed-job alert
under "Reconciliation alerts". A job execution never needs to be edited in the `batch` schema.

## Disaster recovery

PostgreSQL is restored from a base backup plus archived WAL (ADR-0045). Everything else (Kafka
topics, the merchant activity projection, webhook receivers, processors) is either rebuilt from the
restored database or reconciled against it, never the other way round.

### Backups and archiving

- Run the primary with `archive_mode=on`, `archive_library=basic_archive`,
  `basic_archive.archive_directory=<archive>` and an `archive_timeout` equal to the data loss you
  accept when the primary is lost. The fault-injection topology uses 10 s
  (`docker/chaos/compose.chaos.yaml`).
- Take base backups online, as the database superuser:
  `pg_basebackup -D <backup-dir> -Ft -z -X stream -c fast`. Each one holds `base.tar.gz`,
  `pg_wal.tar.gz` and `backup_manifest`.
- Alert when `pg_stat_archiver.failed_count` increases or `last_archived_time` is older than a few
  multiples of `archive_timeout`. Archiving stops, without stopping the database, when the archive
  directory already holds a different file of the same name, for example an archive left from an
  earlier cluster; give every cluster its own archive directory.

### Restore to an instant

1. Stop writes to the damaged database (stop the application instances) and pick the target
   instant T, in UTC.
2. On a fresh server with the same PostgreSQL major version: unpack `base.tar.gz` into the data
   directory and `pg_wal.tar.gz` into its `pg_wal`; append to `postgresql.auto.conf`
   `restore_command = 'cp <archive>/%f %p'`, `recovery_target_time = '<T>'` and
   `recovery_target_action = 'promote'`; create `recovery.signal`; start with
   `archive_mode=off` until the restored server has its own archive.
3. Wait until `SELECT pg_is_in_recovery()` returns `f`.
4. Start one application instance against it with the relay, the consumers, the webhook dispatcher
   and every scheduled job disabled (`ledgerline.events.relay.enabled`,
   `ledgerline.events.consumers.enabled`, `ledgerline.webhooks.dispatcher.enabled`,
   `ledgerline.payments.jobs.enabled`, the expiry, verification and scheduler flags all `false`).
   Run `POST /v1/ledgers/{id}/verification-runs` and a `VERIFY` balance rebuild for every ledger;
   both must be clean.
5. Settle the downstream divergence below before enabling the relay, consumers and jobs again.

To recover as much as possible after losing the primary, leave out `recovery_target_time`: every
archived segment is replayed. Writes in the last, unarchived segment are lost.

### Downstream divergence after a restore

A restore to T returns PostgreSQL to T; it does not return anything that left PostgreSQL after T.

- **Kafka.** Topics still hold events published after T, and the consumer groups' committed
  offsets are past them. After the restore the relay publishes new events whose aggregate versions
  may repeat versions already in the topic from the lost history. Before enabling consumers, decide
  per consumer: reset its group offset to the first offset after T (the restored database's latest
  published event per partition marks it), or rebuild its read model from the database.
- **Merchant activity projection.** It lives in the same database and is restored consistently
  with the ledger; `GET /v1/admin/projections/merchant-activity/health` reports it healthy. A
  projection rebuilt from the topic afterwards would replay events from after T and diverge; the
  health check reports such rows as mismatches (`version`, `status`, amounts). Rebuild only after
  the topic offsets are settled, or from events up to T.
- **Webhooks.** Deliveries received by merchants after T cannot be recalled. Their delivery rows are
  gone from the restored database, so the same business facts, if they happen again, get new event
  ids. Tell affected merchants which event ids after T to disregard; the receiver log or the
  pre-restore database lists them.
- **Processors.** Operations a processor applied after T (captures, refunds, voids) are unknown to
  the restored ledger. Recover them from the processor's settlement reports and the bank statement
  through reconciliation: they appear as unexpected report lines or unmatched statement lines and
  are resolved with approved adjustments, never by replaying requests from memory.

### Recovery observations

From the drill (`PointInTimeRestoreDrillTest`), three runs on one local Docker Desktop host on
2026-12-27 and 2026-12-28; not a service level:

| Measure | Run 1 | Run 2 | Run 3 |
|---|---|---|---|
| Base backup of a small database (5 MB compressed) | 3 s | 2 s | 2 s |
| Restore to T: fresh server started to promoted | 5.5 s | 6.0 s | 4.3 s |
| Restore to T: restore start to application healthy and verifier and balance rebuild clean (RTO) | 37.0 s | 32.3 s | 21.8 s |
| State at T against the restored state (transactions, entries, outbox rows, payments, refunds) | identical | identical | identical |
| Facts after T outside the restored database: Kafka events, received webhook deliveries, processor captures | 240, 85, 25 | 240, 85, 25 | 240, 85, 25 |
| Primary killed during writes, full replay: acknowledged postings lost | 31 of 649 | 247 of 775 | 74 of 1,330 |
| Primary killed during writes: newest recovered commit before the kill (RPO) | 0.8 s | 5.3 s | 1.2 s |
| Full replay: fresh server started to promoted | 4.2 s | 4.8 s | 2.4 s |

When the primary is lost together with its own WAL, everything after the last archived segment is
lost. The RPO therefore depends on where the loss falls in the `archive_timeout` window (10 s
here), which is why it varied between 0.8 s and 5.3 s. Lowering `archive_timeout` bounds the loss
more tightly at the cost of more, mostly empty, segments. Streaming WAL continuously
(`pg_receivewal` or a standby) shrinks the window to the streaming lag, and synchronous replication
removes it.
