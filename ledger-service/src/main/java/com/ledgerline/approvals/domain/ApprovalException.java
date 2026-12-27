package com.ledgerline.approvals.domain;

import java.util.Objects;

/** A violated approval rule, with its error code. */
public class ApprovalException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final ApprovalErrorCode code;

  public ApprovalException(ApprovalErrorCode code, String message) {
    super(message);
    this.code = Objects.requireNonNull(code, "code");
  }

  public ApprovalErrorCode code() {
    return code;
  }
}
