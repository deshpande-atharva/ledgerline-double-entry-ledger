# ADR-0009: Money in the API as decimal strings

- Status: Accepted
- Date: 2026-12-22

## Context

Inside the service, money is a `long` count of minor units plus an ISO 4217 code (ADR-0004). The
HTTP API needs a representation that clients in any language can produce and read without losing
precision, and that cannot be misread as a different amount.

JSON numbers are a poor fit. Many JSON libraries (JavaScript's `JSON.parse` among them) decode
every number as an IEEE 754 double, which is exact only up to 2^53 and cannot represent most
decimal fractions exactly. A client that builds `12.34` from a double, or that reads a large minor
unit count, can silently send or receive a different amount.

## Options

1. **Decimal string in major units plus currency**: `{"amount":"12.34","currency":"USD"}`.
2. **Integer minor units as a JSON number**: `{"amountMinor":1234,"currency":"USD"}`.
3. **Integer minor units as a string**: `{"amountMinor":"1234","currency":"USD"}`.

## Decision

Option 1. Amounts are strings matching `-?(0|[1-9][0-9]*)(\.[0-9]+)?` and are parsed with the
same exact parser used in the domain (`CurrencyUnit.parse`), which:

- rejects more fractional digits than the currency's exponent (`"1.005"` for USD, `"1.5"` for JPY)
  instead of rounding;
- rejects values that overflow a `long` of minor units;
- never passes through floating point.

The request mapper refuses to coerce JSON numbers or booleans into string fields, so
`{"amount":12.34}` is a 400 with code `MALFORMED_REQUEST` rather than being accepted. Responses
render amounts with exactly the currency's exponent (`"12.30"`, `"1500"` for JPY,
`"1.005"` for KWD).

## Consequences

- No precision loss in any client that treats the field as a string; the format is human-readable
  and matches how amounts appear on statements.
- Clients must know the currency exponent to display or compute amounts; the API always returns the
  canonical number of digits, so echoing a value back is safe.
- Parsing is strict: `"12.3"` is accepted for USD and means 12.30, but `"12."`, `"+12"`,
  `"1e3"` and leading zeros are rejected.
- Option 2 would be compact and unambiguous in well-behaved clients but fails silently in
  double-based JSON decoders above 2^53 minor units. Option 3 avoids that but is easy to confuse
  with major units in logs and support conversations.

## Revisit when

- A client ecosystem needs minor units directly (for example, high-volume machine clients); a
  parallel `amountMinor` string field could be added without removing this format.
