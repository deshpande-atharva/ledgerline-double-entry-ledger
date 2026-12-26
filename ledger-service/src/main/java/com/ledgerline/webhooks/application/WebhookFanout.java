package com.ledgerline.webhooks.application;

import com.ledgerline.consumer.EventHandler;
import com.ledgerline.consumer.IncomingEvent;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.RefundStatusChanged;
import com.ledgerline.webhooks.application.WebhookPayloads.PublicEvent;
import com.ledgerline.webhooks.domain.WebhookEndpoint;
import com.ledgerline.webhooks.persistence.WebhookDeliveryRepository;
import com.ledgerline.webhooks.persistence.WebhookEndpointRepository;
import java.util.List;
import java.util.UUID;
import org.springframework.stereotype.Component;

/**
 * Turns payment and payout events into webhook deliveries. It runs inside the consumer's
 * transaction, with the inbox row, so an event creates its deliveries exactly once even when it is
 * delivered again; the unique (endpoint, event) key also keeps a replayed topic from creating a
 * second delivery.
 */
@Component
public class WebhookFanout implements EventHandler {

  public static final String CONSUMER_NAME = "webhooks";
  public static final String GROUP_ID = "ledgerline.webhooks";

  private final WebhookPayloads payloads;
  private final WebhookEndpointRepository endpoints;
  private final WebhookDeliveryRepository deliveries;
  private final WebhookMetrics metrics;
  private final int maxAttempts;

  WebhookFanout(
      WebhookPayloads payloads,
      WebhookEndpointRepository endpoints,
      WebhookDeliveryRepository deliveries,
      WebhookMetrics metrics,
      WebhookSettings settings) {
    this.payloads = payloads;
    this.endpoints = endpoints;
    this.deliveries = deliveries;
    this.metrics = metrics;
    this.maxAttempts = settings.retrySchedule().maxAttempts();
  }

  @Override
  public String consumerName() {
    return CONSUMER_NAME;
  }

  @Override
  public void apply(IncomingEvent incoming) {
    List<PublicEvent> events =
        switch (incoming.event()) {
          case PaymentStatusChanged e -> payloads.render(incoming.eventId(), e);
          case RefundStatusChanged e -> payloads.render(incoming.eventId(), e);
          default -> payloads.render(incoming.eventId(), incoming.event());
        };
    for (PublicEvent event : events) {
      for (WebhookEndpoint endpoint : endpoints.subscribed(event.merchantId(), event.type())) {
        if (deliveries.insertIfAbsent(
            UUID.randomUUID(),
            endpoint.id(),
            event.id(),
            event.type(),
            event.body(),
            maxAttempts)) {
          metrics.created(event.type());
        }
      }
    }
  }
}
