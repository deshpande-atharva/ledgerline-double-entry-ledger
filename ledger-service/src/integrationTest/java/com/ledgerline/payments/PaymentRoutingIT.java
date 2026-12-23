package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payments.domain.ProcessorId;
import io.github.resilience4j.circuitbreaker.CircuitBreaker;
import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

/**
 * Routing: new payments avoid a processor whose circuit is open; a payment whose outcome is unknown
 * stays with its processor and is never sent to another.
 */
class PaymentRoutingIT extends PaymentsApiTest {

  @Test
  void newPaymentsAvoidAnOpenCircuitButUnknownPaymentsAreNeverRerouted() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.TIMEOUT_AFTER, 1);
    String unknownKey = key();
    String unknownBody = cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC");
    Response unknown = createPayment(unknownKey, unknownBody);
    assertThat(unknown.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    String processorKey =
        unknown.json().path("attempts").get(0).path("processorIdempotencyKey").asString();

    SIM_A.refuseConnections(true);
    for (int i = 0; i < 3; i++) {
      Response failed =
          createPayment(key(), cardPayment(f.merchantId(), "1.00", "tok_visa_ok", "MANUAL"));
      assertThat(failed.json().path("failureCode").asString()).isEqualTo("PROCESSOR_NOT_REACHED");
    }
    assertThat(processorClient.circuitState(new ProcessorId(f.simA())))
        .isEqualTo(CircuitBreaker.State.OPEN);

    Response routed =
        createPayment(key(), cardPayment(f.merchantId(), "7.00", "tok_visa_ok", "MANUAL"));
    assertThat(routed.status()).as(routed.text()).isEqualTo(201);
    assertThat(routed.json().path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(routed.json().path("processorId").asString()).isEqualTo(f.simB().toString());

    Thread.sleep(200);
    jobs.resolveDue();
    JsonNode stillUnknown = payment(id(unknown));
    assertThat(stillUnknown.path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    assertThat(stillUnknown.path("processorId").asString()).isEqualTo(f.simA().toString());
    JsonNode inquiry = stillUnknown.path("attempts").get(1);
    assertThat(inquiry.path("kind").asString()).isEqualTo("INQUIRY");
    assertThat(inquiry.path("processorId").asString()).isEqualTo(f.simA().toString());
    assertThat(inquiry.path("errorClass").asString()).isEqualTo("CONNECT_FAILED");

    Response replay = createPayment(unknownKey, unknownBody);
    assertThat(replay.status()).isEqualTo(202);
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replay.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    assertThat(SIM_B.engine().receivedWithKey(processorKey)).isZero();
    assertThat(SIM_A.engine().receivedWithKey(processorKey)).isEqualTo(1);
  }

  @Test
  void withEveryProcessorUnavailableThePaymentFailsWith503AndReplaysTheSame() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.refuseConnections(true);
    SIM_B.refuseConnections(true);
    for (int i = 0; i < 4; i++) {
      createPayment(key(), cardPayment(f.merchantId(), "1.00", "tok_visa_ok", "MANUAL"));
    }
    assertThat(processorClient.circuitState(new ProcessorId(f.simA())))
        .isEqualTo(CircuitBreaker.State.OPEN);
    for (int i = 0; i < 4; i++) {
      createPayment(key(), cardPayment(f.merchantId(), "1.00", "tok_visa_ok", "MANUAL"));
    }
    assertThat(processorClient.circuitState(new ProcessorId(f.simB())))
        .isEqualTo(CircuitBreaker.State.OPEN);

    String key = key();
    String body = cardPayment(f.merchantId(), "3.00", "tok_visa_ok", "AUTOMATIC");
    Response unavailable = createPayment(key, body);
    assertThat(unavailable.status()).as(unavailable.text()).isEqualTo(503);
    assertThat(unavailable.code()).isEqualTo("NO_PROCESSOR_AVAILABLE");
    UUID paymentId = UUID.fromString(unavailable.json().path("paymentId").asString());
    JsonNode failed = payment(paymentId);
    assertThat(failed.path("status").asString()).isEqualTo("FAILED");
    assertThat(failed.path("processorId").isNull()).isTrue();
    assertThat(failed.path("attempts")).isEmpty();

    Response replay = createPayment(key, body);
    assertThat(replay.status()).isEqualTo(503);
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replay.json().path("paymentId").asString()).isEqualTo(paymentId.toString());
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
