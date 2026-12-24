# ADR-0018: Payment execution protocol and uncertain outcomes

- Status: Accepted
- Date: 2026-12-23

## Context

A card payment is authorized, captured or canceled by an external processor over HTTP. The
processor may act and then fail to answer: the response times out, the connection drops after the
request was sent, a 5xx arrives after processing, or the answer is malformed. The service may also
crash between receiving an answer and recording it. Money must still move in the ledger exactly
once, and only for operations the processor actually applied.

Two shortcuts are wrong. Holding a database transaction open across the HTTP call keeps row locks
for the length of a remote call and still loses the answer if the process dies before commit.
Treating every failure as "not applied" double-charges when the processor did act; treating every
failure as "applied" posts money for operations that never happened.

## Options

1. **One transaction around the HTTP call.** Simple, but holds the payment and balance locks for
   the duration of a remote call and loses the answer on a crash.
2. **Optimistic call, then record.** Call first, write afterwards. A crash after the call leaves no
   trace that a request was sent, so nothing knows to resolve it.
3. **Two transactions with a durable attempt record.** Record the intent to call before calling,
   call outside any transaction, record the classified outcome in a second transaction.

## Decision

Option 3. For every processor operation:

1. **Transaction A.** Lock the payment row (`FOR UPDATE`), validate the transition, move it to the
   operation's in-flight state (`AUTHORIZING`, `CAPTURING`, `CANCELING`), insert a `PENDING`
   attempt carrying a deterministic processor idempotency key, append a timeline event, commit.
   The in-flight state is a mutex: a conflicting request gets 409 `PAYMENT_OPERATION_IN_PROGRESS`.
2. **The call**, outside any transaction, with explicit connect and read timeouts, through a
   circuit breaker per processor. Status inquiries pass through a second breaker of their own (see
   below), so failing operations do not stop resolution and failing inquiries do not stop new
   payments.
3. **Classification.** `SUCCEEDED` and `DECLINED` are definite. `FAILED_NOT_SENT` means the
   request provably never reached the processor (connection refused, connect timeout, open
   circuit). `FAILED_DEFINITE` is a 4xx other than 408: rejected without effect. Everything else
   (read timeout, connection lost after sending, 408, 5xx, malformed or unexpected answers) is
   `UNKNOWN`, because the processor may have acted.
4. **Transaction B.** Lock the payment, complete the attempt once, move the payment to the outcome's
   state and, for a confirmed capture, post the `PAYMENT_CAPTURE` transaction in the same database
   transaction as the status change. A late answer for an attempt that is no longer `PENDING` is
   ignored.

Ledger money moves only on confirmed outcomes: a card authorization moves none; a card capture
posts gross to the processor receivable, net to the merchant payable and the fee to fee revenue; a
wallet authorization is a ledger hold and its capture is a hold capture plus a fee posting, both
inside one database transaction because no external party is involved.

**Processor keys.** The key is `pay_<payment>_<operation>_<generation>`. Every retry and inquiry
of one operation reuses it, so the processor deduplicates. The generation advances only after the
processor recorded a definite rejection under the previous key, which it would otherwise replay.

**Refunds.** A card refund runs the same protocol with the refund as its subject: Transaction A
locks the payment, checks the amount against the captured amount less every refund that has not
failed, records the refund `PROCESSING` and a `PENDING` `REFUND` attempt; Transaction B records the
answer and, only on a confirmed refund, posts the `REFUND` transaction and moves the payment to the
status its refunded total implies. A refund's processor key is
`pay_<payment>_refund_<refund>_1`: each refund is a new record with its own key, reused by every
resend and inquiry of that refund. An unknown refund keeps its amount reserved and is resolved,
re-sent after the settle window or recovered after a crash exactly as a capture is. Refunds of one
payment may be in flight together; each has its own pending request, and the payment lock orders
their checks. A wallet refund needs no processor and completes in Transaction A.

**Resolving unknown outcomes.** A resolver leases due unknown payments (`FOR UPDATE SKIP LOCKED`
on the payment rows, moving `next_resolution_at` forward) and asks the payment's own processor
for the recorded result under the original key. The answer is applied by the same Transaction B
logic. If the processor has no record:

- within the settle window after sending, wait: the request may still be in transit;
- after it, an authorization becomes `FAILED` (`PROCESSOR_NO_RECORD`), so a customer who has gone
  is never authorized late, and is fenced: a cancel under the same key to the same processor
  makes sure a copy still in transit is never applied ([ADR-0021](0021-authorization-fencing.md));
  a capture or cancel is re-sent under the same key, which the processor applies at most once.

An inconclusive inquiry schedules another. The wait before each new inquiry is the configured
retry delay doubled per inquiry already made, capped at `resolver.max-delay` (default 5 minutes),
and drawn at random from the upper half of that range, so payments left unknown by one outage do
not all return to a recovering processor at the same moment. The resolver leases at most one batch
(`jobs.batch-size`) per run. A client replaying the request triggers the same resolution.
Resolution never contacts another processor.

**Inquiry circuit breaker.** Each processor has two breakers: one for authorizations, captures and
cancels (`circuit-breaker.*`), and one used only for status inquiries (`inquiry-circuit-breaker.*`,
with its own thresholds and a longer default open period). An open operation breaker stops new
payments being routed to the processor but no longer blocks inquiries, so unknown outcomes keep
resolving while the processor is failing operations. While the inquiry breaker is open, the
resolver defers the payment to its next backoff time without recording an attempt; it never turns
to another processor. Once the breaker half-opens, the trial inquiries resolve as usual.

**Crash recovery.** A `PENDING` attempt older than connect timeout + read timeout + a margin
belongs to a request whose process is presumed gone. Recovery completes it as `UNKNOWN`
(`INTERRUPTED`), moves its payment to the matching unknown state with the system principal, and
leaves it to the resolver. Rows locked by a live request are skipped.

**Routing.** A new card payment goes to the highest-priority enabled processor whose circuit is
not open; with none available it is recorded `FAILED` (`NO_PROCESSOR_AVAILABLE`) and answered 503.
Once an attempt exists the processor never changes: the row trigger makes `processor_id`
write-once and a composite foreign key ties every attempt to the payment's processor.

**Database checks.** The row trigger allows only the documented transitions per method and keeps
identity and recorded outcomes write-once. Deferred checks require a captured card payment to
have exactly the matching posted `PAYMENT_CAPTURE` transaction, a wallet payment to agree with
its hold, and every payment transaction to be recorded by a captured payment.

**Processor contract assumption.** The client sends an operation again only when the processor
reported no record of it under its key after the settle window; in every other uncertain case it
asks rather than re-sends. That re-send is safe if either:

- the processor deduplicates by idempotency key, so a delayed original and the re-send are applied
  once; or
- no request is delayed in transit for longer than the settle window, so "no record" really means
  "never arrived".

Tests run with the simulator's duplicate protection off and count, from the simulator's own
records, the requests sent and processed under the capture key: a capture timing out or failing
with 5xx after processing is found by inquiry and sent once; a capture lost before processing is
sent twice and processed once; concurrent client retries under one idempotency key send it once.
The residual risk is a processor without deduplication that receives the original after the settle
window: a capture or cancel would then be applied twice at the processor while Ledgerline records
one. Reconciliation of processor settlement reports against payments (not built) would detect it
as a duplicate processor item with no matching ledger effect. Authorizations are never re-sent, and
a failed authorization is fenced ([ADR-0021](0021-authorization-fencing.md)).

## Consequences

- No database transaction spans a remote call; payment locks are held for milliseconds.
- A payment can stay in an unknown state until its processor answers an inquiry; the API answers
  202 for in-flight and unknown payments and the verifier reports payments stuck in flight.
- While a processor's inquiry circuit is open, its unknown payments wait; an open operation circuit
  does not hold them back.
- A capture posting needs an open accounting period at capture time; without one, Transaction B
  fails, the attempt stays pending and recovery resolves it once a period is open.
- The guarantee depends on the processor honouring idempotency keys and answering inquiries;
  the simulator can switch its duplicate protection off to show which paths rely on it.

## Revisit triggers

- Processors push outcomes asynchronously by signed callback
  ([ADR-0022](0022-processor-callback-inbox.md)); a callback is applied through the same
  transition logic as an inquiry and never overrides a definite outcome.
- If real processors rate-limit inquiries per account rather than per request, the per-payment
  backoff needs a per-processor budget on top.
- Multiple captures per authorization would need per-capture keys and attempts.
