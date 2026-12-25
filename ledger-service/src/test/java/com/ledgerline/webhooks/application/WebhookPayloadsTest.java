package com.ledgerline.webhooks.application;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.Mockito.mock;
import static org.mockito.Mockito.when;

import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.RefundStatusChanged;
import com.ledgerline.events.v1.RefundsSummary;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import com.ledgerline.webhooks.application.WebhookPayloads.PublicEvent;
import com.ledgerline.webhooks.domain.WebhookEventType;
import java.nio.file.Path;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

class WebhookPayloadsTest {

  private static final String PAYMENT = "77777777-7777-7777-7777-777777777777";
  private static final String MERCHANT = "88888888-8888-8888-8888-888888888888";
  private static final String LEDGER = "22222222-2222-2222-2222-222222222222";
  private static final Instant OCCURRED = Instant.parse("2026-12-01T10:00:00.123456Z");
  private static final JsonMapper JSON = JsonMapper.builder().build();

  private WebhookPayloads payloads;

  @BeforeEach
  void setUp() {
    LedgerQueryService ledger = mock(LedgerQueryService.class);
    when(ledger.currency(any()))
        .thenAnswer(i -> {
          CurrencyCode code = i.getArgument(0);
          int exponent =
              switch (code.value()) {
                case "JPY" -> 0;
                case "KWD" -> 3;
                default -> 2;
              };
          return Optional.of(new CurrencyUnit(code, exponent));
        });
    payloads = new WebhookPayloads(ledger);
  }

  @ParameterizedTest
  @CsvSource({
    "AUTHORIZING, AUTHORIZED, payment.authorized",
    "CAPTURING, CAPTURED, payment.captured",
    "AUTHORIZED, CAPTURED, payment.captured",
    "CANCELING, CANCELED, payment.canceled",
    "AUTHORIZING, DECLINED, payment.declined",
    "AUTH_UNKNOWN, FAILED, payment.failed",
    "AUTHORIZED, EXPIRED, payment.expired"
  })
  void paymentStatusesMapToPublicTypes(String from, String to, String type) throws Exception {
    UUID internal = UUID.randomUUID();
    List<PublicEvent> events = payloads.render(internal, payment(from, to));
    assertThat(events)
        .singleElement()
        .satisfies(e -> {
          assertThat(e.type().wireName()).isEqualTo(type);
          assertThat(e.id()).isEqualTo(WebhookPayloads.publicEventId(internal, e.type()));
          assertThat(e.merchantId()).isEqualTo(UUID.fromString(MERCHANT));
        });
    JsonNode body = JSON.readTree(events.getFirst().body());
    assertThat(body.get("type").asString()).isEqualTo(type);
    assertThat(body.get("api_version").asString()).isEqualTo("2026-12-01");
    assertThat(body.get("aggregate_version").asLong()).isEqualTo(7);
    assertThat(body.get("created").asString()).isEqualTo("2026-12-01T10:00:00.123456Z");
    JsonNode object = body.get("data").get("object");
    assertThat(object.get("amount").asString()).isEqualTo("12.34");
    assertThat(object.get("amount_minor").asLong()).isEqualTo(1234);
    assertThat(object.get("status").asString()).isEqualTo(to);
    SchemaContract.assertValid(events.getFirst());
  }

  @ParameterizedTest
  @CsvSource({
    "CAPTURING, CAPTURING",
    "CREATED, AUTHORIZING",
    "AUTHORIZED, CAPTURING",
    "CAPTURING, CAPTURE_UNKNOWN",
    "AUTHORIZED, CANCELING"
  })
  void nonPublicChangesProduceNoEvent(String from, String to) {
    assertThat(payloads.render(UUID.randomUUID(), payment(from, to))).isEmpty();
  }

  @Test
  void aSuccessfulPartialRefundProducesARefundAndAPaymentEvent() throws Exception {
    UUID internal = UUID.randomUUID();
    List<PublicEvent> events =
        payloads.render(internal, refund("SUCCEEDED", "CAPTURED", "PARTIALLY_REFUNDED", "KWD"));
    assertThat(events)
        .extracting(PublicEvent::type)
        .containsExactly(
            WebhookEventType.REFUND_SUCCEEDED, WebhookEventType.PAYMENT_PARTIALLY_REFUNDED);
    assertThat(events.get(0).id()).isNotEqualTo(events.get(1).id());
    JsonNode refund = JSON.readTree(events.get(0).body()).get("data").get("object");
    assertThat(refund.get("amount").asString()).isEqualTo("0.250");
    assertThat(refund.get("payment").get("refunded_amount").asString()).isEqualTo("0.250");
    assertThat(refund.get("payment").get("fee").asString()).isEqualTo("0.029");
    assertThat(refund.get("created").asString()).isEqualTo("2026-12-01T09:59:59.500Z");
    for (PublicEvent e : events) {
      SchemaContract.assertValid(e);
    }
  }

  @Test
  void aRefundThatCompletesThePaymentProducesPaymentRefunded() {
    List<PublicEvent> events =
        payloads.render(
            UUID.randomUUID(), refund("SUCCEEDED", "PARTIALLY_REFUNDED", "REFUNDED", "USD"));
    assertThat(events)
        .extracting(PublicEvent::type)
        .containsExactly(WebhookEventType.REFUND_SUCCEEDED, WebhookEventType.PAYMENT_REFUNDED);
    events.forEach(SchemaContract::assertValid);
  }

  @Test
  void aFailedRefundProducesOnlyARefundEvent() {
    List<PublicEvent> events =
        payloads.render(UUID.randomUUID(), refund("FAILED", "CAPTURED", "CAPTURED", "JPY"));
    assertThat(events)
        .extracting(PublicEvent::type)
        .containsExactly(WebhookEventType.REFUND_FAILED);
    events.forEach(SchemaContract::assertValid);
  }

  @Test
  void aRefundStillProcessingProducesNoEvent() {
    assertThat(
            payloads.render(UUID.randomUUID(), refund("PROCESSING", "CAPTURED", "CAPTURED", "USD")))
        .isEmpty();
  }

  @Test
  void renderingIsDeterministic() {
    UUID internal = UUID.randomUUID();
    assertThat(payloads.render(internal, payment("CAPTURING", "CAPTURED")))
        .isEqualTo(payloads.render(internal, payment("CAPTURING", "CAPTURED")));
  }

  @Test
  void aPingValidates() {
    PublicEvent ping =
        payloads.ping(
            UUID.randomUUID(), UUID.randomUUID(), UUID.randomUUID(), UUID.randomUUID(), OCCURRED);
    assertThat(ping.type()).isEqualTo(WebhookEventType.WEBHOOK_PING);
    SchemaContract.assertValid(ping);
  }

  @Test
  void noPayloadCarriesInternalIdentifiers() {
    List<PublicEvent> events = new ArrayList<>();
    events.addAll(payloads.render(UUID.randomUUID(), payment("CAPTURING", "CAPTURED")));
    events.addAll(
        payloads.render(UUID.randomUUID(), refund("SUCCEEDED", "CAPTURED", "REFUNDED", "USD")));
    for (PublicEvent e : events) {
      SchemaContract.assertNoForbiddenContent(e.body());
    }
  }

  private static EventEnvelope envelope(String type) {
    return EventEnvelope.newBuilder()
        .setEventId(UUID.randomUUID().toString())
        .setEventType(type)
        .setSchemaVersion(2)
        .setOccurredAt(OCCURRED)
        .setRecordedAt(OCCURRED)
        .setAggregateType("payment")
        .setAggregateId(PAYMENT)
        .setAggregateVersion(7)
        .setLedgerId(LEDGER)
        .setCorrelationId("corr-1")
        .setProducer("ledger-service")
        .build();
  }

  static PaymentStatusChanged payment(String from, String to) {
    return PaymentStatusChanged.newBuilder()
        .setEnvelope(envelope("PaymentStatusChanged"))
        .setPaymentId(PAYMENT)
        .setLedgerId(LEDGER)
        .setMerchantId(MERCHANT)
        .setMethod("CARD")
        .setFromStatus(from)
        .setToStatus(to)
        .setCause("PROCESSOR_RESPONSE")
        .setAmountMinor(1234)
        .setCurrency("USD")
        .setCapturedAmountMinor(to.equals("CAPTURED") ? 1234L : null)
        .setFeeMinor(to.equals("CAPTURED") ? 66L : null)
        .setProcessorIntegrationCode("SIM-A")
        .setAttemptId(SchemaContract.ATTEMPT_ID)
        .setPrincipal(SchemaContract.PRINCIPAL)
        .setRefunds(
            RefundsSummary.newBuilder()
                .setCount(0)
                .setSucceededMinor(0)
                .setReservedMinor(0)
                .build())
        .setPaymentCreatedAt(Instant.parse("2026-12-01T09:59:58Z"))
        .setExternalReference("order-42")
        .build();
  }

  static RefundStatusChanged refund(
      String status, String fromPayment, String payment, String currency) {
    long amount = 250;
    long succeeded = status.equals("SUCCEEDED") ? (payment.equals("REFUNDED") ? 1000 : 250) : 0;
    return RefundStatusChanged.newBuilder()
        .setEnvelope(envelope("RefundStatusChanged"))
        .setRefundId(UUID.randomUUID().toString())
        .setPaymentId(PAYMENT)
        .setLedgerId(LEDGER)
        .setMerchantId(MERCHANT)
        .setMethod("WALLET")
        .setRefundStatus(status)
        .setAmountMinor(amount)
        .setPaymentAmountMinor(1000)
        .setCurrency(currency)
        .setReason("customer request")
        .setRefundTransactionId(status.equals("SUCCEEDED") ? UUID.randomUUID().toString() : null)
        .setFromPaymentStatus(fromPayment)
        .setPaymentStatus(payment)
        .setCause("REFUND_" + status)
        .setCapturedAmountMinor(1000L)
        .setFeeMinor(29L)
        .setProcessorIntegrationCode("SIM-B")
        .setAttemptId(SchemaContract.ATTEMPT_ID)
        .setPrincipal(SchemaContract.PRINCIPAL)
        .setRefunds(
            RefundsSummary.newBuilder()
                .setCount(1)
                .setSucceededMinor(succeeded)
                .setReservedMinor(0)
                .build())
        .setPaymentCreatedAt(Instant.parse("2026-12-01T09:59:58Z"))
        .setExternalReference(null)
        .setRefundCreatedAt(Instant.parse("2026-12-01T09:59:59.5Z"))
        .build();
  }

  /** Validation of public payloads against the published JSON Schemas. */
  static final class SchemaContract {

    static final String ATTEMPT_ID = "99999999-9999-9999-9999-999999999999";
    static final String PRINCIPAL = "33333333-3333-3333-3333-333333333333";

    private static final Map<String, com.networknt.schema.Schema> SCHEMAS = load();

    private static Map<String, com.networknt.schema.Schema> load() {
      Path dir = Path.of(System.getProperty("ledgerline.webhook.schemas"));
      com.networknt.schema.SchemaRegistry registry =
          com.networknt.schema.SchemaRegistry.withDefaultDialect(
              com.networknt.schema.SpecificationVersion.DRAFT_2020_12);
      Map<String, com.networknt.schema.Schema> schemas = new java.util.HashMap<>();
      for (String name : List.of("payment-event", "refund-event", "ping-event")) {
        try (var in = java.nio.file.Files.newInputStream(dir.resolve(name + ".schema.json"))) {
          schemas.put(name, registry.getSchema(in));
        } catch (java.io.IOException e) {
          throw new java.io.UncheckedIOException(e);
        }
      }
      return schemas;
    }

    static void assertValid(PublicEvent event) {
      String schema =
          switch (event.type()) {
            case REFUND_SUCCEEDED, REFUND_FAILED -> "refund-event";
            case WEBHOOK_PING -> "ping-event";
            default -> "payment-event";
          };
      var errors =
          SCHEMAS.get(schema).validate(event.body(), com.networknt.schema.InputFormat.JSON);
      assertThat(errors).as("%s against %s: %s", event.type(), schema, event.body()).isEmpty();
      assertNoForbiddenContent(event.body());
    }

    static void assertNoForbiddenContent(String body) {
      assertThat(body)
          .doesNotContain(ATTEMPT_ID)
          .doesNotContain(PRINCIPAL)
          .doesNotContain("SIM-A")
          .doesNotContain("SIM-B")
          .doesNotContain("pay_")
          .doesNotContain("processor")
          .doesNotContain("account")
          .doesNotContain("api_key")
          .doesNotContain("callback")
          .doesNotContain("principal")
          .doesNotContain("card_token");
    }
  }
}
