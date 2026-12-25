package com.ledgerline.webhooks.application;

import com.ledgerline.payments.application.ReviewItemSource;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.webhooks.domain.UnrecordedDelivery;
import com.ledgerline.webhooks.persistence.WebhookDeliveryRepository;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Webhook conditions that need a person: deliveries failed at claim time because their last attempt
 * was sent but never recorded. Whether the receiver got that request is unknown, so each is a
 * CRITICAL review item until it is redelivered.
 */
@Component
public class WebhookReviewItems implements ReviewItemSource {

  private final WebhookDeliveryRepository deliveries;

  WebhookReviewItems(WebhookDeliveryRepository deliveries) {
    this.deliveries = deliveries;
  }

  @Override
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Map<ReviewSeverity, Long> reviewItemCounts() {
    return Map.of(ReviewSeverity.CRITICAL, deliveries.countUnrecorded());
  }

  /** The ledger's deliveries failed with an unrecorded last attempt, in the caller's snapshot. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<UnrecordedDelivery> unrecordedDeliveries(UUID ledgerId, int limit) {
    return deliveries.unrecorded(ledgerId, limit);
  }
}
