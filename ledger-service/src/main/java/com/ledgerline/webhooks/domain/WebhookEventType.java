package com.ledgerline.webhooks.domain;

import java.util.Arrays;
import java.util.Optional;

/** The public event types of the webhook contract, by their wire names. */
public enum WebhookEventType {
  PAYMENT_AUTHORIZED("payment.authorized"),
  PAYMENT_CAPTURED("payment.captured"),
  PAYMENT_CANCELED("payment.canceled"),
  PAYMENT_DECLINED("payment.declined"),
  PAYMENT_FAILED("payment.failed"),
  PAYMENT_EXPIRED("payment.expired"),
  PAYMENT_REFUNDED("payment.refunded"),
  PAYMENT_PARTIALLY_REFUNDED("payment.partially_refunded"),
  REFUND_SUCCEEDED("refund.succeeded"),
  REFUND_FAILED("refund.failed"),
  PAYOUT_CREATED("payout.created"),
  PAYOUT_PAID("payout.paid"),
  PAYOUT_RETURNED("payout.returned"),
  PAYOUT_CANCELED("payout.canceled"),
  WEBHOOK_PING("webhook.ping");

  private final String wireName;

  WebhookEventType(String wireName) {
    this.wireName = wireName;
  }

  public String wireName() {
    return wireName;
  }

  /** Whether an endpoint may subscribe to this type; pings go to an endpoint only on request. */
  public boolean subscribable() {
    return this != WEBHOOK_PING;
  }

  public static Optional<WebhookEventType> fromWireName(String name) {
    return Arrays.stream(values()).filter(t -> t.wireName.equals(name)).findFirst();
  }

  /** The payment event type a payment reaching {@code status} publishes, if any. */
  public static Optional<WebhookEventType> forPaymentStatus(String status) {
    return Optional.ofNullable(
        switch (status) {
          case "AUTHORIZED" -> PAYMENT_AUTHORIZED;
          case "CAPTURED" -> PAYMENT_CAPTURED;
          case "CANCELED" -> PAYMENT_CANCELED;
          case "DECLINED" -> PAYMENT_DECLINED;
          case "FAILED" -> PAYMENT_FAILED;
          case "EXPIRED" -> PAYMENT_EXPIRED;
          case "REFUNDED" -> PAYMENT_REFUNDED;
          case "PARTIALLY_REFUNDED" -> PAYMENT_PARTIALLY_REFUNDED;
          default -> null;
        });
  }

  /** The refund event type a refund reaching {@code status} publishes, if any. */
  public static Optional<WebhookEventType> forRefundStatus(String status) {
    return Optional.ofNullable(
        switch (status) {
          case "SUCCEEDED" -> REFUND_SUCCEEDED;
          case "FAILED" -> REFUND_FAILED;
          default -> null;
        });
  }
}
