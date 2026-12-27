# ADR-0031: Settlement jobs on Spring Batch with database-enforced idempotency

- Status: Accepted
- Date: 2026-12-25

## Context

Settlement groups a processor's captured and refunded card items into one batch per settlement
date, prices each item with the processor's fee schedule and posts one settlement transaction when
the batch closes. A run can cover many items, can crash part way, can be launched twice (by the
scheduler and by an operator, or by two application instances) and can be launched again days
later as a catch-up. Every one of those must leave each item in exactly one batch and post each
batch exactly once.

Options considered:

1. **Hand-rolled loop with `@Scheduled`.** Small, but restart bookkeeping, step status, read and
   write counts and an operator view of what ran would all be custom code.
2. **Spring Batch with a JDBC job repository.** Chunked steps with a transaction per chunk,
   restart from the failed step, reader state kept in the step's execution context, and execution
   history in tables. Spring Boot 4.1.4 manages Spring Batch 6.0.7 through
   `spring-boot-starter-batch-jdbc`.
3. **A workflow engine or message-driven pipeline.** Not justified for one two-step job.

## Decision

Spring Batch 6.0.7 with the JDBC job repository on PostgreSQL 18.

- **Job.** `settlementAssignmentJob` = `assignItemsStep` (chunked: reader, pricer, writer; one
  database transaction per chunk, default 200 items) then `closeBatchStep` (a tasklet in one
  transaction). Identifying parameters are integration code, ledger, currency and settlement date,
  so one job instance exists per batch; the launching principal is a non-identifying parameter.
- **Reader.** Keyset pages on (recorded time, source transaction id) over captures and successful
  refunds of the processor recorded before the run's `settledBefore` instant and not yet in any
  batch. The last key is kept in the step's execution context, so a restart continues after it;
  items assigned meanwhile are excluded by the query itself.
- **Pricer.** Recomputes each item's settlement date with the pure calendar function, filters out
  anything that settles later, computes the processor fee and marks items whose own settlement date
  is earlier than the batch's as late.
- **Writer.** In the chunk's transaction, creates the batch `OPEN` if absent and inserts the items
  with `ON CONFLICT (source_transaction_id) DO NOTHING`. If the batch is no longer `OPEN`, nothing
  is inserted and the items settle, marked late, in a later batch.
- **Close.** Locks the batch row `FOR UPDATE`, moves it `OPEN -> CLOSING`, totals its items,
  posts the `SETTLEMENT` transaction through the ledger's posting engine, marks it `CLOSED` and
  writes `SettlementBatchClosed` to the outbox, all in one transaction. A batch already `CLOSED`
  (or absent) is left as it is.
- **Idempotency does not rest on Spring Batch.** The job repository decides what to resume, but
  correctness holds without it: the unique `settlement_items.source_transaction_id` admits each
  item to one batch; triggers admit items only into `OPEN` batches, reject any change to a closed
  batch and reject a commit that leaves a batch `CLOSING` (`LL141` to `LL143`); the batch close is
  serialized by the row lock and re-checks the status under it.
- **Concurrent launches.** A launch takes a session advisory lock keyed by the batch on a
  dedicated connection, outside any transaction, for the whole run; a second launch is rejected at
  once with `SETTLEMENT_JOB_RUNNING`. Spring Batch's own check (an execution already running) is the
  second line.
- **Restart semantics.** A completed instance is a no-op and the launch returns it with
  `alreadyComplete`; a failed instance resumes at the failed step. A failed execution whose step
  finished can no longer be restarted (`NOT_RESTARTABLE`).
- **Abandoned executions** (amendment, 2026-12-27). A process killed during a run leaves its
  execution and step `STARTED` in the job repository, and Spring Batch then refuses every new start
  of that instance as already running. Fault injection showed a settlement batch blocked this way
  for good. The advisory lock settles it: every run holds the lock until it ends, and PostgreSQL
  releases a session lock when the dead process's session ends. So after a launch takes the lock,
  any execution of the instance still marked running was abandoned; the launch marks it `FAILED`
  with `JobOperator.recover` and starts again from the failed step. The payout and inbound file jobs
  do the same under their own locks, and a restart by execution id goes through the same path
  instead of refusing a running execution.
- **Schema and privileges.** Spring Batch's tables are created by Flyway migration `V26` in schema
  `batch`, from the PostgreSQL DDL shipped with Spring Batch 6.0.7, with
  `spring.batch.jdbc.initialize-schema: never` and `table-prefix: batch.BATCH_`. The runtime role
  gets exactly what the job repository uses:
  - `SELECT, INSERT` on `BATCH_JOB_INSTANCE` and `BATCH_JOB_EXECUTION_PARAMS`;
  - `SELECT, INSERT, UPDATE` on `BATCH_JOB_EXECUTION`, `BATCH_STEP_EXECUTION`,
    `BATCH_JOB_EXECUTION_CONTEXT` and `BATCH_STEP_EXECUTION_CONTEXT`;
  - `USAGE` on the three sequences.
  No `DELETE`: job history is retained. `LedgerPrivilegesIT` asserts the exact set.
- **Scheduling.** When `ledgerline.settlement.scheduler.enabled`, a fixed-delay task launches every
  due settlement date (the cutoff of its last trade day plus a grace period, default 10 minutes, has
  passed) for every processor with terms, plus the business days before it within a catch-up window
  (default 7). Completed dates are no-ops.
- **Synchronous runs.** Jobs run in the calling thread (the scheduler's or the HTTP request's).

## Consequences

- Restart, step status and counts come from a maintained framework and are visible through
  `GET /v1/settlement-jobs/{executionId}`.
- The settlement module depends on Spring Batch classes in its application layer only; ArchUnit
  keeps the domain free of them.
- The runtime role's privileges grow by the `batch` schema; they are listed and tested.
- A large batch holds an HTTP request open when launched through the API; acceptable for now and
  recorded in KNOWN_LIMITATIONS.
- The reader queries `payment_intents` and `payment_refunds` directly. This crosses the module
  rule that a module reads only its own tables; an anti-join against `settlement_items` in the same
  query is what lets the keyset reader skip settled items without paging through them. Recorded in
  KNOWN_LIMITATIONS with the alternative (a payments-owned query interface returning settleable
  items with an exclusion set).

## Revisit when

- Batches grow beyond what one request or one scheduler thread should hold: run jobs on a task
  executor and return the execution id at once.
- Job history volume needs pruning: add a retention job with its own justified `DELETE` grant.
- Spring Batch's schema changes in a later version: add a migration, never edit `V26`.
