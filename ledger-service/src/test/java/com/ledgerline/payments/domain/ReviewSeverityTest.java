package com.ledgerline.payments.domain;

import static org.assertj.core.api.Assertions.assertThat;

import org.junit.jupiter.api.Test;

class ReviewSeverityTest {

  @Test
  void severitiesFollowTheReviewItemKind() {
    assertThat(ReviewSeverity.of("callback_needs_review", "CONFLICT"))
        .isEqualTo(ReviewSeverity.CRITICAL);
    assertThat(ReviewSeverity.of("callback_needs_review", "UNMATCHED"))
        .isEqualTo(ReviewSeverity.HIGH);
    assertThat(ReviewSeverity.of("callback_needs_review", "PENDING"))
        .isEqualTo(ReviewSeverity.MEDIUM);
    assertThat(ReviewSeverity.of("fence_not_confirmed", null)).isEqualTo(ReviewSeverity.HIGH);
    assertThat(ReviewSeverity.of("payment_in_flight_overdue", null))
        .isEqualTo(ReviewSeverity.MEDIUM);
    assertThat(ReviewSeverity.of("payment_in_flight_overdue", "OVERDUE"))
        .isEqualTo(ReviewSeverity.MEDIUM);
    assertThat(ReviewSeverity.of("payment_in_flight_overdue", "ESCALATED"))
        .isEqualTo(ReviewSeverity.HIGH);
  }
}
