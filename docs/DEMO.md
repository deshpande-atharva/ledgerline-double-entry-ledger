# Failure demo

One command brings up the full topology in Docker, drives a mixed payments workload, injects three
faults, closes the trade day through settlement, payouts and reconciliation, and then runs the
correctness oracle. It is the short, narrated form of the fault-injection suite described in
[TESTING_STRATEGY.md](TESTING_STRATEGY.md#fault-injection-and-recovery).

## Running it

Requirements: Docker with Compose v2, at least 6 GiB of memory and 4 CPUs available to Docker
(checked before anything starts), and a JDK of version 17 or later to launch the Gradle wrapper.
The same command works on Linux, macOS and Windows; nothing outside Docker and the wrapper is
needed.

```sh
./gradlew --max-workers=1 :ledger-service:chaosDemo          # Linux, macOS, Git Bash
gradlew.bat --max-workers=1 :ledger-service:chaosDemo        # Windows cmd or PowerShell
./gradlew --max-workers=1 :ledger-service:chaosDemo --args=--keep   # leave the topology running
```

The first run builds the ledger service and simulator images, which takes a few extra minutes.
Without `--keep` the demo removes its containers and volumes at the end, whether it passed or
not. With `--keep` the ledger service stays on `http://localhost:58080`; remove everything with
`docker compose -p ledgerline-chaos down -v`.
The exit code is 0 only if the oracle passed. Reports are written to
`ledger-service/build/chaos-reports/`.

## What it does

1. Starts PostgreSQL, Kafka, Schema Registry, Toxiproxy, two processor simulators (SIM-A and
   SIM-B), a webhook receiver and the ledger service. Every call from the ledger service to
   PostgreSQL, Kafka, the registry, the processors and the webhook receiver passes through
   Toxiproxy.
2. Creates a ledger with two processors in priority order, a merchant and a webhook endpoint,
   and runs 40 warm-up operations: postings, card and wallet payments, captures, cancellations,
   refunds, FX conversions and holds.
3. **Fault 1, processor black hole.** SIM-A receives requests but its responses never arrive,
   for 20 s, while the workload continues. Requests time out, the attempts become UNKNOWN, the
   circuit breaker opens and new payments are routed to SIM-B. After the fault the resolver
   settles every UNKNOWN attempt by inquiry or same-key resend. It never sends the same
   operation to the other processor.
4. **Fault 2, crash between the processor call and recording its outcome.** Processor responses
   are delayed by 2 s, and the processors' callbacks by 8 s. Callbacks do not pass through
   Toxiproxy, so without that delay they would record the outcome first. Payments are started
   until the processors have applied at least three requests whose outcome the ledger has not
   yet recorded. Then the ledger service is killed with SIGKILL and restarted. Crash recovery marks the interrupted attempts
   UNKNOWN, and the resolver asks the processor what happened. The client retries each request
   with its original idempotency key.
5. **Fault 3, broker crash.** The Kafka broker is killed with SIGKILL under traffic and
   restarted after 10 s. Postings and payments keep committing, because Kafka never feeds
   balances. Their events wait in the outbox and are published once the broker is back.
6. Re-sends every operation that is still without a definite answer, using its original key.
7. Closes the trade day. It runs settlement for both processors, ingests the simulators'
   settlement reports and reconciles them, and runs payout assembly and the payout file. It
   then ingests the bank's payout status file and a bank statement.
8. Runs the correctness oracle: it waits for quiescence, then cross-checks the ledger, both
   processors, Kafka, the projection and the webhook receiver.

## Output of one run

This is the output of one local run on 2026-12-28 (UTC), on a Windows 11 host with Docker
Desktop (11.7 GiB memory, 8 CPUs available to Docker). It is lightly trimmed: the Gradle task
lines, the schema-registration lines and the harness log lines (`[chaos ...]`) are omitted. Counts and timings vary from run to run.
The workload is seeded, but thread scheduling and fault timing are not deterministic. The
timings are observations from one machine, not benchmarks.

```text
[demo 02:07:59] Checking Docker resources
[demo 02:08:03] Starting the topology: PostgreSQL, Kafka, Schema Registry, Toxiproxy, two processor simulators, a webhook receiver and the ledger service (the first run builds the images)
[demo 02:10:02] Ledger 3b2848e5-18e9-451c-9740-90888b6ef410 created with two processors, a merchant and a webhook endpoint
[demo 02:10:02] Warm-up: 40 mixed operations (postings, card and wallet payments, refunds, FX, holds)
[demo 02:10:09] Fault 1: processor SIM-A stops answering (requests arrive, responses never return), 20 s
[demo 02:10:30] 167 operations ran during the fault; SIM-A answers again
[demo 02:10:30] Waiting 12 s for the processor circuit breakers to let calls through again
[demo 02:10:42] Fault 2: SIGKILL of the ledger service between processor call and recording the result
[demo 02:10:46] 3 processor requests applied by the processor and not yet recorded by the ledger (8 payments started); killing now
[demo 02:11:19] Ledger service restarted and healthy after 30606 ms
[demo 02:11:19] Fault 3: SIGKILL of the Kafka broker under traffic, restarted after 10 s
[demo 02:12:12] 65 operations committed while the broker was down; 217 events waiting in the outbox; broker healthy after 35288 ms
[demo 02:12:12] Re-sending every operation still without a definite answer, with its original key
[demo 02:12:12] Operations still unresolved: 0
[demo 02:12:12] Closing the trade day, then settlement, reports, payouts and bank files
[demo 02:14:11] Settlement date 2026-12-28, settlement jobs (HTTP status) {SIM-A=201, SIM-B=201}, notes [payout assembly 2026-12-28 -> 201 COMPLETED, payout file -> 201 COMPLETED]
[demo 02:14:11] Correctness oracle: waits for quiescence, then cross-checks ledger, processors, Kafka, projection and webhooks
[demo 02:14:17] Summary
    faults injected: 3 [Fault 1, Fault 2, Fault 3]
    client operations: {FUNDING={201=1}, FX={201=28}, HOLD={201=40}, HOLD_CAPTURE={200=29}, HOLD_RELEASE={200=11}, PAYMENT_CANCEL={201=2}, PAYMENT_CAPTURE={201=28}, PAYMENT_CARD_AUTOMATIC={201=77, 202=1}, PAYMENT_CARD_MANUAL={201=35}, PAYMENT_WALLET={201=27}, POSTING={201=30}, REFUND={201=42}}
    operations retried by the client: 3
    operations left unresolved: 0
    payments by status: [{status=AUTHORIZED, n=3}, {status=CANCELED, n=2}, {status=CAPTURED, n=91}, {status=FAILED, n=19}, {status=PARTIALLY_REFUNDED, n=25}]
    refunds by status: [{status=FAILED, n=17}, {status=SUCCEEDED, n=25}]
    settlement batches: [{status=CLOSED, n=2, items=114}]
    inbound files: [{kind=BANK_STATEMENT, status=RECONCILED, n=1}, {kind=PAYOUT_STATUS, status=RECONCILED, n=1}, {kind=SETTLEMENT_REPORT, status=RECONCILED, n=2}]
    settlement report lines: [{classification=MATCHED, n=114}]
    reconciliation breaks: [{kind=CASH_BALANCE_DIFFERENCE, status=OPEN, n=1}]
    PASS quiesced: quiet after 0 s
    PASS client operations definite: every operation has a definite outcome
    PASS verifier: zero violations: 1 ledgers PASSED
    PASS balance rebuild VERIFY: zero drift: no differences
    PASS trial balance zero per currency: posted and pending entries net to zero in every currency
    PASS no duplicate ledger effect: one effect per operation and per idempotency key
    PASS processors agree with the ledger: 94 authorizations, 89 captures, 25 refunds match
    PASS outbox: every event published and in Kafka: 994 events, 0 published more than once (allowed)
    PASS consumers applied each event once: duplicate projection rows 0, inbox rows without an outbox event 0, dead-lettered 0
    PASS projection health: healthy
    PASS webhooks: one delivery per endpoint and event, every success received: 294 succeeded deliveries all received; 0 received more than once (at-least-once)
    PASS no batch job left running: none
[demo 02:14:17] Oracle PASSED: duplicate effects 0, verifier violations 0, balance drift 0. Reports in D:\Ledgerline\ledger-service\build\chaos-reports
[demo 02:14:17] Removing the topology and its volumes
```

## Reading the summary

- **`202` for an automatic card payment.** This is a payment whose processor call was in flight
  when the service was killed. The client's connection broke, so it retried with the
  same idempotency key. The replay returned the payment's current state, which was still being
  resolved, as `202 Accepted`. The oracle then waits until no payment is in flight and checks
  each payment's final state against the processor.
- **`FAILED` payments and refunds.** These are definite failures, for example a call that no
  processor admitted while circuit breakers were open after fault 1. The summary does not break
  them down by cause. The oracle checks each of them against the processors' records: the
  processor must not still hold an authorization for it, and its captured and refunded amounts
  must equal the ledger's.
- **`0 published more than once`.** The relay publishes at least once. A kill or broker crash
  between the send and marking the row published causes a resend. In this run none happened.
  Another run of the same demo reported 5. Consumers deduplicate by event id, and the next line
  shows that no projection row was applied twice.
- **One `CASH_BALANCE_DIFFERENCE` break.** This break is expected. The simulated bank statement
  opens at zero and carries only SIM-A's settlement deposit. The ledger's bank cash account,
  however, also holds the funding transfer made at the start of the run. The difference is
  reported as a break for an operator, and no adjustment is posted automatically.
- **Payout dates.** The payout file step requires a payout date no later than the current UTC
  date. If the computed settlement date falls after today, for example when the demo runs on a
  weekend, that step answers 422 and the summary shows it in the notes. The rest of the cycle
  and the oracle are unaffected.

## What the oracle checks

The checks are defined in [TESTING_STRATEGY.md](TESTING_STRATEGY.md#fault-injection-and-recovery)
and recorded in [ADR-0043](adr/0043-fault-injection-and-correctness-oracle.md). In short: every
client operation has a definite outcome, the verifier and balance rebuild find nothing, the
trial balance is zero, no operation took effect twice, the processors' records agree with the
ledger, and every outbox event reached Kafka. The checks also cover consumers, the projection,
webhook deliveries and batch jobs: consumers applied each event once, the projection is healthy,
every successful webhook delivery reached the receiver, and no batch job was left running.
