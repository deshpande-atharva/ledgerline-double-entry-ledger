package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

/**
 * An authorization failed because the processor had no record of it after the settle window is
 * fenced: a cancel under the same key to the same processor, so that a copy of the request still in
 * transit is rejected when it arrives instead of creating an orphan authorization.
 */
class AuthorizationFencingIT extends PaymentsApiTest {

  @Test
  void anAuthorizationArrivingAfterTheFenceIsNeverApplied() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.LATE_ARRIVAL, 1);

    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            cardPayment(f.merchantId(), "12.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    UUID paymentId = id(created);
    String key = created.json().path("attempts").get(0).path("processorIdempotencyKey").asString();

    awaitStatus(paymentId, "FAILED", Duration.ofSeconds(15));
    long deadline = System.nanoTime() + Duration.ofSeconds(15).toNanos();
    while (SIM_A.engine().rejectedAsFenced() + SIM_A.engine().applied(Operation.AUTHORIZE) == 0
        && System.nanoTime() < deadline) {
      jobs.resolveDue();
      Thread.sleep(100);
    }
    assertThat(SIM_A.engine().applied(Operation.AUTHORIZE)).isZero();
    assertThat(SIM_A.engine().openAuthorizations()).isZero();
    assertThat(SIM_A.engine().rejectedAsFenced()).isEqualTo(1);
    assertThat(SIM_A.engine().isFenced(key)).isTrue();
    assertThat(SIM_B.engine().receivedWithKey(key)).isZero();

    JsonNode fenced = awaitFence(paymentId, "DONE", Duration.ofSeconds(10));
    assertThat(fenced.path("failureCode").asString()).isEqualTo("PROCESSOR_NO_RECORD");
    JsonNode after = payment(paymentId);
    assertThat(after.path("status").asString()).isEqualTo("FAILED");
    assertThat(after.path("fenceState").asString()).isEqualTo("DONE");
    List<JsonNode> fences = fences(after);
    assertThat(fences).hasSize(1);
    assertThat(fences.get(0).path("processorIdempotencyKey").asString()).isEqualTo(key);
    assertThat(fences.get(0).path("processorId").asString()).isEqualTo(f.simA().toString());
    assertThat(fences.get(0).path("outcome").asString()).isEqualTo("SUCCEEDED");
    assertThat(
            count(
                "SELECT count(*) FROM ledger.payment_events WHERE payment_id = ?"
                    + " AND cause = 'FENCE_CONFIRMED'",
                paymentId))
        .isEqualTo(1);
  }

  @Test
  void aFenceThatTimesOutIsSentAgainUntilTheProcessorConfirmsIt() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_BEFORE, 1);
    SIM_A.engine().script(Operation.CANCEL, FaultMode.TIMEOUT_AFTER, 1);

    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            cardPayment(f.merchantId(), "4.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    UUID paymentId = id(created);
    String key = created.json().path("attempts").get(0).path("processorIdempotencyKey").asString();

    awaitStatus(paymentId, "FAILED", Duration.ofSeconds(15));
    JsonNode fenced = awaitFence(paymentId, "DONE", Duration.ofSeconds(15));

    List<JsonNode> fences = fences(fenced);
    assertThat(fences).hasSize(2);
    assertThat(fences.get(0).path("outcome").asString()).isEqualTo("UNKNOWN");
    assertThat(fences.get(0).path("errorClass").asString()).isEqualTo("READ_TIMEOUT");
    assertThat(fences.get(1).path("outcome").asString()).isEqualTo("SUCCEEDED");
    for (JsonNode fence : fences) {
      assertThat(fence.path("processorIdempotencyKey").asString()).isEqualTo(key);
    }
    assertThat(fenced.path("status").asString()).isEqualTo("FAILED");
    assertThat(SIM_A.engine().isFenced(key)).isTrue();
    assertThat(SIM_A.engine().fences()).isEqualTo(2);
    assertThat(SIM_A.engine().applied(Operation.AUTHORIZE)).isZero();
  }

  private JsonNode awaitFence(UUID paymentId, String state, Duration timeout) {
    long deadline = System.nanoTime() + timeout.toNanos();
    JsonNode current = payment(paymentId);
    while (!state.equals(current.path("fenceState").asString()) && System.nanoTime() < deadline) {
      jobs.recoverInterrupted();
      jobs.resolveDue();
      try {
        Thread.sleep(50);
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        throw new IllegalStateException(e);
      }
      current = payment(paymentId);
    }
    assertThat(current.path("fenceState").asString()).as(current.toString()).isEqualTo(state);
    return current;
  }

  private static List<JsonNode> fences(JsonNode payment) {
    List<JsonNode> fences = new ArrayList<>();
    for (JsonNode attempt : payment.path("attempts")) {
      if (attempt.path("operation").asString().equals("FENCE")) {
        fences.add(attempt);
      }
    }
    return fences;
  }
}
