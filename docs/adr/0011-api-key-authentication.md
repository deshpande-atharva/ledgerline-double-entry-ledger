# ADR-0011: Scoped API keys with hashed secrets

- Status: Accepted
- Date: 2026-12-22

## Context

Every state change must be attributable to an authenticated principal (INV-15). The API is used by
services, not browsers, and needs per-client credentials that can be scoped, restricted to a single
ledger and revoked. A full OAuth 2.0 authorization server is out of scope for now.

## Decision

- **Token format**: `ll_<keyId>_<secret>`. `keyId` is the key's UUID as 32 hex characters;
  `secret` is 32 bytes from `SecureRandom`, base64url without padding (43 characters).
- **Storage**: `ledger.api_keys` stores the key id, name, scopes, optional ledger restriction,
  creation and revocation times, and `SHA-256(secret)`. The secret itself is never stored or
  logged; the token is shown once, at creation.
- **Hashing**: a single SHA-256 is appropriate because the secret has 256 bits of entropy from a
  CSPRNG. Slow password hashes (bcrypt, Argon2) exist to make guessing low-entropy passwords
  expensive; guessing a 256-bit random secret is already infeasible, and a fast hash keeps
  authentication off the request's critical path. Hashes are compared with
  `MessageDigest.isEqual` (constant time), and an unknown key id is compared against a dummy hash
  so both paths do the same work.
- **Scopes**: `ledger:read`, `ledger:post`, `ledger:admin`, mapped to Spring Security authorities
  and enforced per route. Missing scope is 403 `INSUFFICIENT_SCOPE`.
- **Ledger restriction**: a key may be bound to one ledger. Every other ledger's resources
  (accounts, transactions, verification runs) answer 404, exactly as a missing resource would, so a
  restricted key cannot enumerate other ledgers. Restricted keys cannot create ledgers.
- **Transport**: `Authorization: Bearer <token>`. Missing credentials are 401 `UNAUTHENTICATED`;
  malformed, unknown or revoked tokens are 401 `INVALID_API_KEY`. All errors are problem details.
- **Session and CSRF**: Spring Security is stateless (no HTTP session, no request cache), and CSRF
  protection is disabled. CSRF attacks rely on a browser attaching ambient credentials (cookies)
  automatically; this API accepts only an explicit bearer header that a third-party page cannot
  make the browser send, so there is no ambient credential to abuse. If cookie-based
  authentication is ever added, CSRF protection must be re-enabled for it.
- **Attribution**: `ledger_transactions.created_by_api_key_id` is `NOT NULL` with a foreign key to
  `api_keys`. Rows that predate attribution were backfilled with a system principal
  (`00000000-0000-0000-0000-000000000000`, name `system: pre-attribution backfill`, revoked, with a
  hash that no secret can match), so the column could be made `NOT NULL` without an `UPDATE` of
  immutable history.
- **Bootstrap**: with `ledgerline.bootstrap-api-key.enabled=true` the application creates one key
  at startup and prints the token once to standard output (not to the log). It is off by default.
- **Actuator**: `/actuator/health` is public and shows only the overall status;
  `/actuator/prometheus` requires `ledger:admin`; everything else requires authentication.

## Consequences

- Keys are simple to issue and verify and are revocable immediately (each request reads the key
  row). There is no key rotation API or expiry yet.
- A database read per request; acceptable at current scale, and cacheable later with a short TTL
  if revocation latency allows.
- Anyone with database read access sees key hashes but cannot derive tokens from them.

## Revisit when

- Human users or browser clients need access (OIDC, sessions, CSRF).
- Key rotation, expiry or per-key rate limits are required.
