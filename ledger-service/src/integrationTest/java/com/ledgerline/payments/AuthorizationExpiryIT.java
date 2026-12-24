package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.application.PaymentSteps;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import io.ledgerline.simulator.Operation;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import tools.jackson.databind.JsonNode;

/**
 * Authorization expiry with short validity windows: card payments expire without a ledger effect,
 * wallet payments expire together with their hold, captures at or after expiry are refused, and the
 * generic hold-expiry job never touches a hold that a payment manages.
 */
class AuthorizationExpiryIT extends PaymentsApiTest {

  private static final Duration VALIDITY = Duration.ofSeconds(3);

  @DynamicPropertySource
  static void expiryProperties(DynamicPropertyRegistry registry) {
    registry.add("ledgerline.payments.card-authorization-validity", () -> "3s");
    registry.add("ledgerline.payments.wallet-hold-expiry", () -> "3s");
  }

  @Autowired VerificationService verification;
  @Autowired PaymentSteps steps;
  @Autowired HoldService holds;

  private ExecutorService pool;

  @BeforeEach
  void startPool() {
    pool = Executors.newFixedThreadPool(8);
  }

  @AfterEach
  void stopPool() throws InterruptedException {
    pool.shutdownNow();
    assertThat(pool.awaitTermination(30, TimeUnit.SECONDS)).isTrue();
  }

  @Test
  void anExpiredCardAuthorizationIsRefusedLocallyAndExpiresWithoutLedgerEffect() {
    PaymentFixture f = fixture(100, "0.00", null);
    Instant before = Instant.now();
    JsonNode created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")).json();
    UUID paymentId = UUID.fromString(created.path("id").asString());
    Instant expiresAt = Instant.parse(created.path("authorizationExpiresAt").asString());
    assertThat(created.path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(expiresAt).isBetween(before.plus(VALIDITY), Instant.now().plus(VALIDITY));

    awaitInstant(expiresAt);
    Response late = capture(paymentId, key(), "10.00");
    assertThat(late.status()).as(late.text()).isEqualTo(409);
    assertThat(late.code()).isEqualTo("PAYMENT_AUTHORIZATION_EXPIRED");
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isZero();
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("AUTHORIZED");

    jobs.expireAuthorizations();

    JsonNode expired = payment(paymentId);
    assertThat(expired.path("status").asString()).isEqualTo("EXPIRED");
    assertThat(lastEvent(expired).path("cause").asString()).isEqualTo("AUTHORIZATION_EXPIRED");
    assertThat(lastEvent(expired).path("principal").asString())
        .isEqualTo(HoldService.SYSTEM_PRINCIPAL.value().toString());
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isZero();
    assertThat(postedBalance(f.simAReceivable())).isZero();
    assertThat(cancel(paymentId, key()).code()).isEqualTo("PAYMENT_NOT_AUTHORIZED");
    assertClean(f);
  }

  @Test
  void aCaptureBeforeExpiryIsAcceptedAndThePaymentNeverExpires() {
    PaymentFixture f = fixture(100, "0.00", "100.00");
    UUID card = id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_ok", "MANUAL")));
    UUID wallet =
        id(createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "MANUAL")));

    assertThat(capture(card, key(), "10.00").status()).isEqualTo(201);
    assertThat(capture(wallet, key(), "10.00").status()).isEqualTo(201);
    awaitInstant(Instant.parse(payment(wallet).path("authorizationExpiresAt").asString()));
    jobs.expireAuthorizations();

    assertThat(payment(card).path("status").asString()).isEqualTo("CAPTURED");
    assertThat(payment(wallet).path("status").asString()).isEqualTo("CAPTURED");
    assertClean(f);
  }

  @Test
  void theProcessorRefusesACaptureAfterItsOwnWindowAndThePaymentExpiresLater() {
    PaymentFixture f = fixture(100, "0.00", null);
    SIM_A.engine().authorizationValidity(Duration.ofMillis(300));
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_ok", "MANUAL")));
    sleep(Duration.ofMillis(500));

    Response refused = capture(paymentId, key(), "10.00");

    assertThat(refused.status()).as(refused.text()).isEqualTo(201);
    JsonNode payment = payment(paymentId);
    assertThat(payment.path("status").asString()).isEqualTo("AUTHORIZED");
    JsonNode attempt = payment.path("attempts").get(payment.path("attempts").size() - 1);
    assertThat(attempt.path("operation").asString()).isEqualTo("CAPTURE");
    assertThat(attempt.path("outcome").asString()).isEqualTo("FAILED_DEFINITE");
    assertThat(attempt.path("httpStatus").asInt()).isEqualTo(409);
    assertThat(SIM_A.engine().applied(Operation.CAPTURE)).isZero();
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isZero();

    awaitInstant(Instant.parse(payment.path("authorizationExpiresAt").asString()));
    jobs.expireAuthorizations();
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("EXPIRED");
    assertClean(f);
  }

  @Test
  void aWalletPaymentExpiresTogetherWithItsHoldAndTheGenericJobLeavesItAlone() {
    PaymentFixture f = fixture(100, "0.00", "100.00");
    JsonNode created =
        createPayment(key(), walletPayment(f.merchantId(), "40.00", f.wallet(), "MANUAL")).json();
    UUID paymentId = UUID.fromString(created.path("id").asString());
    UUID holdId = UUID.fromString(created.path("holdId").asString());
    Instant expiresAt = Instant.parse(created.path("authorizationExpiresAt").asString());
    Hold hold = holds.hold(HoldId.of(holdId)).orElseThrow();
    assertThat(hold.managedByPayments()).isTrue();
    assertThat(hold.expiresAt()).isEqualTo(expiresAt);
    assertThat(availableBalance(f.wallet())).isEqualTo(6_000);

    awaitInstant(expiresAt);
    holds.expireDue(Instant.now(), 1_000);
    assertThat(holds.hold(hold.id()).orElseThrow().state().name()).isEqualTo("AUTHORIZED");
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("AUTHORIZED");
    Response late = capture(paymentId, key(), "40.00");
    assertThat(late.code()).isEqualTo("PAYMENT_AUTHORIZATION_EXPIRED");

    jobs.expireAuthorizations();

    assertThat(payment(paymentId).path("status").asString()).isEqualTo("EXPIRED");
    Hold closed = holds.hold(hold.id()).orElseThrow();
    assertThat(closed.state().name()).isEqualTo("EXPIRED");
    assertThat(closed.closedBy()).contains(HoldService.SYSTEM_PRINCIPAL);
    assertThat(availableBalance(f.wallet())).isEqualTo(10_000);
    assertThat(postedBalance(f.merchantPayable())).isZero();
    assertClean(f);
  }

  @Test
  void theGenericHoldApiRefusesAHoldThatAPaymentManages() {
    PaymentFixture f = fixture(100, "0.00", "100.00");
    JsonNode created =
        createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "MANUAL")).json();
    String holdId = created.path("holdId").asString();

    Response capture =
        postWithKey("/v1/holds/" + holdId + "/capture", admin, key(), amountBody("10.00"));
    Response release = postWithKey("/v1/holds/" + holdId + "/release", admin, key(), null);

    assertThat(capture.status()).as(capture.text()).isEqualTo(409);
    assertThat(capture.code()).isEqualTo("HOLD_MANAGED_BY_PAYMENT");
    assertThat(release.status()).as(release.text()).isEqualTo(409);
    assertThat(release.code()).isEqualTo("HOLD_MANAGED_BY_PAYMENT");
    assertThat(payment(UUID.fromString(created.path("id").asString())).path("status").asString())
        .isEqualTo("AUTHORIZED");
    assertClean(f);
  }

  @Test
  void expiryRacingCaptureEndsInExactlyOneOfCapturedOrExpired() throws Exception {
    PaymentFixture f = fixture(100, "0.00", "1000.00");
    int rounds = 4;
    long[] offsets = {-80, -40, -10, 10, 40};
    List<UUID> all = new ArrayList<>();
    int captured = 0;
    int expired = 0;
    int late = 0;
    for (int round = 0; round < rounds; round++) {
      List<UUID> created = new ArrayList<>();
      for (int i = 0; i < offsets.length; i++) {
        String body =
            (round + i) % 2 == 0
                ? cardPayment(f.merchantId(), "1.00", "tok_ok", "MANUAL")
                : walletPayment(f.merchantId(), "1.00", f.wallet(), "MANUAL");
        created.add(id(createPayment(key(), body)));
        sleep(Duration.ofMillis(300));
      }
      for (int i = 0; i < offsets.length; i++) {
        UUID paymentId = created.get(i);
        Instant expiresAt =
            Instant.parse(payment(paymentId).path("authorizationExpiresAt").asString());
        Instant start = expiresAt.plusMillis(offsets[i]);
        if (Instant.now().isAfter(start.plusMillis(20))) {
          late++;
        }
        awaitInstant(start);
        race(
            List.of(
                () -> capture(paymentId, key(), "1.00").status(),
                () -> steps.expireNext().isPresent() ? 1 : 0));
        awaitInstant(expiresAt);
        jobs.expireAuthorizations();

        String status = payment(paymentId).path("status").asString();
        assertThat(status).isIn("CAPTURED", "EXPIRED");
        long effects =
            paymentTransactions(paymentId, "PAYMENT_CAPTURE")
                + count(
                    "SELECT count(*) FROM ledger.holds h JOIN ledger.payment_intents p"
                        + " ON p.hold_id = h.id WHERE p.id = ? AND h.state = 'CAPTURED'",
                    paymentId);
        assertThat(effects).isEqualTo(status.equals("CAPTURED") ? 1 : 0);
        if (status.equals("CAPTURED")) {
          captured++;
        } else {
          expired++;
        }
      }
      all.addAll(created);
    }
    int trials = rounds * offsets.length;
    System.out.printf(
        "expiry-vs-capture: trials=%d captured=%d expired=%d startedLate=%d%n",
        trials, captured, expired, late);
    assertThat(captured + expired).isEqualTo(trials);
    assertThat(captured).as("captures that won the race").isPositive();
    assertThat(expired).as("expiries that won the race").isPositive();
    assertThat(availableBalance(f.wallet())).isEqualTo(100_000 - 100L * walletCaptures(all));
    assertClean(f);
  }

  @Test
  void theGenericHoldJobAndThePaymentExpiryJobTogetherExpireEachHoldByItsOwner() throws Exception {
    PaymentFixture f = fixture(100, "0.00", "1000.00");
    int count = 10;
    List<UUID> payments = new ArrayList<>();
    List<Hold> generic = new ArrayList<>();
    for (int i = 0; i < count; i++) {
      payments.add(
          id(createPayment(key(), walletPayment(f.merchantId(), "1.00", f.wallet(), "MANUAL"))));
      generic.add(
          holds.authorize(
              HoldService.SYSTEM_PRINCIPAL,
              new AuthorizeHoldCommand(
                  LedgerId.of(f.ledger().ledgerId()),
                  AccountId.of(f.wallet()),
                  AccountId.of(f.merchantPayable()),
                  Money.of(100, CurrencyCode.of("USD")),
                  Instant.now().plus(VALIDITY),
                  "generic hold " + i,
                  null)));
    }
    Instant latest =
        Instant.parse(payment(payments.getLast()).path("authorizationExpiresAt").asString());
    awaitInstant(
        latest.isAfter(generic.getLast().expiresAt()) ? latest : generic.getLast().expiresAt());

    List<Callable<Integer>> runs = new ArrayList<>();
    for (int i = 0; i < 3; i++) {
      runs.add(() -> holds.expireDue(Instant.now(), 3));
      runs.add(() -> jobs.expireAuthorizations());
    }
    race(runs);
    holds.expireDue(Instant.now(), 1_000);
    jobs.expireAuthorizations();

    for (Hold hold : generic) {
      Hold closed = holds.hold(hold.id()).orElseThrow();
      assertThat(closed.state().name()).isEqualTo("EXPIRED");
      assertThat(closed.managedByPayments()).isFalse();
    }
    for (UUID paymentId : payments) {
      JsonNode payment = payment(paymentId);
      assertThat(payment.path("status").asString()).isEqualTo("EXPIRED");
      assertThat(lastEvent(payment).path("cause").asString()).isEqualTo("AUTHORIZATION_EXPIRED");
      Hold closed =
          holds.hold(HoldId.of(UUID.fromString(payment.path("holdId").asString()))).orElseThrow();
      assertThat(closed.state().name()).isEqualTo("EXPIRED");
      assertThat(closed.managedByPayments()).isTrue();
    }
    assertThat(availableBalance(f.wallet())).isEqualTo(100_000);
    assertClean(f);
  }

  private long walletCaptures(List<UUID> paymentIds) {
    long captured = 0;
    for (UUID paymentId : paymentIds) {
      JsonNode payment = payment(paymentId);
      if (payment.path("method").asString().equals("WALLET")
          && payment.path("status").asString().equals("CAPTURED")) {
        captured++;
      }
    }
    return captured;
  }

  private static JsonNode lastEvent(JsonNode payment) {
    JsonNode events = payment.path("events");
    return events.get(events.size() - 1);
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

  private static void awaitInstant(Instant instant) {
    long millis = Duration.between(Instant.now(), instant).toMillis();
    if (millis > 0) {
      sleep(Duration.ofMillis(millis + 1));
    }
  }

  private static void sleep(Duration duration) {
    try {
      Thread.sleep(duration);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new AssertionError(e);
    }
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
