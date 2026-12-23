# ADR-0019: Payment idempotency

- Status: Accepted
- Date: 2026-12-23

## Context

Payment creation, capture and cancel are retried by clients after timeouts, exactly like ledger
postings. Ledger operations replay a stored response byte for byte ([ADR-0010](0010-idempotency-semantics.md)),
because their outcome is final when the request ends. A payment's outcome is not: a request may
end with the payment authorizing or unknown, and the payment keeps moving afterwards through
resolution, recovery and automatic capture. A byte-identical replay would return a stale state.

## Options

1. **Reuse the ledger protocol unchanged.** Store the first response and replay it. Clients
   retrying after a 202 would never learn the outcome from a retry.
2. **Replay the current state.** Bind the key to the payment operation and return the payment as
   it is now.
3. **No server-side idempotency; client polling only.** Leaves duplicate creation to the client.

## Decision

Option 2, with its own table `payment_idempotency_keys` (primary key `(api_key_id,
idempotency_key)`; columns operation, payment id, SHA-256 request fingerprint):

- The key is claimed in Transaction A with `INSERT ... ON CONFLICT DO NOTHING`, under a
  transaction-local `lock_timeout`, and bound to the operation (`CREATE_PAYMENT`,
  `CAPTURE_PAYMENT`, `CANCEL_PAYMENT`) and the payment. Concurrent requests with one key wait on
  the unique index; exactly one creates the payment and sends one authorization.
- A replay with the same fingerprint and operation never re-executes. It returns the payment's
  current representation, with attempts and timeline, `Idempotent-Replayed: true` and the same
  `Location`. If the payment is in an unknown state, the replay first asks its processor, so a
  retrying client drives resolution.
- The same key with a different body, path or operation is rejected with 422
  `IDEMPOTENCY_KEY_REUSED`.
- The response status follows the payment's state, so a replay can answer differently from the
  first request: 201 when the outcome is definite, 202 while in flight or unknown, and 503
  `NO_PROCESSOR_AVAILABLE` for a creation that failed because no processor was available.
- A request rejected before Transaction A commits (validation, unknown merchant, payment not
  authorized) rolls back its claim, as for ledger operations. A wallet payment declined for
  insufficient funds is a recorded outcome and keeps its key.

The ledger keys and payment keys are separate namespaces in separate tables: the ledger table
stores responses and requires a completed response at commit, which payment operations do not
have.

## Consequences

- Retries are safe and informative: the same request returns progress until the outcome is final.
- Replays are not byte-identical; clients must read the status in the body.
- One key per client per operation instance; keys are retained indefinitely, like ledger keys.

## Revisit triggers

- A retention policy for keys (planned with ledger key retention).
- If clients need the exact first response, store it alongside the binding.
