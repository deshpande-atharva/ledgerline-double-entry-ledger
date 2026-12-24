package com.ledgerline.activity;

import com.ledgerline.consumer.EventHandler;
import com.ledgerline.consumer.IncomingEvent;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.RefundStatusChanged;
import java.util.Optional;
import java.util.UUID;

/**
 * Builds one version of the merchant activity projection from payment events, which reach it in
 * payment version order.
 */
class MerchantActivityHandler implements EventHandler {

  private final int version;
  private final MerchantActivityRepository repository;

  MerchantActivityHandler(int version, MerchantActivityRepository repository) {
    this.version = version;
    this.repository = repository;
  }

  static String consumerName(int version) {
    return "merchant-activity-v" + version;
  }

  static String groupId(int version) {
    return "ledgerline." + consumerName(version);
  }

  int version() {
    return version;
  }

  @Override
  public String consumerName() {
    return consumerName(version);
  }

  @Override
  public void apply(IncomingEvent incoming) {
    switch (incoming.event()) {
      case PaymentStatusChanged e -> repository.insert(version, item(incoming, e));
      case RefundStatusChanged e -> repository.insert(version, item(incoming, e));
      default -> {
        // Other event types on the topic are not part of this projection.
      }
    }
  }

  private static ActivityItem item(IncomingEvent incoming, PaymentStatusChanged e) {
    return new ActivityItem(
        incoming.eventId(),
        UUID.fromString(e.getMerchantId()),
        UUID.fromString(e.getLedgerId()),
        UUID.fromString(e.getPaymentId()),
        incoming.aggregateVersion(),
        "PaymentStatusChanged",
        Optional.empty(),
        Optional.empty(),
        Optional.ofNullable(e.getFromStatus()),
        e.getToStatus(),
        e.getCause(),
        e.getMethod(),
        e.getAmountMinor(),
        Optional.ofNullable(e.getCapturedAmountMinor()),
        Optional.ofNullable(e.getFeeMinor()),
        Optional.empty(),
        e.getRefunds().getSucceededMinor(),
        e.getCurrency(),
        e.getEnvelope().getOccurredAt());
  }

  private static ActivityItem item(IncomingEvent incoming, RefundStatusChanged e) {
    UUID payment = UUID.fromString(e.getPaymentId());
    return new ActivityItem(
        incoming.eventId(),
        UUID.fromString(e.getMerchantId()),
        UUID.fromString(e.getLedgerId()),
        payment,
        incoming.aggregateVersion(),
        "RefundStatusChanged",
        Optional.of(UUID.fromString(e.getRefundId())),
        Optional.of(e.getRefundStatus()),
        Optional.of(e.getFromPaymentStatus()),
        e.getPaymentStatus(),
        e.getCause(),
        e.getMethod(),
        e.getPaymentAmountMinor(),
        Optional.ofNullable(e.getCapturedAmountMinor()),
        Optional.ofNullable(e.getFeeMinor()),
        Optional.of(e.getAmountMinor()),
        e.getRefunds().getSucceededMinor(),
        e.getCurrency(),
        e.getEnvelope().getOccurredAt());
  }
}
