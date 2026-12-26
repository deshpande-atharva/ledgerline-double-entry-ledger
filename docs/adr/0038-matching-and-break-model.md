# ADR-0038: Matching keys and the break model

- Status: Accepted
- Date: 2026-12-26

## Context

Reconciliation must explain every difference between Ledgerline and an external party, never
hide one, and give the same answer for the same inputs. Differences that resolve themselves
(a processor settling an item a day late) must not need an operator.

## Options

1. **Fuzzy matching** on amount, date and description. Matches more, but is not deterministic
   under reordering and can pair the wrong items.
2. **Exact keys shared by both parties** with an ordered, single classification per line, and
   expectations for what was due but absent.

## Decision

Option 2.

- **Keys.** Settlement report rows match settlement items by the processor idempotency key both
  parties hold. Bank lines carry `STL:<integration>:<date>` for a processor deposit (one per
  integration and settlement date, compared with the batch net) and `PAYOUT:<id>` for a payout
  debit. Payout status lines carry the payout id and must belong to the named instruction file.
- **One classification per line**, checked in a fixed order (no subject, already claimed,
  currency, amount, fee, date). A subject is matched by at most one line: partial unique indexes
  on the matched item, batch and payout make a second match impossible.
- **Expectations.** What was due and absent from a reconciled file is recorded as a pending
  expectation. It is cleared by a later line, or becomes a missing break once a file of the same
  kind for a date past the grace period (one business day) has been reconciled. A line that
  shows the subject with another amount or split over several lines records the subject's
  expectation as accounted for by its break, so one difference produces one break.
- **Breaks.** Every unmatched line or missing subject opens exactly one break (a unique dedupe
  key per finding), always `OPEN`, resolved once with a resolution (`AUTO_TIMING`,
  `MATCHED_LATER`, `WRITTEN_OFF`, `EXTERNAL_FIX`, `FALSE_POSITIVE`) and a note. `AUTO_TIMING` is
  only for timing breaks; only bank statement breaks can be written off, and a write-off names a
  posted adjustment of bank cash (database-checked). Opening and resolving each emit an event
  through the outbox (database-enforced).
- **Determinism.** Lines are processed in file order, subjects are read in a stable order, and
  no random or wall-clock value affects a classification.

## Consequences

- The simulators' ground-truth labels can be compared subject by subject. On three seeds every
  subject was classified as labeled (see the accuracy harness in the testing strategy); the
  harness first found a deposit with a wrong amount producing both its line break and a later
  missing-deposit break, which led to the expectation rule above.
- A processor that changes its idempotency keys, or a bank that drops the counterparty reference,
  produces unexpected lines rather than matches. That is the intended failure mode.
- Write-offs need a separately posted adjustment; there is no maker-checker yet.

## Revisit triggers

Counterparties without shared keys, many-to-many settlements (one deposit covering several
dates), or a maker-checker requirement for resolutions.
