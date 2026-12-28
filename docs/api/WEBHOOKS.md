# Webhooks

Ledgerline sends a signed HTTP `POST` to a merchant's webhook endpoints when one of the merchant's
payments, refunds or payouts reaches a new status. This document is the public contract for those requests.
The JSON Schemas in [`webhooks/`](webhooks/) define every body exactly, and the build checks every
body Ledgerline produces against them. The OpenAPI document lists the same requests in its
`webhooks` section ([`openapi.yaml`](openapi.yaml)).

Payload version: `2026-12-01`, carried in every body as `api_version`.

## Delivery semantics

- **At least once.** A webhook can arrive more than once: after a timeout, after a non-2xx answer,
  or when a Ledgerline worker stops after your endpoint answered but before the result was recorded.
  A repeated request carries the same body, byte for byte, and the same event id. Deduplicate by
  the body's `id` (also sent as the `Ledgerline-Event-Id` header); a receiver that does not
  deduplicate will process some events twice.
- **No ordering guarantee.** Webhooks for one payment can arrive in any order, for example a
  `payment.captured` retried after a `payment.partially_refunded` was delivered. Every payment and
  refund body carries `aggregate_version`, which increases with every change of the payment. Keep
  the highest version you have applied per payment and ignore bodies with a lower one. Payout
  bodies carry their own `aggregate_version`, which increases with every change of the payout.
- **Answer fast.** Return a 2xx status within 10 seconds, then do the work asynchronously. The
  connection attempt and the whole request each have a 10-second limit.
- **Redirects are not followed.** A 3xx answer counts as a failed attempt.
- **410 Gone stops delivery.** Ledgerline disables the endpoint (reason `GONE`) and does not retry.
  Any other non-2xx status, a timeout or a connection failure is retried.

## Event types

| Type | Sent when | `data.object` |
|---|---|---|
| `payment.authorized` | A payment is authorized. | payment |
| `payment.captured` | A payment is captured (fully or partially). | payment |
| `payment.canceled` | An authorized payment is canceled. | payment |
| `payment.declined` | The processor declines the authorization. | payment |
| `payment.failed` | The authorization fails without a decline. | payment |
| `payment.expired` | An uncaptured authorization expires. | payment |
| `payment.partially_refunded` | A refund succeeds and part of the captured amount remains. | payment |
| `payment.refunded` | A refund succeeds and the whole captured amount is refunded. | payment |
| `refund.succeeded` | A refund succeeds. | refund, with its payment |
| `refund.failed` | A refund fails definitively. | refund, with its payment |
| `payout.created` | A payout to the merchant is created. | payout |
| `payout.paid` | The bank reports the payout paid. | payout |
| `payout.returned` | The bank returns the payout; its amount is owed to the merchant again. | payout |
| `payout.canceled` | A payout is canceled before it is sent to the bank. | payout |
| `webhook.ping` | Sent only on request, through `POST /v1/webhook-endpoints/{id}/test`. | webhook endpoint |

A successful refund produces two webhooks for a subscribed endpoint: `refund.succeeded` and either
`payment.partially_refunded` or `payment.refunded`, with different event ids. Payment statuses that
are internal to Ledgerline (authorizing, capturing, outcome unknown) produce no webhook.

Submitting a payout to the bank produces no webhook: the payout stays `CREATED` in the public
status until it is paid, returned or canceled. See [PAYOUTS.md](PAYOUTS.md) for the payout
lifecycle.

Endpoints subscribe to event types when they are created or updated; `webhook.ping` cannot be
subscribed to.

## Body

```json
{
  "id": "1f0d5c2e-6b6e-3c4f-9a51-0a7f1b4e2c11",
  "type": "payment.captured",
  "api_version": "2026-12-01",
  "created": "2026-12-01T10:15:30.123456Z",
  "aggregate_version": 4,
  "data": {
    "object": {
      "object": "payment",
      "id": "6a1c0f8e-2f4b-4d0a-9b8e-6c1d2e3f4a5b",
      "merchant_id": "0b7e3d2c-1a4f-4e6d-8c9b-5a4f3e2d1c0b",
      "method": "CARD",
      "status": "CAPTURED",
      "amount": "20.00",
      "amount_minor": 2000,
      "currency": "USD",
      "captured_amount": "20.00",
      "captured_amount_minor": 2000,
      "refunded_amount": "0.00",
      "refunded_amount_minor": 0,
      "fee": "0.50",
      "fee_minor": 50,
      "external_reference": "order-1234",
      "created": "2026-12-01T10:15:29.870112Z",
      "updated": "2026-12-01T10:15:30.123456Z"
    }
  }
}
```

- Money appears twice: as a decimal string in major units (`"20.00"`) and as an integer in the
  currency's minor units (`2000`). Neither is a floating-point number.
- Timestamps are RFC 3339 in UTC.
- Bodies never contain card data, processor references or keys, internal account ids, API key ids
  or processor callback data. Payout bodies show the destination's last four digits
  (`destination_last4`) and never its token.

A payout body's `data.object`:

```json
{
  "object": "payout",
  "id": "3c9a1e4b-7d2f-4a6e-8b1c-2d3e4f5a6b7c",
  "merchant_id": "0b7e3d2c-1a4f-4e6d-8c9b-5a4f3e2d1c0b",
  "status": "RETURNED",
  "amount": "125.40",
  "amount_minor": 12540,
  "currency": "USD",
  "payout_date": "2027-01-04",
  "expected_arrival_date": "2027-01-05",
  "destination_last4": "6789",
  "item_count": 7,
  "return_reason": "ACCOUNT_CLOSED",
  "updated": "2027-01-06T09:12:03.120000Z"
}
```

`return_reason` is one of `ACCOUNT_CLOSED`, `INVALID_DESTINATION`, `DESTINATION_FROZEN`, `OTHER`,
and is `null` unless the payout was returned.
- Ledgerline may add fields to a payload version, and updates the schemas when it does. Ignore
  fields you do not know rather than rejecting the request.

## Signatures

Every request carries these headers:

| Header | Value |
|---|---|
| `Ledgerline-Signature` | `t=<unix seconds>,v1=<hex>`; one `v1` per signing secret in use |
| `Ledgerline-Event-Id` | The event id, equal to the body's `id` |
| `Ledgerline-Delivery-Id` | The delivery id, the same on every attempt of one delivery |
| `Ledgerline-Event-Type` | The event type, equal to the body's `type` |

Each `v1` is the lowercase hex HMAC-SHA256 of `t + "." + body`, keyed with the UTF-8 bytes of the
whole signing secret, including its `whsec_` prefix. To verify a request:

1. Read the raw request body as bytes. Do not parse and re-serialize the JSON first.
2. Split the header on `,` and each part on the first `=`. Take `t` and every `v1`.
3. Reject the request if `t` is more than 5 minutes away from your clock. This stops a captured
   request from being replayed later.
4. Compute the HMAC of `t + "." + body` with your secret and compare it with each `v1` in constant
   time. Accept the request if any of them matches.

### Java

```java
// ledgerline-webhook-verifier:begin
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.time.Duration;
import java.time.Instant;
import java.util.HexFormat;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

public final class LedgerlineWebhookVerifier {

  private static final Duration TOLERANCE = Duration.ofMinutes(5);

  public static boolean verify(String header, byte[] body, String secret, Instant now)
      throws Exception {
    if (header == null) {
      return false;
    }
    Long timestamp = null;
    java.util.List<String> signatures = new java.util.ArrayList<>();
    for (String part : header.split(",")) {
      int eq = part.indexOf('=');
      if (eq < 1) {
        return false;
      }
      String key = part.substring(0, eq).trim();
      String value = part.substring(eq + 1).trim();
      if (key.equals("t")) {
        try {
          timestamp = Long.parseLong(value);
        } catch (NumberFormatException e) {
          return false;
        }
      } else if (key.equals("v1")) {
        signatures.add(value);
      }
    }
    if (timestamp == null || signatures.isEmpty()) {
      return false;
    }
    if (Math.abs(now.getEpochSecond() - timestamp) > TOLERANCE.toSeconds()) {
      return false;
    }
    Mac mac = Mac.getInstance("HmacSHA256");
    mac.init(new SecretKeySpec(secret.getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
    mac.update((timestamp + ".").getBytes(StandardCharsets.US_ASCII));
    byte[] expected = mac.doFinal(body);
    boolean match = false;
    for (String signature : signatures) {
      byte[] candidate;
      try {
        candidate = HexFormat.of().parseHex(signature);
      } catch (IllegalArgumentException e) {
        continue;
      }
      match |= MessageDigest.isEqual(expected, candidate);
    }
    return match;
  }
}
// ledgerline-webhook-verifier:end
```

### TypeScript (Node.js)

```typescript
import { createHmac, timingSafeEqual } from "node:crypto";

const TOLERANCE_SECONDS = 5 * 60;

export function verifyLedgerlineWebhook(
  header: string | undefined,
  body: Buffer,
  secret: string,
  nowSeconds: number = Math.floor(Date.now() / 1000),
): boolean {
  if (!header) return false;
  let timestamp: number | undefined;
  const signatures: string[] = [];
  for (const part of header.split(",")) {
    const eq = part.indexOf("=");
    if (eq < 1) return false;
    const key = part.slice(0, eq).trim();
    const value = part.slice(eq + 1).trim();
    if (key === "t") timestamp = Number(value);
    else if (key === "v1") signatures.push(value);
  }
  if (timestamp === undefined || !Number.isInteger(timestamp) || signatures.length === 0) {
    return false;
  }
  if (Math.abs(nowSeconds - timestamp) > TOLERANCE_SECONDS) return false;
  const expected = createHmac("sha256", Buffer.from(secret, "utf8"))
    .update(`${timestamp}.`)
    .update(body)
    .digest();
  let match = false;
  for (const signature of signatures) {
    if (!/^[0-9a-f]{64}$/.test(signature)) continue;
    match = timingSafeEqual(expected, Buffer.from(signature, "hex")) || match;
  }
  return match;
}
```

With Express, read the body raw, for example `express.raw({ type: "application/json" })`, and pass
`req.body` (a `Buffer`) to the function.

## Secret rotation

A signing secret is returned exactly once: in the response that creates the endpoint, or in the
response of the rotation that creates it. Ledgerline stores it encrypted and never shows it again.
Replaying either request with the same `Idempotency-Key` returns the stored response without the
secret. If you lose a secret, you cannot retrieve it: rotate to get a new one. To rotate, call
`POST /v1/webhook-endpoints/{id}/secret-rotations` with an `Idempotency-Key`. The response
contains the new secret, once.

After a rotation the old secret stays in use for an overlap period, 24 hours by default. During the
overlap every request carries two `v1` signatures, one per secret, so a receiver holding either
secret can verify it. Deploy the new secret within the overlap. After the overlap the old secret
is retired and requests carry only the new signature.

## Retries

A failed attempt is retried after a delay that grows with each failure: 1 minute, 5 minutes,
30 minutes, 2 hours, 6 hours, 12 hours, 24 hours and 24 hours. Each delay is spread randomly by up
to 20% in either direction, so retries of many webhooks do not arrive together. After the ninth
failed attempt the delivery is `FAILED`. The waits add up to about 69 hours nominal (68.6 h), and to at most 82.3 hours
with the spread, plus the time the attempts themselves take.

A delivery never gets more than nine requests in one retry cycle, even when Ledgerline cannot
record an attempt's outcome. If the ninth request was sent but its outcome was not recorded, the
delivery is `FAILED` with error class `ATTEMPTS_EXHAUSTED_UNRECORDED` and no further request is
made; you may or may not have received that last request.

An endpoint is disabled (reason `FAILING`) when its last 5 deliveries all failed and none of its
deliveries succeeded in the last 72 hours. Deliveries still pending for a disabled endpoint are
canceled. Re-enabling an endpoint does not restart canceled deliveries; redeliver them one by one
with `POST /v1/webhook-deliveries/{id}/redeliveries`, which starts a new retry cycle and keeps the
delivery's history. A redelivery sends the same body and event id as before.

The delivery history, with every attempt's status code, latency and the first bytes of your
response, is available through `GET /v1/merchants/{id}/webhook-deliveries` and
`GET /v1/webhook-deliveries/{id}`.

## Endpoint URLs

Endpoints must use `https` on a public address. Ledgerline refuses URLs with user information or a
fragment, URLs on ports used by common internal services (for example 22, 25, 3306, 5432, 6379),
and host names that resolve to loopback, private, link-local (including `169.254.169.254`),
carrier-grade NAT, multicast, unspecified or reserved addresses. The address is checked again on
every attempt, and the connection goes to the address that was checked.
