# ADR-0048: Beneficial-ownership model and titling evidence

- Status: Accepted (direction); implementation pending
- Date: 2026-12-28

## Context

Pooled (omnibus) accounts commingle funds of many owners. An account titled "for the benefit of"
(FBO) indicates that the platform acts as an agent; the title alone does not establish who owns
the funds. Showing whose money is where needs three things: the principals who own the funds, an
indication in the bank's records that the account holds funds as agent, and records that identify
each principal's share. Ledgerline today has customer wallet and merchant payable accounts but no
notion of a custodial bank account, a beneficial owner or evidence about either.

## Options

1. **An `fbo` flag on bank accounts**: simple, but treats a title as proof.
2. **Beneficial owners and custodial accounts with titling evidence as versioned facts**: record
   what is known about each custodial account's titling and each owner, with the time it became
   known and its source.
3. **Leave ownership to an external system** and reconcile only totals.

## Decision

Option 2.

- **Custodial accounts.** A custodial account is a bank account the platform holds for others,
  linked to the ledger's bank cash account it is reconciled against.
- **Beneficial owners.** Each owner of funds in a custodial account is a beneficial owner with a
  ledger account (or several) whose balance is that owner's claim.
- **Titling evidence.** Facts about titling (the account title as the bank records it, the agency
  indication, the source document and its date) are stored as versioned facts with valid time and
  recording time. No fact is a boolean that proves ownership; the proof reports which evidence it
  relied on.
- **Platform-owned funds.** Funds that belong to the platform (fees earned, platform float) are
  kept in separate accounts and never counted as owner funds.
- **Daily ownership proof.** Per custodial account and currency at the cutoff: the sum of owner
  balances plus platform-owned funds in the account, plus reconciling items, equals the bank
  control balance ([ADR-0047](0047-cutoff-and-reconciling-items.md)).

## Consequences

- Planned requirements for owners, custodial accounts, titling evidence, the ownership proof and
  the standardized export; planned invariants for ownership proof and separation of platform
  funds.
- Existing wallet and merchant accounts become owner accounts by mapping, not by migration of
  their history.
- The project still claims nothing about deposit insurance or any rule
  ([ADR-0050](0050-regulatory-positioning.md)).

## Revisit when

- The proposed recordkeeping rule is finalized with record formats that differ from this model.
- A sub-ledger per owner proves too costly at volume.
