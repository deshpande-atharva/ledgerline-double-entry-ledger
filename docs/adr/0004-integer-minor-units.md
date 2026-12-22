# ADR-0004: Money as integer minor units

- Status: Accepted
- Date: 2026-12-22

## Context

Binary floating-point types cannot represent most decimal fractions exactly, so summing amounts
held as `float` or `double` produces rounding errors that make balances and trial balances drift.
Amounts must be exact and every rounding decision must be explicit and auditable.

## Options

1. **`double`/`float`.**
2. **`BigDecimal` with a decimal column** (`numeric`).
3. **`long` minor units with an ISO 4217 currency code**, stored as `bigint`.

## Decision

Option 3. Every amount is a signed `long` count of the currency's minor unit (cents for USD, yen
for JPY, fils for some three-decimal currencies) together with its ISO 4217 code. The minor-unit
exponent comes from the currency definition. Floating-point types are never used for money.
`BigDecimal` may be used transiently for FX rate arithmetic, but results are converted to minor
units with an explicit rounding mode and the residual is posted to a rounding account (INV-13).

## Consequences

- Exact, fast arithmetic and compact storage; sums in SQL are exact.
- Overflow is possible in principle; `long` holds about 9.2 × 10^18 minor units, far beyond
  realistic balances, but arithmetic uses overflow-checked operations (`Math.addExact`).
- Display and parsing must apply the currency exponent; external formats (CSV, camt.053) carry
  decimal strings that are converted at the boundary with strict validation.
- Currencies with no minor unit or with three decimal places are handled by the exponent, not by
  special cases.

## Revisit when

- A requirement appears for sub-minor-unit precision on stored balances (for example, accruals),
  which would need a separate representation rather than a change to this one.
