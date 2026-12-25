# ADR-0029: Webhook signing secrets encrypted with AES-256-GCM under configured keys

- Status: Accepted
- Date: 2026-12-24

## Context

Each webhook endpoint has an HMAC signing secret. Ledgerline must use the plaintext to sign every
request, so the secret cannot be stored as a hash the way API keys are (ADR-0011). Storing it in
plain text would expose every merchant's secret to anyone who can read the database or a backup.

## Decision

- Secrets are `whsec_` followed by 32 random bytes from `SecureRandom`, base64url encoded. The
  plaintext is returned once, on creation or rotation, and never stored, logged or returned again.
  The idempotency record of those operations stores the response without the secret, and a CHECK
  rejects any stored response containing `whsec_`.
- Secrets are encrypted with AES-256-GCM (`AES/GCM/NoPadding` from the JDK's `javax.crypto`), a
  random 96-bit nonce per secret and a 128-bit tag. The additional authenticated data binds the
  ciphertext to its endpoint and secret ids, so a ciphertext copied to another row does not
  decrypt.
- Keys come from configuration: `ledgerline.webhooks.encryption-keys.<key id>` (base64, 32 bytes)
  and `ledgerline.webhooks.active-key-id`. Each row records its key id. New secrets use the active
  key; secrets under older key ids stay readable while their key is configured. Keys are never
  committed; tests generate random keys per run.
- Decryption happens only in memory, at signing time. If no key is configured, creating or
  rotating an endpoint fails with 503 `WEBHOOK_ENCRYPTION_NOT_CONFIGURED`; an active key id missing
  from the key map fails at startup.
- Rotation of signing secrets keeps the previous secret `RETIRING` for an overlap (24 h by default)
  and signs with both; a maintenance job retires it afterwards.

## Consequences

- A database or backup leak alone does not reveal signing secrets; the encryption key is also
  required. Someone holding both the database and the configuration can recover every secret.
- Rotating the encryption key means adding a new key id, making it active, and keeping the old key
  configured until no secret uses it. Re-encrypting existing secrets under the new key is not
  automated; rotating each endpoint's signing secret achieves it.
- Losing an encryption key makes the secrets under it unusable; those endpoints need a new secret.

## Revisit when

- Deployment moves to a managed key store (Key Vault): keys are then fetched from it rather than
  from configuration, or wrapped by it (envelope encryption).
- A re-encryption job is needed to retire an old key without rotating every endpoint's secret.
