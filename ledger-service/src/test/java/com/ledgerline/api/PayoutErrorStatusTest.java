package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payouts.domain.PayoutErrorCode;
import org.junit.jupiter.api.Test;
import org.springframework.http.HttpStatus;

class PayoutErrorStatusTest {

  @Test
  void anUnfundedPayoutIsAConflictAndAnInconsistentOneAServerError() {
    assertThat(PayoutController.statusOf(PayoutErrorCode.INSUFFICIENT_MERCHANT_BALANCE))
        .isEqualTo(HttpStatus.CONFLICT);
    assertThat(PayoutController.statusOf(PayoutErrorCode.PAYOUT_INTEGRITY_VIOLATION))
        .isEqualTo(HttpStatus.INTERNAL_SERVER_ERROR);
    assertThat(PayoutController.statusOf(PayoutErrorCode.PAYOUT_INCIDENT_NOT_FOUND))
        .isEqualTo(HttpStatus.NOT_FOUND);
  }
}
