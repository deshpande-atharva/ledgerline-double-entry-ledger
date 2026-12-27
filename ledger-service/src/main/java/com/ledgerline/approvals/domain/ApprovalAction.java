package com.ledgerline.approvals.domain;

/**
 * What an approval request does once approved: post an ADJUSTMENT (which may touch protected
 * accounts), post the ADJUSTMENT that writes off a bank statement break, or match the line of an
 * ambiguous break to one of its candidates.
 */
public enum ApprovalAction {
  ADJUSTMENT,
  WRITE_OFF,
  MANUAL_MATCH
}
