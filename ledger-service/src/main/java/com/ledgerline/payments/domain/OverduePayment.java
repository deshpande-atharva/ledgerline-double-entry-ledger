package com.ledgerline.payments.domain;

import java.time.Instant;

/**
 * A payment that has been in flight since before the recovery threshold.
 *
 * @param escalated whether it has also been in flight since before the escalation threshold
 */
public record OverduePayment(String paymentId, String status, Instant since, boolean escalated) {

  /**
   * The review reason: {@code ESCALATED} past the escalation threshold, otherwise {@code OVERDUE}.
   */
  public String reason() {
    return escalated ? ReviewSeverity.ESCALATED : ReviewSeverity.OVERDUE;
  }
}
