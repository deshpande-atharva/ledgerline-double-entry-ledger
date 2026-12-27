package com.ledgerline.approvals.domain;

/**
 * The lifecycle of an approval request. A PROPOSED request is approved, rejected, or expires;
 * approving executes the action in the same transaction, so APPROVED is never a committed state and
 * an approved request is EXECUTED. REJECTED, EXPIRED and EXECUTED are final.
 */
public enum ApprovalStatus {
  PROPOSED,
  APPROVED,
  REJECTED,
  EXPIRED,
  EXECUTED;

  public boolean terminal() {
    return this == REJECTED || this == EXPIRED || this == EXECUTED;
  }
}
