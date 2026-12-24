# ADR-0022: Processor callbacks through a durable inbox

- Status: Accepted
- Date: 2026-12-24

## Context

Processors report operation outcomes asynchronously as well as in their answers: a callback names
the operation, the idempotency key the request was sent with, and its outcome. Callbacks arrive
late, more than once, out of order across the operations of one payment, and occasionally with an
outcome that contradicts what was recorded. The payment protocol
([ADR-0018](0018-payment-execution-protocol.md)) already has one way to learn an outcome after
the fact, the status inquiry; callbacks must not become a second way with different rules.

## Options

1. **Apply callbacks directly** in the request handler and answer with whatever happened. A crash
   or a database error after answering loses the callback; a retry by the processor may apply it
   twice.
2. **Queue callbacks in memory** and apply them asynchronously. Fast to answer, but a process
   restart loses acknowledged callbacks.
3. **Durable inbox, applied as evidence.** Store each verified delivery before answering, apply it
   in the same transaction through the inquiry's outcome logic, and retry stored callbacks whose
   processing failed.

## Decision

Option 3.

- **Authentication.** `POST /v1/processor-callbacks/{integrationCode}` takes no API key. The
  path names a processor integration: an external processor endpoint shared by all ledgers,
  whose code is unique across the database. The body is signed: `Processor-Signature` is the hex
  HMAC-SHA256 of `Processor-Timestamp + "." + body` under the secret the integration refers to,
  compared in constant time. The timestamp (epoch seconds) must be within
  `ledgerline.payments.callbacks.allowed-skew` (default 5 minutes) of the server's time, which
  bounds replay of a captured delivery. The integration stores only the name of its secret
  (`callback_secret_ref`, by default its code); the secret comes from configuration or the
  environment (`ledgerline.payments.callbacks.secrets[<ref>]`), is never committed, never stored
  in the database and never logged; moving secrets to a secret store is planned with the cloud
  deployment. An unknown integration, or one whose secret is not configured, fails like a bad
  signature (401), so codes cannot be probed. A stored callback belongs to its integration, and
  the request it names is looked up only among that integration's processors. Bodies are limited to 16 KiB and read strictly (known fields only, typed). Nothing is
  stored for a refused delivery.
- **Durability before acknowledgement.** A verified delivery is inserted into
  `processor_callbacks` and processed in one transaction that commits before the 2xx answer. The
  first delivery of an event is the effective row (unique per processor code and event id, under
  concurrent deliveries too); a repeated delivery is stored as `DUPLICATE` with no effect and
  answered 200. Processing runs under a savepoint: if it fails, the callback stays `PENDING` with a
  retry time, the processor is still answered 200, and `PaymentJobs.retryCallbacks` processes it
  again. An acknowledged callback is never lost.
- **A callback is evidence, never an order.** It is matched to the request sent under its key and
  operation to a processor with that code. It resolves the operation only while the operation is
  in flight or unknown and the key is the one last sent for it, through the same transition logic
  as a processor answer or inquiry; pending requests about it are completed with the callback's
  outcome, so their late answers are ignored. Otherwise it is compared with the definite outcome on
  record, by effect (succeeded against declined or failed): agreement is `NO_OP`; disagreement is
  `CONFLICT`, kept with a WARN log, a metric and a verifier warning for review, and never applied.
  A success reported for an operation given up without a definite outcome (an authorization failed
  for no record) is a conflict too. A success for a different amount than was sent is a conflict
  even while the operation is still awaited. A callback that matches no request is `UNMATCHED` and
  retried until `unmatched-window` (default 1 hour) has passed, then left for review.
- **Monotonic.** Because a callback only resolves the operation it names while that operation is
  awaited, a late callback for an earlier operation never moves a payment backwards; the payment
  state triggers would reject such a move anyway.
- **Races.** A callback and the request's own transaction B both lock the payment row; whichever
  comes second finds the attempt completed and compares outcomes. Lock order: inbox row, payment
  row, then the ledger's locks.
- **Refunds** follow the same rules against the refund's own status. Fences send no callback.

## Consequences

- An unknown outcome is usually resolved within the callback delay instead of after the
  resolver's backoff; the resolver remains the fallback when callbacks are lost or disabled.
- The inbox keeps every delivery, including duplicates and refusals of nothing (refused
  deliveries are not stored). Retention is not yet bounded.
- A processor that does not sign, or sends outcomes for keys it never received, produces only
  401s or unmatched rows; neither changes a payment.
- The database enforces the inbox lifecycle (SQLSTATE LL112): rows are received `PENDING` or
  `DUPLICATE`, the delivery columns are immutable, matches are written once, `PENDING` settles once
  (`UNMATCHED` may still be matched later), settled rows are frozen, and nothing is deleted or
  truncated.

## Revisit triggers

- Inbox volume large enough to need partitioning or a retention policy.
- A processor that signs differently (for example with asymmetric keys) or rotates secrets: the
  configuration then needs more than one active secret per processor.
- Events from the outbox (planned) consuming the same evidence: the inbox may then feed it.
