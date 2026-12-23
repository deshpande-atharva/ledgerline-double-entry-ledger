package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payments.domain.ProcessorId;
import io.github.resilience4j.circuitbreaker.CircuitBreaker;
import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

/**
 * Status inquiries have their own circuit breaker: an open operation breaker does not stop unknown
 * outcomes from being resolved, and an open inquiry breaker defers resolution without recording
 * attempts or turning to another processor.
 */
class PaymentInquiryBreakerIT extends PaymentsApiTest {

  @Test
  void unknownPaymentsResolveWhileTheOperationCircuitIsOpen() {
    PaymentFixture f = fixture(0, "0.00", null);
    ProcessorId simA = new ProcessorId(f.simA());
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_AFTER, 4);
    List<UUID> unknown = new ArrayList<>();
    for (int i = 0; i < 4; i++) {
      Response created =
          createPayment(
              UUID.randomUUID().toString(),
              cardPayment(f.merchantId(), "5.00", "tok_visa_ok", "MANUAL"));
      assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
      unknown.add(id(created));
    }
    assertThat(processorClient.circuitState(simA)).isEqualTo(CircuitBreaker.State.OPEN);
    assertThat(processorClient.inquiryCircuitState(simA)).isEqualTo(CircuitBreaker.State.CLOSED);

    for (UUID paymentId : unknown) {
      JsonNode resolved = awaitStatus(paymentId, "AUTHORIZED", Duration.ofSeconds(15));
      assertThat(resolved.path("processorId").asString()).isEqualTo(f.simA().toString());
      String processorKey =
          resolved.path("attempts").get(0).path("processorIdempotencyKey").asString();
      assertThat(SIM_B.engine().receivedWithKey(processorKey)).isZero();
    }
    assertThat(processorClient.circuitState(simA)).isEqualTo(CircuitBreaker.State.OPEN);
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(4);
  }

  @Test
  void anOpenInquiryCircuitDefersResolutionUntilItRecovers() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    ProcessorId simA = new ProcessorId(f.simA());
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_AFTER, 1);
    SIM_A.engine().script(Operation.INQUIRY, FaultMode.ERROR_BEFORE, 4);
    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            cardPayment(f.merchantId(), "8.00", "tok_visa_ok", "MANUAL"));
    UUID paymentId = id(created);
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");

    long deadline = System.nanoTime() + Duration.ofSeconds(10).toNanos();
    while (processorClient.inquiryCircuitState(simA) != CircuitBreaker.State.OPEN
        && System.nanoTime() < deadline) {
      jobs.resolveDue();
      Thread.sleep(50);
    }
    assertThat(processorClient.inquiryCircuitState(simA)).isEqualTo(CircuitBreaker.State.OPEN);
    assertThat(SIM_A.engine().received(Operation.INQUIRY)).isEqualTo(4);
    int attempts = payment(paymentId).path("attempts").size();

    Thread.sleep(600);
    jobs.resolveDue();
    JsonNode deferred = payment(paymentId);
    assertThat(deferred.path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    assertThat(deferred.path("attempts").size()).isEqualTo(attempts);
    assertThat(SIM_A.engine().received(Operation.INQUIRY)).isEqualTo(4);
    for (JsonNode attempt : deferred.path("attempts")) {
      assertThat(attempt.path("errorClass").asString()).isNotEqualTo("CIRCUIT_OPEN");
    }

    JsonNode resolved = awaitStatus(paymentId, "AUTHORIZED", Duration.ofSeconds(15));
    assertThat(resolved.path("processorId").asString()).isEqualTo(f.simA().toString());
    assertThat(SIM_A.engine().received(Operation.INQUIRY)).isEqualTo(5);
    assertThat(SIM_B.engine().received(Operation.INQUIRY)).isZero();
    assertThat(processorClient.inquiryCircuitState(simA)).isEqualTo(CircuitBreaker.State.CLOSED);
  }
}
