package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.Operation;
import java.time.Duration;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import tools.jackson.databind.JsonNode;

/**
 * Crash recovery: the service stops between the processor's answer and recording it. Recovery marks
 * the payment unknown once its attempt is overdue and the resolver learns the answer from the same
 * processor, so the ledger effect happens exactly once.
 */
@Import(PaymentRecoveryIT.Crashes.class)
class PaymentRecoveryIT extends PaymentsApiTest {

  @TestConfiguration
  static class Crashes {
    @Bean
    CrashingObserver crashingObserver() {
      return new CrashingObserver();
    }
  }

  @Autowired CrashingObserver crashes;

  @Test
  void authorizationAnswerLostToACrashIsRecoveredAndCapturedOnce() {
    PaymentFixture f = fixture(100, "0.00", null);
    crashes.crashNext(1);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "25.00", "tok_visa_ok", "AUTOMATIC"));
    assertThat(created.status()).as(created.text()).isEqualTo(202);
    assertThat(created.json().path("status").asString()).isEqualTo("AUTHORIZING");
    assertThat(crashes.crashes()).isEqualTo(1);
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);

    assertThat(jobs.recoverInterrupted()).isZero();
    JsonNode captured = awaitStatus(id(created), "CAPTURED", Duration.ofSeconds(20));

    assertThat(captured.path("events").findValuesAsString("cause"))
        .contains("RECOVERED", "INQUIRY_SUCCEEDED", "CAPTURE_SUCCEEDED");
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(SIM_A.engine().processed(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(id(created), "PAYMENT_CAPTURE")).isEqualTo(1);
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(2_500);
    JsonNode interrupted = captured.path("attempts").get(0);
    assertThat(interrupted.path("outcome").asString()).isEqualTo("UNKNOWN");
    assertThat(interrupted.path("errorClass").asString()).isEqualTo("INTERRUPTED");
  }

  @Test
  void captureAnswerLostToACrashPostsTheCaptureExactlyOnce() {
    PaymentFixture f = fixture(0, "0.50", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "25.00", "tok_visa_ok", "MANUAL")));
    crashes.crashNext(1);
    Response capture = capture(paymentId, key(), "20.00");
    assertThat(capture.status()).isEqualTo(202);
    assertThat(capture.json().path("status").asString()).isEqualTo("CAPTURING");
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isZero();

    Response blocked = cancel(paymentId, key());
    assertThat(blocked.status()).isEqualTo(409);
    assertThat(blocked.code()).isEqualTo("PAYMENT_OPERATION_IN_PROGRESS");

    awaitStatus(paymentId, "CAPTURED", Duration.ofSeconds(20));
    assertThat(SIM_A.engine().processed(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(2_000);
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(1_950);
  }

  @Test
  void refundAnswerLostToACrashIsRecoveredAndPostedOnce() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC")));
    int before = crashes.crashes();
    crashes.crashNext(1);
    Response refund = refund(paymentId, key(), "4.00");
    assertThat(refund.status()).as(refund.text()).isEqualTo(202);
    assertThat(refund.json().path("status").asString()).isEqualTo("PROCESSING");
    assertThat(crashes.crashes()).isEqualTo(before + 1);
    assertThat(refundTransactions(paymentId)).isZero();

    Response blocked = refund(paymentId, key(), "6.01");
    assertThat(blocked.code()).isEqualTo("REFUND_EXCEEDS_CAPTURED");

    awaitRefund(id(refund), "SUCCEEDED", Duration.ofSeconds(20));
    assertThat(SIM_A.engine().applied(Operation.REFUND)).isEqualTo(1);
    assertThat(refundTransactions(paymentId)).isEqualTo(1);
    JsonNode payment = payment(paymentId);
    assertThat(payment.path("status").asString()).isEqualTo("PARTIALLY_REFUNDED");
    assertThat(payment.path("events").findValuesAsString("cause"))
        .contains("REFUND_SENT", "REFUND_RECOVERED", "INQUIRY_REFUND_SUCCEEDED");
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
