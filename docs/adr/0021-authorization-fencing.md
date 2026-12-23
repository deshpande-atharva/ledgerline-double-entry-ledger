# ADR-0021: Fencing failed authorizations

- Status: Accepted
- Date: 2026-12-23

## Context

A card authorization whose processor has no record of it after the settle window is failed, never
re-sent ([ADR-0018](0018-payment-execution-protocol.md)): the customer may have gone, and a late
authorization would hold their funds for a payment nobody will capture. "No record" only means the
request had not arrived when the processor was asked. A copy still in transit (a slow network
path, a retrying proxy, a queue inside the processor) could arrive later and create an
authorization that exists at the processor with no payment behind it.

## Options

1. **Accept the window.** Rely on reconciliation to find orphan authorizations afterwards. The
   customer's funds stay held until the processor's authorization expires.
2. **Wait longer.** A longer settle window narrows the gap but cannot close it and delays every
   failure.
3. **Fence the key.** After failing the payment, send a cancel under the authorization's own key
   to the same processor. The processor voids an authorization already created under that key and
   records a tombstone, so a later request under the key is rejected without effect.

## Decision

Option 3.

- **When.** Only on the no-record branch: the authorization was sent, the processor had no record
  of it after the settle window, and the payment fails with `PROCESSOR_NO_RECORD`. Other failures
  are not fenced:
  - a recorded definite rejection (`FAILED_DEFINITE`, or `DECLINED`) is replayed by the processor
    for any later request under the key, so a late copy cannot authorize;
  - `FAILED_NOT_SENT` means the request never left the client (connection refused, connect
    timeout, open circuit), so there is nothing in transit.
- **What.** A cancel with no authorization reference, sent with the authorization's processor key
  as its idempotency key, to the payment's own processor. The simulator implements the processor
  side: void any authorization created under the key, tombstone the key, answer `CANCELED`;
  repeats are no-ops; an authorization later received under a tombstoned key is answered 422
  `authorization_fenced` and never applied.
- **Recorded as its own attempt.** The fence is a `FENCE` attempt rather than a `CANCEL` flagged
  as a fence, because its semantics differ: it targets a key, not an authorization reference; it
  carries no amount; and it never moves the payment through in-flight or unknown states. The
  payment stays `FAILED` throughout.
- **Tracked until confirmed.** `payment_intents.fence_state` is `PENDING` when the payment fails,
  `DONE` when the processor confirms, `REJECTED` if the processor definitively refuses (a WARN log
  and a verifier warning ask for manual review). A fence answered with an unknown outcome or not
  sent stays `PENDING`; the resolver leases payments with a pending fence like unknown payments
  and sends the fence again under the same key, with the same exponential backoff. Crash recovery
  treats a pending fence attempt like any other interrupted request.
- **Database enforcement.** `fence_state` is only allowed on failed card payments and moves only
  `PENDING` to `DONE` or `REJECTED` (SQLSTATE LL108). A `FENCE` attempt can only be inserted for a
  failed card payment with a pending fence, and only under the key of one of that payment's
  authorization requests (trigger `payment_attempts_fence_target`, LL108). The composite foreign
  key already ties the attempt to the payment's processor.

## Consequences

- A late authorization after the fence is never applied; an authorization applied just before
  the fence is voided. Tests deliver the original authorization after the fence and assert the
  simulator applied none and holds no open authorization; disabling the fence makes that test fail
  with one orphan authorization.
- The guarantee depends on the processor honouring a cancel of an unknown key as a tombstone. A
  processor that cannot will leave the orphan to reconciliation (not built) and to the
  processor's own authorization expiry.
- A fence that keeps failing leaves the payment `FAILED` with `fence_state = PENDING`; the
  verifier reports it once it is older than its threshold.

## Revisit triggers

- A real processor offers a different void-by-key or "reject future requests" primitive.
- Reconciliation shows orphan authorizations despite fencing.
