package com.ledgerline.webhooks.application;

import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.RefundStatusChanged;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import com.ledgerline.shared.money.Money;
import com.ledgerline.webhooks.domain.WebhookEventType;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.stereotype.Component;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * Renders internal payment events into public webhook events. The public body is a contract of its
 * own, versioned by {@link #API_VERSION}: it carries a merchant-facing snapshot of the payment or
 * refund, and never processor keys, internal account ids, API key ids or processor callback data.
 *
 * <p>A public event's id is derived from the internal event id and the public type, so rendering
 * the same internal event again, for instance while the topic is replayed, gives the same id.
 */
@Component
public class WebhookPayloads {

  public static final String API_VERSION = "2026-12-01";

  /** One public event: its id, type and exact body. */
  public record PublicEvent(
      UUID id, WebhookEventType type, UUID merchantId, UUID ledgerId, String body) {}

  private final JsonMapper json = JsonMapper.builder().build();
  private final LedgerQueryService ledger;

  WebhookPayloads(LedgerQueryService ledger) {
    this.ledger = ledger;
  }

  public static UUID publicEventId(UUID internalEventId, WebhookEventType type) {
    return UUID.nameUUIDFromBytes(
        (internalEventId + ":" + type.wireName()).getBytes(StandardCharsets.UTF_8));
  }

  /** The public events of a payment status change: one if the status changed to a public one. */
  public List<PublicEvent> render(UUID internalEventId, PaymentStatusChanged e) {
    if (e.getToStatus().equals(e.getFromStatus())) {
      return List.of();
    }
    Optional<WebhookEventType> type = WebhookEventType.forPaymentStatus(e.getToStatus());
    if (type.isEmpty()) {
      return List.of();
    }
    ObjectNode payment =
        payment(
            e.getPaymentId(),
            e.getMerchantId(),
            e.getMethod(),
            e.getToStatus(),
            e.getAmountMinor(),
            e.getCapturedAmountMinor(),
            e.getRefunds().getSucceededMinor(),
            e.getFeeMinor(),
            e.getCurrency(),
            e.getExternalReference(),
            e.getPaymentCreatedAt(),
            e.getEnvelope().getOccurredAt());
    return List.of(
        event(
            internalEventId,
            type.get(),
            e.getMerchantId(),
            e.getLedgerId(),
            e.getEnvelope().getOccurredAt(),
            e.getEnvelope().getAggregateVersion(),
            payment));
  }

  /**
   * The public events of a refund change: a refund event when the refund reached an outcome, and a
   * payment event when the refund changed the payment to refunded or partially refunded.
   */
  public List<PublicEvent> render(UUID internalEventId, RefundStatusChanged e) {
    List<PublicEvent> events = new ArrayList<>();
    Instant occurred = e.getEnvelope().getOccurredAt();
    long version = e.getEnvelope().getAggregateVersion();
    ObjectNode payment =
        payment(
            e.getPaymentId(),
            e.getMerchantId(),
            e.getMethod(),
            e.getPaymentStatus(),
            e.getPaymentAmountMinor(),
            e.getCapturedAmountMinor(),
            e.getRefunds().getSucceededMinor(),
            e.getFeeMinor(),
            e.getCurrency(),
            e.getExternalReference(),
            e.getPaymentCreatedAt(),
            occurred);
    WebhookEventType.forRefundStatus(e.getRefundStatus())
        .ifPresent(type -> {
          CurrencyUnit unit = unit(e.getCurrency());
          ObjectNode refund = json.createObjectNode();
          refund.put("object", "refund");
          refund.put("id", e.getRefundId());
          refund.put("payment_id", e.getPaymentId());
          refund.put("merchant_id", e.getMerchantId());
          refund.put("status", e.getRefundStatus());
          money(refund, "amount", e.getAmountMinor(), unit);
          refund.put("currency", e.getCurrency());
          refund.put("reason", e.getReason());
          timestamp(refund, "created", e.getRefundCreatedAt());
          timestamp(refund, "updated", occurred);
          refund.set("payment", payment);
          events.add(
              event(
                  internalEventId,
                  type,
                  e.getMerchantId(),
                  e.getLedgerId(),
                  occurred,
                  version,
                  refund));
        });
    if (!e.getPaymentStatus().equals(e.getFromPaymentStatus())) {
      WebhookEventType.forPaymentStatus(e.getPaymentStatus())
          .filter(t ->
              t == WebhookEventType.PAYMENT_REFUNDED
                  || t == WebhookEventType.PAYMENT_PARTIALLY_REFUNDED)
          .ifPresent(type ->
              events.add(
                  event(
                      internalEventId,
                      type,
                      e.getMerchantId(),
                      e.getLedgerId(),
                      occurred,
                      version,
                      payment.deepCopy())));
    }
    return events;
  }

  /** A {@code webhook.ping} event for an endpoint, sent only on request. */
  public PublicEvent ping(
      UUID eventId, UUID endpointId, UUID merchantId, UUID ledgerId, Instant at) {
    ObjectNode endpoint = json.createObjectNode();
    endpoint.put("object", "webhook_endpoint");
    endpoint.put("id", endpointId.toString());
    endpoint.put("merchant_id", merchantId.toString());
    return new PublicEvent(
        eventId,
        WebhookEventType.WEBHOOK_PING,
        merchantId,
        ledgerId,
        body(eventId, WebhookEventType.WEBHOOK_PING, at, 0, endpoint));
  }

  private PublicEvent event(
      UUID internalEventId,
      WebhookEventType type,
      String merchantId,
      String ledgerId,
      Instant occurred,
      long aggregateVersion,
      ObjectNode object) {
    UUID id = publicEventId(internalEventId, type);
    return new PublicEvent(
        id,
        type,
        UUID.fromString(merchantId),
        UUID.fromString(ledgerId),
        body(id, type, occurred, aggregateVersion, object));
  }

  private String body(
      UUID id, WebhookEventType type, Instant created, long aggregateVersion, ObjectNode object) {
    ObjectNode root = json.createObjectNode();
    root.put("id", id.toString());
    root.put("type", type.wireName());
    root.put("api_version", API_VERSION);
    timestamp(root, "created", created);
    root.put("aggregate_version", aggregateVersion);
    root.putObject("data").set("object", object);
    return json.writeValueAsString(root);
  }

  private ObjectNode payment(
      String paymentId,
      String merchantId,
      String method,
      String status,
      long amountMinor,
      Long capturedMinor,
      long refundedMinor,
      Long feeMinor,
      String currency,
      String externalReference,
      Instant created,
      Instant updated) {
    CurrencyUnit unit = unit(currency);
    ObjectNode payment = json.createObjectNode();
    payment.put("object", "payment");
    payment.put("id", paymentId);
    payment.put("merchant_id", merchantId);
    payment.put("method", method);
    payment.put("status", status);
    money(payment, "amount", amountMinor, unit);
    payment.put("currency", currency);
    money(payment, "captured_amount", capturedMinor, unit);
    money(payment, "refunded_amount", refundedMinor, unit);
    money(payment, "fee", feeMinor, unit);
    if (externalReference == null) {
      payment.putNull("external_reference");
    } else {
      payment.put("external_reference", externalReference);
    }
    timestamp(payment, "created", created);
    timestamp(payment, "updated", updated);
    return payment;
  }

  private CurrencyUnit unit(String currency) {
    CurrencyCode code = CurrencyCode.of(currency);
    return ledger
        .currency(code)
        .orElseThrow(() -> new IllegalStateException("unsupported currency " + currency));
  }

  private static void money(ObjectNode node, String field, Long minor, CurrencyUnit unit) {
    if (minor == null) {
      node.putNull(field);
      node.putNull(field + "_minor");
    } else {
      node.put(field, unit.format(Money.of(minor, unit.code())));
      node.put(field + "_minor", minor.longValue());
    }
  }

  private static void timestamp(ObjectNode node, String field, Instant at) {
    if (at == null) {
      node.putNull(field);
    } else {
      node.put(field, at.truncatedTo(ChronoUnit.MICROS).toString());
    }
  }
}
