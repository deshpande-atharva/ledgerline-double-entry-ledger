package com.ledgerline.approvals.domain;

/** Error codes of the approvals module. */
public enum ApprovalErrorCode {
  APPROVAL_REQUEST_NOT_FOUND,
  INVALID_APPROVAL_REQUEST,
  APPROVAL_REQUEST_EXISTS,
  APPROVAL_REQUEST_DECIDED,
  APPROVAL_REQUEST_EXPIRED,
  SELF_APPROVAL_FORBIDDEN
}
