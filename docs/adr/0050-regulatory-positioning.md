# ADR-0050: Regulatory positioning: proposed versus current requirements

- Status: Accepted (direction); implementation pending
- Date: 2026-12-28

## Context

The ownership proof ([ADR-0048](0048-beneficial-ownership-and-titling-evidence.md)) touches an
area where regulators have been active. The FDIC published a proposed rule on recordkeeping for
custodial accounts with transactional features (89 FR 80135, proposed 12 CFR Part 375, RIN
3064-AG07). It is a proposal; no final rule exists. The 2024 joint statement by the federal
banking agencies on bank arrangements with third parties that deliver deposit products described
risks and practices and created no new requirements. Pass-through deposit insurance depends on
ownership by the principals, an indication of the agency relationship in the bank's records and
records that identify the principals; an account title alone does not establish any of these.

## Options

1. **Claim alignment with a rule** and describe the project as meeting it.
2. **Engineering-led positioning**: design records and proofs with the shape of the proposal in
   mind, cite it as proposed, and claim nothing.
3. **Ignore regulation** entirely.

## Decision

Option 2.

- Documentation cites the rule as proposed, with its identifiers, and never as a requirement.
- No document states or implies regulatory compliance, deposit insurance coverage or production
  use. `DocumentationClaimsTest` guards the public documents.
- Terminology follows the domain: "FBO" is titling, not ownership; pooled or omnibus describes
  commingling; an ACH return is not an ACH reversal.

## Consequences

- If the rule is finalized, the gap between it and the model is assessed and recorded; nothing is
  claimed until then, and not after either without independent review.
- Planned work may use the proposal's structure (records identifying principals, reconciliation
  of records with bank balances) as a design reference.

## Revisit when

- The proposed rule is finalized, changed or withdrawn.
