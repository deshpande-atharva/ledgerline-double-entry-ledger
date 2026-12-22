# ADR-0016: FX conversion through role-identified position accounts with database-verified rounding

- Status: Accepted
- Date: 2026-12-22

## Context

INV-13 requires that every FX conversion records its rate, unrounded result, rounding mode and
residual, and that each currency's legs balance separately. Entries already carry their account's
currency (INV-14) and every transaction balances per currency (INV-01), so a conversion cannot be
a single cross-currency movement. Clients should not need to know the chart's internal account
codes to convert, and the arithmetic must hold even if the application computes it wrongly.

## Options

1. **Where the conversion is recorded.**
   a. Store rate and rounding details in transaction `metadata`.
   b. A dedicated `fx_conversions` table, one row per `FX_CONVERSION` transaction, with typed
      columns and constraints.
2. **How position accounts are found.**
   a. By the template code `FX_POSITION_<CCY>`.
   b. By a `system_role` column, unique per ledger and currency.
3. **What happens to the rounding residual.**
   a. Post it to a rounding account.
   b. Record it on the conversion, unposted.
4. **Who checks the arithmetic.**
   a. Java only.
   b. Java, plus a deferred database trigger that recomputes it exactly at commit.
5. **Rounding mode.** HALF_UP or HALF_EVEN.
6. **Where the rate comes from.** A rate feed or the caller.

## Decision

- **1b.** `fx_conversions` holds source and target accounts and currencies, both amounts, `rate`
  (`numeric`, positive, below 1e9, at most 12 fractional digits), `unrounded_target_minor` and
  `residual_minor` (`numeric`, no typmod, so the exact value is kept), `rounding_mode`
  (`HALF_EVEN` only), `rate_source`, `quote_reference` and the creating key. It is append-only.
  Metadata could not be constrained or recomputed by the database.
- **2b.** `accounts.system_role` (`FX_POSITION`), immutable, with a unique partial index on
  `(ledger_id, currency, system_role)` and a check that FX position accounts allow negative
  balances. Codes are client-chosen and not a reliable contract; a role is. Existing template
  accounts were backfilled by code in the migration.
- **3b.** The residual is a fraction of a minor unit; integer minor units cannot carry it, and
  both currencies already balance without it. Posting a rounded residual would invent money.
- **4b.** `check_fx_conversion` runs as a deferred constraint trigger whenever a conversion
  transaction, its record or its entries are inserted. It requires exactly one record per
  `FX_CONVERSION` transaction (and none for other kinds), the four posted legs against the role
  accounts, the exact product with the currencies' exponents, `target + residual = unrounded`
  with `abs(residual) <= 0.5`, and HALF_EVEN computed from floor and fraction. Each rule has its
  own SQLSTATE (`LL080` to `LL085`). The service fires the checks immediately after inserting the
  record. The verifier recomputes the same rules in its snapshot with a different HALF_EVEN
  formula (`2 * round(u / 2)` on ties), so a defect in one formula does not hide in the other.
- **5.** HALF_EVEN, so that ties round up and down equally often across many conversions.
- **6.** The caller supplies the rate together with its source and quote reference. Rate feeds,
  quote expiry and spreads are outside the ledger's responsibility for now.
- Rate convention: target units per one source unit. The rate is a decimal string with at most 12
  fractional digits; signs, exponent notation and zero are rejected.
- A conversion is a `POSTED` `FX_CONVERSION` transaction posted through `PostingService`, so it
  follows the global lock order (period, then the four balance rows ascending) and the
  no-negative rule like any posting. The generic posting endpoint cannot create this kind.
- Reversal uses the existing reversal: it mirrors all four legs at the original amounts. The
  record remains as the history of the original conversion.

## Evidence

- Owner-role raw-SQL tests (`FxDatabaseIT`) for every rule, including entries appended after
  commit, a pending conversion and tampered records.
- Database-backed properties (`FxDatabaseAgreementPropertyIT`): the service accepts exactly the
  conversions Java accepts and stores Java's amounts; the database accepts Java's result and
  rejects both neighbouring targets.
- Mutation checks: HALF_UP in Java only, the exponent adjustment removed in Java only, and the
  HALF_EVEN branch removed from the trigger only were each caught.

## Consequences

- Every conversion costs four entries, four balance-row locks and one recomputation at commit.
- Position accounts accumulate the open currency position; nothing values it in a reporting
  currency yet.
- A wrong Java computation surfaces as a 500 with an `LL08x` error rather than a domain error,
  because the inputs of those checks are computed by the server, not supplied by the client; the
  backstop counter records it.

## Revisit when

- Rates must come from a provider, with quote expiry or spreads.
- Revaluation or FX profit and loss is required: that needs a reporting currency and periodic
  revaluation entries against the position accounts.
- Conversions must cross ledgers.
