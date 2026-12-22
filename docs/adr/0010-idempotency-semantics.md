# ADR-0010: Idempotency keys record committed successes only

- Status: Accepted
- Date: 2026-12-22

## Context

Clients retry `POST /v1/ledgers/{ledgerId}/transactions` after timeouts and network failures. A
retry must never post twice (INV-05), must return what the original request returned, and must not
be confused with a different request that happens to reuse the key. Retries can arrive while the
original request is still running.

## Options for what a key records

1. **Committed successes only**: the key row is written in the same database transaction as the
   posting and commits only if the posting commits.
2. **Every final response, including 4xx** (as Stripe does): a validation failure or insufficient
   balance is stored and replayed for the life of the key.

## Decision

Option 1.

- Table `idempotency_keys`, primary key `(api_key_id, idempotency_key)`. Keys are namespaced per
  API key, so two clients cannot collide or observe each other's keys.
- The request fingerprint is SHA-256 over the method, the normalized path
  (`/v1/ledgers/{ledgerId}/transactions` with the ledger id) and the canonical JSON body (object
  keys sorted at every level, insignificant whitespace removed, array order kept). Requests that
  differ only in formatting or key order are the same request.
- In one READ COMMITTED transaction, the service runs
  `SET LOCAL lock_timeout = '5s'` and
  `INSERT ... ON CONFLICT (api_key_id, idempotency_key) DO NOTHING RETURNING idempotency_key`.
  - A returned row means this request owns the key: it posts, renders the 201 response, stores the
    status and exact response body in the key row and commits everything together.
  - No returned row means a committed key exists. The stored fingerprint is compared in constant
    time. If it matches, the stored status and body are returned byte for byte with
    `Idempotent-Replayed: true` and nothing is posted. If it differs, the request fails with 422
    `IDEMPOTENCY_KEY_REUSED`.
  - If another transaction holds an uncommitted row for the same key, PostgreSQL makes the insert
    wait on the unique index until that transaction ends. If it commits, the waiter replays; if it
    rolls back, the waiter claims the key. The wait is bounded by `lock_timeout`
    (`ledgerline.posting.lock-timeout`, default 5 s); on timeout the attempt fails with SQLSTATE
    55P03, is retried up to the attempt limit, and then surfaces as 503 `TRANSIENT_FAILURE` with
    `Retry-After: 1`.
- The response body is stored as `text` constrained by `IS JSON OBJECT`, not `jsonb`, because
  `jsonb` normalizes key order and whitespace and replays would not be byte-identical.
- The database enforces the protocol independently of the service: a deferred constraint trigger
  rejects a commit that leaves a claimed key without its transaction and response (SQLSTATE
  LL030), and a row trigger allows only that one completion update and no deletes (LL031). The
  runtime role has column-level UPDATE on the completion columns only.

## Consequences

- A request rejected with 4xx or failed with 5xx leaves no trace, so the client may retry with the
  same key once the cause is fixed (for example, after the wallet is funded). With option 2 the
  client would have to mint a new key, and a 422 for insufficient funds would be replayed forever.
- The cost of option 1: a client that sends the same key with a different body after a rejection
  gets the new request processed rather than `IDEMPOTENCY_KEY_REUSED`, because nothing was
  recorded. Keys only protect against duplicate effects, which is what INV-05 requires.
- Concurrent duplicates serialize on the unique index; exactly one posts and the others replay its
  response. The longest a duplicate can wait is about `attempts x lock_timeout` plus backoff.
- Keys are retained indefinitely. A retention period and purge job are deferred; the operations
  hardening work is where they belong.

## Revisit when

- Clients need rejected requests to be replayable (for example, for audit of failed attempts).
- Key table growth requires the retention policy.
