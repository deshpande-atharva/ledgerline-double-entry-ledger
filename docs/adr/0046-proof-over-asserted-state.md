# ADR-0046: Proof over asserted state

- Status: Accepted (direction); implementation pending
- Date: 2026-12-28

## Context

A ledger that only asserts balances asks to be trusted. When a platform holds pooled funds for
many beneficial owners, the question that matters after a failure is whether every owner's money
can be shown to exist, at a given moment, in the accounts that hold it. Ledgerline already
derives balances from an immutable journal, enforces double entry in the database, verifies its
invariants on a consistent snapshot and reconciles external files with typed breaks. It does not
yet prove, at a defined cutoff, that owner balances plus explained differences equal the bank and
processor control balances, and nothing outside Ledgerline can recompute its balances.

Balanced books are not that proof. Every transaction can sum to zero and the trial balance can be
zero while a bank movement was never recorded, or was recorded against the wrong owner.

## Options

1. **Keep payment orchestration as the headline** and treat reconciliation as a back-office
   feature.
2. **Proof over asserted state**: make the daily, cutoff-based proof the product's purpose, with
   payment orchestration as supporting functionality that creates the movements to be proven.
3. **Full regulatory recordkeeping product**: aim at a specific rule's requirements.

## Decision

Option 2. The direction is that, at an explicit daily cutoff:

- beneficial-owner balances plus named, owned, aging reconciling items equal the bank and
  processor control balances, per custodial account and currency;
- every other difference is a typed break with an owner;
- an independent party can rebuild every owner's balance and the proof from a standardized export
  plus control totals, without Ledgerline's code.

Payment orchestration, settlement and payouts stay as built. They are described as supporting
functionality, not as the headline. Option 3 is rejected because the relevant rule is a proposal
and because the project is an engineering project, not a compliance product
([ADR-0050](0050-regulatory-positioning.md)).

## Consequences

- New planned requirements FR-40 to FR-50 and planned invariants INV-53 to INV-59 describe the
  proof; none is built yet.
- Documentation separates what is built from what is planned, and a test guards against claims
  the project does not make.
- The cutoff and reconciling-item model ([ADR-0047](0047-cutoff-and-reconciling-items.md)), the
  beneficial-ownership model ([ADR-0048](0048-beneficial-ownership-and-titling-evidence.md)) and
  the independent verifier ([ADR-0049](0049-independent-verifier-isolation.md)) follow from this
  decision.
- The correctness oracle of the fault-injection suite is extended with the cutoff proof and then
  the ownership proof, so the proof is checked after every fault.

## Revisit when

- The proof cannot be computed at a useful cost for realistic volumes (measured in the
  performance phase).
- The proposed recordkeeping rule is finalized or withdrawn in a way that changes what a useful
  proof contains.
