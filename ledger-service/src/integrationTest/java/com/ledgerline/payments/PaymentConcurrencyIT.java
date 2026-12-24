package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.PaymentService;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.stream.Collectors;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

/** Conflicting payment operations racing against one another and against wallet spends. */
class PaymentConcurrencyIT extends PaymentsApiTest {

  @Autowired VerificationService verification;
  @Autowired PaymentService payments;

  private ExecutorService pool;

  @BeforeEach
  void startPool() {
    pool = Executors.newFixedThreadPool(50);
  }

  @AfterEach
  void stopPool() throws InterruptedException {
    pool.shutdownNow();
    assertThat(pool.awaitTermination(30, TimeUnit.SECONDS)).isTrue();
  }

  @Test
  void captureAndCancelRacingOnOnePaymentHaveExactlyOneWinner() throws Exception {
    PaymentFixture f = fixture(100, "0.00", "1000.00");
    int trials = 20;
    int captured = 0;
    for (int trial = 0; trial < trials; trial++) {
      String body =
          trial % 2 == 0
              ? cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")
              : walletPayment(f.merchantId(), "10.00", f.wallet(), "MANUAL");
      UUID paymentId = id(createPayment(key(), body));
      List<Response> responses =
          race(List.of(() -> capture(paymentId, key(), "10.00"), () -> cancel(paymentId, key())));
      List<Integer> statuses = responses.stream().map(Response::status).sorted().toList();
      assertThat(statuses).as(responses.toString()).containsExactly(201, 409);
      Response loser = responses.stream().filter(r -> r.status() == 409).findFirst().orElseThrow();
      assertThat(loser.code()).isIn("PAYMENT_OPERATION_IN_PROGRESS", "PAYMENT_NOT_AUTHORIZED");
      String finalStatus = payment(paymentId).path("status").asString();
      assertThat(finalStatus).isIn("CAPTURED", "CANCELED");
      long postings =
          paymentTransactions(paymentId, "PAYMENT_CAPTURE")
              + count(
                  "SELECT count(*) FROM ledger.holds h JOIN ledger.payment_intents p"
                      + " ON p.hold_id = h.id WHERE p.id = ? AND h.state = 'CAPTURED'",
                  paymentId);
      assertThat(postings).isEqualTo(finalStatus.equals("CAPTURED") ? 1 : 0);
      if (finalStatus.equals("CAPTURED")) {
        captured++;
      }
    }
    System.out.printf("capture-vs-cancel: trials=%d captured=%d%n", trials, captured);
    assertClean(f);
  }

  @Test
  void concurrentCreatesWithOneKeyMakeOnePaymentAndOneAuthorization() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    String key = key();
    String body = cardPayment(f.merchantId(), "9.99", "tok_visa_ok", "AUTOMATIC");
    List<Callable<Response>> requests = new ArrayList<>();
    for (int i = 0; i < 50; i++) {
      requests.add(() -> createPayment(key, body));
    }
    List<Response> responses = race(requests);

    Set<UUID> ids = responses.stream().map(PaymentsApiTest::id).collect(Collectors.toSet());
    assertThat(ids).hasSize(1);
    assertThat(
            responses.stream()
                .filter(r -> r.headers().getFirst("Idempotent-Replayed").equals("false")))
        .hasSize(1);
    assertThat(responses).allSatisfy(r -> assertThat(r.status()).isIn(201, 202));
    assertThat(SIM_A.engine().received(Operation.AUTHORIZE)).isEqualTo(1);
    UUID paymentId = ids.iterator().next();
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("CAPTURED");
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
    assertClean(f);
  }

  @Test
  void walletPaymentsRacingWithSpendsNeverOverdrawTheWallet() throws Exception {
    PaymentFixture f = fixture(0, "0.00", "100.00");
    List<Callable<Response>> requests = new ArrayList<>();
    for (int i = 0; i < 30; i++) {
      requests.add(() ->
          createPayment(key(), walletPayment(f.merchantId(), "5.00", f.wallet(), "AUTOMATIC")));
      requests.add(() ->
          postTransaction(
              f.ledger().ledgerId(),
              admin,
              key(),
              transfer(f.wallet(), f.account("BANK_CASH"), "5.00", "USD")));
    }
    List<Response> responses = race(requests);

    long paid =
        responses.stream()
            .filter(r -> r.status() == 201 && "CAPTURED".equals(r.json().path("status").asString()))
            .count();
    long declined =
        responses.stream()
            .filter(r -> r.status() == 201 && "DECLINED".equals(r.json().path("status").asString()))
            .count();
    long spent =
        responses.stream()
            .filter(r -> r.status() == 201 && r.json().path("status").asString().equals("POSTED"))
            .count();
    long rejectedSpends =
        responses.stream()
            .filter(r -> r.status() == 422 && r.code().equals("INSUFFICIENT_AVAILABLE_BALANCE"))
            .count();
    System.out.printf(
        "wallet race: paid=%d declined=%d spent=%d rejectedSpends=%d%n",
        paid, declined, spent, rejectedSpends);
    assertThat(paid + declined + spent + rejectedSpends).isEqualTo(60);
    assertThat(paid + spent).isEqualTo(20);
    assertThat(availableBalance(f.wallet())).isZero();
    assertThat(postedBalance(f.wallet())).isZero();
    assertClean(f);
  }

  @Test
  void resolverAndSameKeyRetryRacingOnAnUnknownPaymentReachOneOutcome() throws Exception {
    int trials = 10;
    for (int trial = 0; trial < trials; trial++) {
      PaymentFixture f = fixture(0, "0.00", null);
      SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_AFTER, 1);
      String key = key();
      String body = cardPayment(f.merchantId(), "4.00", "tok_visa_ok", "AUTOMATIC");
      UUID paymentId = id(createPayment(key, body));
      assertThat(payment(paymentId).path("status").asString()).isEqualTo("AUTH_UNKNOWN");

      List<Callable<Object>> racers = new ArrayList<>();
      for (int i = 0; i < 3; i++) {
        racers.add(() -> payments.resolve(PaymentId.of(paymentId), PrincipalId.of(new UUID(0, 0))));
        racers.add(() -> createPayment(key, body));
      }
      race(racers);
      JsonNode resolved = awaitStatus(paymentId, "CAPTURED", java.time.Duration.ofSeconds(10));

      long resolutions =
          count(
              "SELECT count(*) FROM ledger.payment_events WHERE payment_id = ?"
                  + " AND from_status = 'AUTH_UNKNOWN'",
              paymentId);
      assertThat(resolutions).isEqualTo(1);
      assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
      long captureAttempts =
          count(
              "SELECT count(*) FROM ledger.payment_attempts WHERE payment_id = ?"
                  + " AND operation = 'CAPTURE' AND request_kind = 'SEND'",
              paymentId);
      assertThat(captureAttempts).as(resolved.toString()).isEqualTo(1);
      assertClean(f);
    }
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(trials);
    assertThat(SIM_A.engine().processed(Operation.CAPTURE)).isEqualTo(trials);
  }

  @Test
  void concurrentPartialRefundsNeverExceedTheCapturedAmount() throws Exception {
    PaymentFixture f = fixture(0, "0.00", "1000.00");
    int trials = 6;
    int refunders = 10;
    for (int trial = 0; trial < trials; trial++) {
      String body =
          trial % 2 == 0
              ? cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC")
              : walletPayment(f.merchantId(), "10.00", f.wallet(), "AUTOMATIC");
      UUID paymentId = id(createPayment(key(), body));
      List<Callable<Response>> tasks = new ArrayList<>();
      for (int i = 0; i < refunders; i++) {
        tasks.add(() -> refund(paymentId, key(), "3.00"));
      }
      List<Response> responses = race(tasks);
      long succeeded =
          responses.stream()
              .filter(
                  r -> r.status() == 201 && r.json().path("status").asString().equals("SUCCEEDED"))
              .count();
      assertThat(responses)
          .as(responses.toString())
          .allSatisfy(r ->
              assertThat(
                      r.status() == 201
                          || (r.status() == 422 && r.code().equals("REFUND_EXCEEDS_CAPTURED")))
                  .as(r.text())
                  .isTrue());
      assertThat(succeeded).isEqualTo(3);
      assertThat(refundTransactions(paymentId)).isEqualTo(3);
      assertThat(
              count(
                  "SELECT coalesce(sum(amount_minor), 0) FROM ledger.payment_refunds"
                      + " WHERE payment_id = ? AND status <> 'FAILED'",
                  paymentId))
          .isLessThanOrEqualTo(1_000);
      assertThat(payment(paymentId).path("status").asString()).isEqualTo("PARTIALLY_REFUNDED");
    }
    assertThat(SIM_A.engine().applied(Operation.REFUND)).isEqualTo(9);
    System.out.printf(
        "concurrent-refunds: trials=%d refunders=%d succeeded-per-payment=3%n", trials, refunders);
    assertClean(f);
  }

  private void assertClean(PaymentFixture f) {
    VerificationRun run =
        verification.run(
            LedgerId.of(f.ledger().ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings()).isEmpty();
  }

  private <T> List<T> race(List<Callable<T>> tasks) throws Exception {
    CountDownLatch start = new CountDownLatch(1);
    List<Future<T>> futures = new ArrayList<>();
    for (Callable<T> task : tasks) {
      futures.add(
          pool.submit(() -> {
            start.await();
            return task.call();
          }));
    }
    start.countDown();
    List<T> results = new ArrayList<>();
    for (Future<T> future : futures) {
      results.add(future.get(60, TimeUnit.SECONDS));
    }
    return results;
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
