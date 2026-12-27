# ADR-0041: Matching degraded references under mutual uniqueness, with an ambiguity queue

- Status: Accepted
- Date: 2026-12-26

## Context

The exact-key pass (ADR-0038) matches a line only through a reference that names its subject.
Real references arrive dropped, truncated, mistyped, or merged into one line for two deposits.
Leaving every such line as a break makes operators do mechanical work; matching on amount alone
risks a false match, which moves cash to the wrong subject and is worse than a break.

## Options

1. **Best guess**: take the nearest-dated subject with the same amount. Simple, and silently wrong
   when two subjects share an amount.
2. **Scored matching with a threshold**: tunable, but a threshold is a probability judgement that
   still produces false matches on equal amounts.
3. **Mutual uniqueness**: match automatically only when the line has exactly one candidate and
   that candidate has exactly one candidate line; everything else goes to a queue with its
   candidates stored.

## Decision

Option 3, in two passes after the exact-key pass:

- **Composite**: candidates share the kind and integration the degraded reference still reveals,
  the exact amount (and fee for report lines), and an expected date within a window of business
  days (default 2). Automatic only under mutual uniqueness, and never for a subject an open
  ambiguity already names.
- **Many-to-one** (bank lines): combinations of two to three subjects of one kind, from a bounded
  pool nearest in date, whose amounts sum exactly to the line. Never automatic.
- Lines with candidates and no unique match are `AMBIGUOUS_MATCH` breaks with up to ten ranked
  candidates stored (pass, subject type, subject ids, score); no money moves. A person resolves
  them through a manual match, itself a maker-checker approval (ADR-0042).
- Every result row records `rule_set_version`; the version changes whenever matching logic
  changes. Determinism is stated as: the same inputs under the same rule set give identical
  classifications. The passes order lines, subjects and candidates by stable keys, so input order
  never matters.

## Consequences

- No false automatic match is possible from equal amounts; the accuracy harness asserts zero false
  automatic matches across seeds, degradation rates and both statement formats.
- More breaks than a best-guess matcher when amounts repeat; the queue and the stored candidates
  make them quick to resolve.
- The window counts weekends but not holidays as non-business days.

## Revisit when

- Ambiguity rates in real data make the queue a burden: consider additional evidence (counterparty
  names, value-date patterns) rather than weaker uniqueness.
