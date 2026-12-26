package com.ledgerline.reconciliation.domain;

import java.util.Objects;

/** Whole-file validation failed: the file is rejected with this reason and stages nothing. */
public class FileRejection extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final RejectReason reason;

  public FileRejection(RejectReason reason, String detail) {
    super(detail);
    this.reason = Objects.requireNonNull(reason, "reason");
  }

  public RejectReason reason() {
    return reason;
  }

  /** The detail, bounded to what a rejected file records. */
  public String detail() {
    String message = getMessage() == null ? reason.name() : getMessage();
    return message.length() > 500 ? message.substring(0, 500) : message;
  }
}
