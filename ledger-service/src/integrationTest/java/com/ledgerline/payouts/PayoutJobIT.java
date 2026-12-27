package com.ledgerline.payouts;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.payouts.application.PayoutAssemblyService.Outcome;
import com.ledgerline.payouts.application.PayoutJobObserver;
import com.ledgerline.payouts.application.PayoutJobService.JobView;
import com.ledgerline.payouts.application.PayoutOutcomeService;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutFile;
import com.ledgerline.payouts.domain.PayoutFileFormat;
import io.ledgerline.simulator.PayoutBank;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.postgresql.util.PSQLException;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import tools.jackson.databind.JsonNode;

@Import(PayoutJobIT.ObserverConfiguration.class)
class PayoutJobIT extends PayoutTestSupport {

  private static final String PO_A = "PO-A";

  @TestConfiguration
  static class ObserverConfiguration {
    @Bean
    ControlledObserver controlledPayoutObserver() {
      return new ControlledObserver();
    }
  }

  /** Fails or blocks the payout jobs' transactions on request. */
  static final class ControlledObserver implements PayoutJobObserver {
    final AtomicInteger assembled = new AtomicInteger();
    final AtomicInteger failWhenAssembledReaches = new AtomicInteger(-1);
    final AtomicBoolean failFileRecorded = new AtomicBoolean();
    final AtomicBoolean failFileWritten = new AtomicBoolean();
    volatile CountDownLatch entered;
    volatile CountDownLatch release;

    void reset() {
      assembled.set(0);
      failWhenAssembledReaches.set(-1);
      failFileRecorded.set(false);
      failFileWritten.set(false);
      entered = null;
      release = null;
    }

    @Override
    public void payoutAssembled(Payout payout) {
      int total = assembled.incrementAndGet();
      CountDownLatch e = entered;
      if (e != null) {
        entered = null;
        e.countDown();
        try {
          release.await(30, TimeUnit.SECONDS);
        } catch (InterruptedException ex) {
          Thread.currentThread().interrupt();
        }
      }
      int threshold = failWhenAssembledReaches.get();
      if (threshold >= 0 && total >= threshold) {
        failWhenAssembledReaches.set(-1);
        throw new IllegalStateException("injected failure after " + total + " payouts");
      }
    }

    @Override
    public void fileRecorded(PayoutFile file) {
      if (failFileRecorded.getAndSet(false)) {
        throw new IllegalStateException("injected failure before the file commits");
      }
    }

    @Override
    public void fileWritten(PayoutFile file) {
      if (failFileWritten.getAndSet(false)) {
        throw new IllegalStateException("injected failure after the file was written");
      }
    }
  }

  @Autowired ControlledObserver observer;
  @Autowired PayoutOutcomeService outcomes;

  @BeforeEach
  void resetObserver() {
    observer.reset();
  }

  @Test
  void cardItemsArePayableOnlyOnceTheirSettlementBatchHasClosed() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    UUID first = capturedCard(s.merchantId(), "10.00", "USD");
    UUID second = capturedCard(s.merchantId(), "5.25", "USD");
    LocalDate date = lastBusinessDay();

    JsonNode before = balance(s.merchantId());
    assertThat(before.path("eligibleNow").path("amount").asString()).isEqualTo("0.00");
    assertThat(before.path("pendingEligibility").path("amount").asString()).isEqualTo("15.25");
    assertThat(assemble(s.ledgerId(), "USD", date)).containsValue(Outcome.NO_ITEMS);
    assertThat(transactions(s.ledgerId(), "PAYOUT")).isZero();

    settle(
        PO_A, s.ledgerId(), "USD", List.of(captureTransaction(first), captureTransaction(second)));
    assertThat(balance(s.merchantId()).path("eligibleNow").path("amount").asString())
        .isEqualTo("15.25");

    JobView job = launchAssembly(s.ledgerId(), "USD", date);
    assertThat(job.status()).isEqualTo("COMPLETED");
    JsonNode listed = payouts(s.ledgerId(), "");
    assertThat(listed).hasSize(1);
    JsonNode payout = payout(payoutId(listed.get(0)));
    assertThat(payout.path("status").asString()).isEqualTo("CREATED");
    assertThat(payout.path("amount").path("amount").asString()).isEqualTo("15.25");
    assertThat(payout.path("itemCount").asInt()).isEqualTo(2);
    assertThat(payout.path("items")).hasSize(2);
    assertThat(payout.path("destinationLast4").asString()).isEqualTo("6789");
    assertThat(payout.toString()).doesNotContain(TOKEN);
    assertThat(postedBalance(merchantPayable(s))).isZero();
    assertThat(postedBalance(inTransit(s))).isEqualTo(1525);
    assertThat(balance(s.merchantId()).path("inTransit").path("amount").asString())
        .isEqualTo("15.25");
    assertThat(payoutEvents(payoutId(payout))).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());

    JobView again = launchAssembly(s.ledgerId(), "USD", date);
    assertThat(again.alreadyComplete()).isTrue();
    assertThat(payouts(s.ledgerId(), "")).hasSize(1);
    assertThat(transactions(s.ledgerId(), "PAYOUT")).isEqualTo(1);
  }

  @Test
  void theFileJobSubmitsTheDatesPayoutsAndItsFileRendersIdenticallyEveryTime() throws Exception {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    UUID m2 = merchant(s.ledgerId(), "M2", "USD");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    dailySettings(m2, 2, "1.00", "USD");
    UUID a = capturedCard(s.merchantId(), "12.00", "USD");
    UUID b = capturedCard(m2, "7.50", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a), captureTransaction(b)));
    LocalDate date = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", date);

    JobView file = launchFile(s.ledgerId(), "USD", date);
    assertThat(file.status()).isEqualTo("COMPLETED");
    assertThat(file.fileSequence()).contains(1);
    UUID fileId = file.payoutFileId().orElseThrow();
    assertThat(fileId).isEqualTo(PayoutFileFormat.fileId(s.ledgerId(), "USD", date, 1));
    JsonNode submitted = payouts(s.ledgerId(), "?status=SUBMITTED");
    assertThat(submitted).hasSize(2);
    submitted.forEach(
        p -> assertThat(p.path("payoutFileId").asString()).isEqualTo(fileId.toString()));

    Path written = writtenFile(s.ledgerId(), fileId);
    byte[] onDisk = Files.readAllBytes(written);
    Response downloaded = get("/v1/payout-files/" + fileId, admin);
    assertThat(downloaded.status()).as(downloaded.text()).isEqualTo(200);
    assertThat(downloaded.body()).isEqualTo(onDisk);
    assertThat(get("/v1/payout-files/" + fileId, admin).body()).isEqualTo(onDisk);
    String sha = PayoutFileFormat.sha256(onDisk);
    assertThat(downloaded.headers().getFirst("X-Payout-File-Sha256")).isEqualTo(sha);
    assertThat(text("SELECT sha256 FROM ledger.payout_files WHERE id = ?", fileId)).isEqualTo(sha);
    List<String> lines =
        List.of(new String(onDisk, java.nio.charset.StandardCharsets.US_ASCII).split("\n"));
    assertThat(lines).hasSize(4);
    assertThat(lines.get(0)).isEqualTo("H,LLPAYOUT-1," + fileId + "," + date + ",USD");
    assertThat(lines.get(1)).startsWith("D,").endsWith(",M1," + TOKEN + ",6789,12.00");
    assertThat(lines.get(2)).startsWith("D,").endsWith(",M2," + TOKEN + ",6789,7.50");
    String body = lines.get(0) + "\n" + lines.get(1) + "\n" + lines.get(2) + "\n";
    assertThat(lines.get(3))
        .isEqualTo(
            "T,2,19.50,"
                + PayoutFileFormat.sha256(
                    body.getBytes(java.nio.charset.StandardCharsets.US_ASCII)));

    assertThatThrownBy(() -> launchFile(s.ledgerId(), "USD", date))
        .isInstanceOfSatisfying(
            PayoutException.class,
            e -> assertThat(e.code()).isEqualTo(PayoutErrorCode.INVALID_PAYOUT_JOB));

    PayoutBank.StatusFile status =
        new PayoutBank()
            .process(new String(onDisk, java.nio.charset.StandardCharsets.US_ASCII), 9, Map.of());
    assertThat(status.labels()).isEmpty();
    List<String> statusLines =
        status.csv().lines().filter(l -> l.startsWith("D,")).map(l -> l.substring(2)).toList();
    List<String> expected = new java.util.ArrayList<>();
    for (JsonNode p : submitted) {
      expected.add(
          p.path("id").asString() + ",PAID," + p.path("amount").path("amount").asString() + ",");
    }
    assertThat(statusLines).containsExactlyInAnyOrderElementsOf(expected);

    UUID paid = payoutId(submitted.get(0));
    Response marked = post("/v1/payouts/" + paid + "/paid", admin, null);
    assertThat(marked.status()).as(marked.text()).isEqualTo(200);
    assertThat(marked.json().path("status").asString()).isEqualTo("PAID");
    assertThat(post("/v1/payouts/" + paid + "/paid", admin, null).json().path("status").asString())
        .isEqualTo("PAID");
    assertThat(transactions(s.ledgerId(), "PAYOUT_REVERSAL")).isZero();
    assertThat(postedBalance(inTransit(s))).isEqualTo(1950);
    assertThat(payoutEvents(paid)).isEqualTo(3);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aReturnedPayoutReleasesItsItemsAndTheNextAssemblyPaysThemExactlyOnce() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    UUID a = capturedCard(s.merchantId(), "20.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    LocalDate date = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", date);
    launchFile(s.ledgerId(), "USD", date);
    UUID returned = payoutId(payouts(s.ledgerId(), "").get(0));

    Response r = post("/v1/payouts/" + returned + "/returned", admin, "{\"reason\":\"OTHER\"}");
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    assertThat(r.json().path("status").asString()).isEqualTo("RETURNED");
    assertThat(r.json().path("returnReason").asString()).isEqualTo("OTHER");
    assertThat(transactions(s.ledgerId(), "PAYOUT_REVERSAL")).isEqualTo(1);
    assertThat(payout(returned).path("items").get(0).path("active").asBoolean()).isFalse();
    assertThat(postedBalance(merchantPayable(s))).isEqualTo(2000);
    assertThat(postedBalance(inTransit(s))).isZero();
    assertThat(
            post("/v1/payouts/" + returned + "/returned", admin, "{\"reason\":\"OTHER\"}").status())
        .isEqualTo(200);
    assertThat(
            post("/v1/payouts/" + returned + "/returned", admin, "{\"reason\":\"ACCOUNT_CLOSED\"}")
                .code())
        .isEqualTo("INVALID_PAYOUT_TRANSITION");
    assertThat(transactions(s.ledgerId(), "PAYOUT_REVERSAL")).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());

    Map<UUID, Outcome> again = assemble(s.ledgerId(), "USD", date);
    assertThat(again).containsEntry(s.merchantId(), Outcome.CREATED);
    assertThat(assemble(s.ledgerId(), "USD", date))
        .containsEntry(s.merchantId(), Outcome.ALREADY_ASSEMBLED);
    JsonNode created = payouts(s.ledgerId(), "?status=CREATED");
    assertThat(created).hasSize(1);
    JsonNode repaid = payout(payoutId(created.get(0)));
    assertThat(repaid.path("amount").path("amount").asString()).isEqualTo("20.00");
    assertThat(repaid.path("items").get(0).path("sourceTransactionId").asString())
        .isEqualTo(captureTransaction(a).toString());
    assertThat(
            count(
                "SELECT count(*) FROM ledger.payout_items WHERE active AND source_transaction_id = ?",
                captureTransaction(a)))
        .isEqualTo(1);
    assertThat(postedBalance(merchantPayable(s))).isZero();
    assertVerifiesClean(s.ledgerId());
  }

  @ParameterizedTest
  @ValueSource(strings = {"ACCOUNT_CLOSED", "INVALID_DESTINATION", "DESTINATION_FROZEN"})
  void aReturnToAnInvalidDestinationStopsPayoutsUntilTheTokenChanges(String reason)
      throws SQLException {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    UUID a = capturedCard(s.merchantId(), "20.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    LocalDate date = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", date);
    launchFile(s.ledgerId(), "USD", date);
    UUID returned = payoutId(payouts(s.ledgerId(), "").get(0));

    Response r =
        post("/v1/payouts/" + returned + "/returned", admin, "{\"reason\":\"" + reason + "\"}");
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    assertThat(
            text(
                "SELECT destination_status || ':' || destination_invalidated_by_payout_id"
                    + " FROM ledger.merchant_payout_settings WHERE merchant_id = ?",
                s.merchantId()))
        .isEqualTo("INVALID:" + returned);
    Response settings = get("/v1/merchants/" + s.merchantId() + "/payout-settings", admin);
    assertThat(settings.json().path("destinationStatus").asString()).isEqualTo("INVALID");

    assertThat(assemble(s.ledgerId(), "USD", date))
        .containsEntry(s.merchantId(), Outcome.DESTINATION_INVALID);
    assertThat(payouts(s.ledgerId(), "?status=CREATED")).isEmpty();
    assertThat(postedBalance(merchantPayable(s))).isEqualTo(2000);
    assertVerifiesClean(s.ledgerId());

    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      assertThatThrownBy(() ->
              statement.execute(
                  "UPDATE ledger.merchant_payout_settings SET destination_status = 'VALID',"
                      + " destination_invalidated_by_payout_id = NULL,"
                      + " destination_invalidated_at = NULL WHERE merchant_id = '"
                      + s.merchantId()
                      + "'"))
          .isInstanceOfSatisfying(
              PSQLException.class, e -> assertThat(e.getSQLState()).isEqualTo("LL150"));
    }

    dailySettings(s.merchantId(), 2, "1.00", "USD");
    assertThat(assemble(s.ledgerId(), "USD", date))
        .containsEntry(s.merchantId(), Outcome.DESTINATION_INVALID);

    Response changed =
        putSettings(
            s.merchantId(),
            """
            {"schedule":"DAILY","calendarCode":"%s","payoutLagBusinessDays":0,\
            "minimumPayout":{"amount":"1.00","currency":"USD"},"destinationToken":"%s",\
            "destinationLast4":"4321","payoutsEnabled":true,"walletHoldBusinessDays":2}\
            """
                .formatted(CALENDAR, OTHER_TOKEN));
    assertThat(changed.status()).as(changed.text()).isEqualTo(200);
    assertThat(changed.json().path("destinationStatus").asString()).isEqualTo("VALID");

    assertThat(assemble(s.ledgerId(), "USD", date)).containsEntry(s.merchantId(), Outcome.CREATED);
    assertThat(assemble(s.ledgerId(), "USD", date))
        .containsEntry(s.merchantId(), Outcome.ALREADY_ASSEMBLED);
    JsonNode created = payouts(s.ledgerId(), "?status=CREATED");
    assertThat(created).hasSize(1);
    JsonNode repaid = payout(payoutId(created.get(0)));
    assertThat(repaid.path("amount").path("amount").asString()).isEqualTo("20.00");
    assertThat(repaid.path("destinationLast4").asString()).isEqualTo("4321");
    assertThat(
            count(
                "SELECT count(*) FROM ledger.payout_items WHERE active AND source_transaction_id = ?",
                captureTransaction(a)))
        .isEqualTo(1);
    assertThat(postedBalance(merchantPayable(s))).isZero();
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aCreatedPayoutCanBeCanceledOnceAndASubmittedOneCannot() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    UUID m2 = merchant(s.ledgerId(), "M2", "USD");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    dailySettings(m2, 2, "1.00", "USD");
    UUID a = capturedCard(s.merchantId(), "9.00", "USD");
    UUID b = capturedCard(m2, "4.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a), captureTransaction(b)));
    LocalDate date = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", date);
    UUID canceled = payoutId(payouts(s.ledgerId(), "?merchant=" + s.merchantId()).get(0));

    Response c = post("/v1/payouts/" + canceled + "/cancel", admin, null);
    assertThat(c.status()).as(c.text()).isEqualTo(200);
    assertThat(c.json().path("status").asString()).isEqualTo("CANCELED");
    assertThat(post("/v1/payouts/" + canceled + "/cancel", admin, null).status()).isEqualTo(200);
    assertThat(transactions(s.ledgerId(), "PAYOUT_REVERSAL")).isEqualTo(1);
    assertThat(postedBalance(merchantPayable(s))).isEqualTo(900);

    launchFile(s.ledgerId(), "USD", date);
    UUID submitted = payoutId(payouts(s.ledgerId(), "?merchant=" + m2).get(0));
    assertThat(payout(submitted).path("status").asString()).isEqualTo("SUBMITTED");
    Response refused = post("/v1/payouts/" + submitted + "/cancel", admin, null);
    assertThat(refused.status()).isEqualTo(409);
    assertThat(refused.code()).isEqualTo("INVALID_PAYOUT_TRANSITION");
    assertThat(payout(canceled).path("payoutFileId").isNull()).isTrue();
    assertThat(payoutEvents(canceled)).isEqualTo(2);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void sumsBelowTheMinimumOrNotPositiveCarryForwardUntilTheyArePayable() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "20.00", "USD");
    LocalDate d1 = lastBusinessDay();
    LocalDate d2 = UTC_CALENDAR.nextBusinessDay(d1);
    LocalDate d3 = UTC_CALENDAR.nextBusinessDay(d2);
    LocalDate d4 = UTC_CALENDAR.nextBusinessDay(d3);

    UUID a = capturedCard(s.merchantId(), "25.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    assertThat(assemble(s.ledgerId(), "USD", d1)).containsEntry(s.merchantId(), Outcome.CREATED);

    UUID refund = refunded(a, "6.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(refundTransaction(refund)));
    assertThat(assemble(s.ledgerId(), "USD", d2))
        .containsEntry(s.merchantId(), Outcome.NOT_POSITIVE);

    UUID b = capturedCard(s.merchantId(), "16.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(b)));
    assertThat(assemble(s.ledgerId(), "USD", d3))
        .containsEntry(s.merchantId(), Outcome.BELOW_MINIMUM);

    UUID c = capturedCard(s.merchantId(), "15.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(c)));
    assertThat(assemble(s.ledgerId(), "USD", d4)).containsEntry(s.merchantId(), Outcome.CREATED);

    JsonNode last = payouts(s.ledgerId(), "?from=" + d4 + "&to=" + d4);
    assertThat(last).hasSize(1);
    JsonNode payout = payout(payoutId(last.get(0)));
    assertThat(payout.path("amount").path("amount").asString()).isEqualTo("25.00");
    assertThat(payout.path("items")).hasSize(3);
    assertThat(postedBalance(merchantPayable(s))).isZero();
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aPayoutTheMerchantPayableCannotFundCarriesForward() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    UUID a = capturedCard(s.merchantId(), "10.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    Response adjustment =
        postTransaction(
            s.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(merchantPayable(s), s.bankCash(), "8.00", "USD"));
    assertThat(adjustment.status()).as(adjustment.text()).isEqualTo(201);

    assertThat(assemble(s.ledgerId(), "USD", lastBusinessDay()))
        .containsEntry(s.merchantId(), Outcome.INSUFFICIENT_BALANCE);
    assertThat(transactions(s.ledgerId(), "PAYOUT")).isZero();
    assertThat(postedBalance(merchantPayable(s))).isEqualTo(200);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aDisabledMerchantAccruesButIsNeverPaid() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    Response disabled =
        putSettings(
            s.merchantId(),
            """
            {"schedule":"DAILY","calendarCode":"%s","destinationToken":"%s",\
            "destinationLast4":"6789","payoutsEnabled":false}\
            """
                .formatted(CALENDAR, TOKEN));
    assertThat(disabled.status()).as(disabled.text()).isEqualTo(200);
    assertThat(disabled.json().path("minimumPayout").path("amount").asString()).isEqualTo("1.00");
    assertThat(disabled.json().path("walletHoldBusinessDays").asInt()).isEqualTo(2);
    UUID a = capturedCard(s.merchantId(), "10.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    LocalDate date = lastBusinessDay();

    assertThat(assemble(s.ledgerId(), "USD", date)).containsEntry(s.merchantId(), Outcome.DISABLED);
    assertThat(balance(s.merchantId()).path("eligibleNow").path("amount").asString())
        .isEqualTo("10.00");

    dailySettings(s.merchantId(), 2, "1.00", "USD");
    assertThat(assemble(s.ledgerId(), "USD", date)).containsEntry(s.merchantId(), Outcome.CREATED);
  }

  @Test
  void aWeeklyMerchantIsAssembledOnlyOnItsPayoutDay() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    LocalDate date = lastBusinessDay();
    String other = date.getDayOfWeek().plus(1).name();
    Response weekly =
        putSettings(
            s.merchantId(),
            """
            {"schedule":"WEEKLY","weeklyDay":"%s","calendarCode":"%s","destinationToken":"%s",\
            "destinationLast4":"6789","payoutsEnabled":true}\
            """
                .formatted(other, CALENDAR, TOKEN));
    assertThat(weekly.status()).as(weekly.text()).isEqualTo(200);
    UUID a = capturedCard(s.merchantId(), "10.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));

    assertThat(assemble(s.ledgerId(), "USD", date))
        .containsEntry(s.merchantId(), Outcome.NOT_A_PAYOUT_DATE);
    LocalDate payday =
        com.ledgerline.payouts.domain.PayoutDates.nextPayoutDate(
            com.ledgerline.payouts.domain.PayoutSchedule.WEEKLY,
            java.time.DayOfWeek.valueOf(other),
            UTC_CALENDAR,
            date);
    assertThat(assemble(s.ledgerId(), "USD", payday))
        .containsEntry(s.merchantId(), Outcome.CREATED);
  }

  @Test
  void walletItemsArePayableOnlyAfterTheMerchantsHold() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    Response funded =
        postTransaction(
            s.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(s.bankCash(), s.wallet(), "50.00", "USD"));
    assertThat(funded.status()).as(funded.text()).isEqualTo(201);
    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            walletPayment(s.merchantId(), "30.00", s.wallet(), "AUTOMATIC"));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    assertThat(created.json().path("status").asString()).isEqualTo("CAPTURED");
    LocalDate today = clock.instant().atZone(java.time.ZoneOffset.UTC).toLocalDate();
    LocalDate payable =
        com.ledgerline.payouts.domain.PayoutDates.walletPayableOn(clock.instant(), 2, UTC_CALENDAR);
    assertThat(payable).isAfter(today);
    LocalDate dayBefore = UTC_CALENDAR.previousBusinessDay(payable);

    assertThat(assemble(s.ledgerId(), "USD", dayBefore))
        .containsEntry(s.merchantId(), Outcome.NO_ITEMS);
    assertThat(balance(s.merchantId()).path("pendingEligibility").path("amount").asString())
        .isEqualTo("30.00");
    assertThat(assemble(s.ledgerId(), "USD", payable))
        .containsEntry(s.merchantId(), Outcome.CREATED);
    JsonNode payout = payout(payoutId(payouts(s.ledgerId(), "").get(0)));
    assertThat(payout.path("amount").path("amount").asString()).isEqualTo("30.00");
    assertThat(payout.path("items").get(0).path("movement").asString()).isEqualTo("CAPTURE");
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void anAssemblyThatFailsMidwayResumesOnRestartWithoutPayingAnyoneTwice() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    UUID m2 = merchant(s.ledgerId(), "M2", "USD");
    UUID m3 = merchant(s.ledgerId(), "M3", "USD");
    for (UUID m : List.of(s.merchantId(), m2, m3)) {
      dailySettings(m, 2, "1.00", "USD");
    }
    List<UUID> captures =
        List.of(
            captureTransaction(capturedCard(s.merchantId(), "3.00", "USD")),
            captureTransaction(capturedCard(m2, "4.00", "USD")),
            captureTransaction(capturedCard(m3, "5.00", "USD")));
    settle(PO_A, s.ledgerId(), "USD", captures);
    LocalDate date = lastBusinessDay();
    observer.failWhenAssembledReaches.set(2);

    JobView failed = launchAssembly(s.ledgerId(), "USD", date);
    assertThat(failed.status()).isEqualTo("FAILED");
    assertThat(payouts(s.ledgerId(), "")).hasSize(1);
    assertThat(transactions(s.ledgerId(), "PAYOUT")).isEqualTo(1);

    JobView restarted = payoutJobs.restart(failed.executionId());
    assertThat(restarted.status()).isEqualTo("COMPLETED");
    assertThat(payouts(s.ledgerId(), "")).hasSize(3);
    assertThat(transactions(s.ledgerId(), "PAYOUT")).isEqualTo(3);
    assertThat(
            count(
                "SELECT count(*) FROM ledger.payout_items i JOIN ledger.payouts p"
                    + " ON p.id = i.payout_id WHERE p.ledger_id = ?",
                s.ledgerId()))
        .isEqualTo(3);
    assertThat(launchAssembly(s.ledgerId(), "USD", date).alreadyComplete()).isTrue();
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void anAssemblyLeftRunningByAProcessThatDiedIsResumedByTheNextLaunch() throws Exception {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    UUID m2 = merchant(s.ledgerId(), "M2", "USD");
    for (UUID m : List.of(s.merchantId(), m2)) {
      dailySettings(m, 2, "1.00", "USD");
    }
    List<UUID> captures =
        List.of(
            captureTransaction(capturedCard(s.merchantId(), "6.00", "USD")),
            captureTransaction(capturedCard(m2, "7.00", "USD")));
    settle(PO_A, s.ledgerId(), "USD", captures);
    LocalDate date = lastBusinessDay();
    observer.failWhenAssembledReaches.set(2);
    JobView interrupted = launchAssembly(s.ledgerId(), "USD", date);
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      assertThat(
              statement.executeUpdate(
                  "UPDATE batch.batch_job_execution SET status = 'STARTED', exit_code = 'UNKNOWN',"
                      + " exit_message = '', end_time = NULL WHERE job_execution_id = "
                      + interrupted.executionId()))
          .isEqualTo(1);
      assertThat(
              statement.executeUpdate(
                  "UPDATE batch.batch_step_execution SET status = 'STARTED',"
                      + " exit_code = 'EXECUTING', exit_message = '', end_time = NULL"
                      + " WHERE status = 'FAILED' AND job_execution_id = "
                      + interrupted.executionId()))
          .isEqualTo(1);
    }

    JobView resumed = launchAssembly(s.ledgerId(), "USD", date);

    assertThat(resumed.status()).isEqualTo("COMPLETED");
    assertThat(resumed.instanceId()).isEqualTo(interrupted.instanceId());
    assertThat(payoutJobs.status(interrupted.executionId()).status()).isEqualTo("FAILED");
    assertThat(payouts(s.ledgerId(), "")).hasSize(2);
    assertThat(transactions(s.ledgerId(), "PAYOUT")).isEqualTo(2);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aFileJobThatFailsBeforeOrAfterItsFileResumesAndNeverRecordsASecondFile() throws Exception {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    UUID a = capturedCard(s.merchantId(), "8.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    LocalDate date = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", date);

    observer.failFileRecorded.set(true);
    JobView beforeCommit = launchFile(s.ledgerId(), "USD", date);
    assertThat(beforeCommit.status()).isEqualTo("FAILED");
    assertThat(count("SELECT count(*) FROM ledger.payout_files WHERE ledger_id = ?", s.ledgerId()))
        .isZero();
    assertThat(payouts(s.ledgerId(), "?status=CREATED")).hasSize(1);

    observer.failFileWritten.set(true);
    JobView afterWrite = launchFile(s.ledgerId(), "USD", date);
    assertThat(afterWrite.status()).isEqualTo("FAILED");
    assertThat(afterWrite.fileSequence()).contains(1);
    assertThat(count("SELECT count(*) FROM ledger.payout_files WHERE ledger_id = ?", s.ledgerId()))
        .isEqualTo(1);
    UUID fileId = afterWrite.payoutFileId().orElseThrow();
    byte[] first = Files.readAllBytes(writtenFile(s.ledgerId(), fileId));

    JobView resumed = launchFile(s.ledgerId(), "USD", date);
    assertThat(resumed.status()).isEqualTo("COMPLETED");
    assertThat(resumed.fileSequence()).contains(1);
    assertThat(resumed.instanceId()).isEqualTo(afterWrite.instanceId());
    assertThat(count("SELECT count(*) FROM ledger.payout_files WHERE ledger_id = ?", s.ledgerId()))
        .isEqualTo(1);
    assertThat(Files.readAllBytes(writtenFile(s.ledgerId(), fileId))).isEqualTo(first);
    assertThat(payouts(s.ledgerId(), "?status=SUBMITTED")).hasSize(1);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aSecondLaunchWhileAJobOfTheDateRunsIsRefusedAndEachMerchantIsPaidOnce() throws Exception {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    UUID a = capturedCard(s.merchantId(), "6.00", "USD");
    settle(PO_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    LocalDate date = lastBusinessDay();
    observer.entered = new CountDownLatch(1);
    observer.release = new CountDownLatch(1);
    CountDownLatch entered = observer.entered;

    CompletableFuture<JobView> running =
        CompletableFuture.supplyAsync(() -> launchAssembly(s.ledgerId(), "USD", date));
    assertThat(entered.await(30, TimeUnit.SECONDS)).isTrue();
    try {
      assertThatThrownBy(() -> launchAssembly(s.ledgerId(), "USD", date))
          .isInstanceOfSatisfying(
              PayoutException.class,
              e -> assertThat(e.code()).isEqualTo(PayoutErrorCode.PAYOUT_JOB_RUNNING));
      assertThatThrownBy(() -> launchFile(s.ledgerId(), "USD", date))
          .isInstanceOfSatisfying(
              PayoutException.class,
              e -> assertThat(e.code()).isEqualTo(PayoutErrorCode.PAYOUT_JOB_RUNNING));
    } finally {
      observer.release.countDown();
    }
    assertThat(running.get(60, TimeUnit.SECONDS).status()).isEqualTo("COMPLETED");
    assertThat(payouts(s.ledgerId(), "")).hasSize(1);
  }

  @Test
  void theJobsRefuseAFuturePayoutDateAndTheApiReportsJobs() {
    Setup s = setUp(PO_A, SIM_A, "USD", 0, "0");
    LocalDate tomorrow = clock.instant().atZone(java.time.ZoneOffset.UTC).toLocalDate().plusDays(1);
    Response refused =
        post(
            "/v1/payout-jobs",
            admin,
            "{\"job\":\"ASSEMBLY\",\"ledgerId\":\"%s\",\"currency\":\"USD\",\"payoutDate\":\"%s\"}"
                .formatted(s.ledgerId(), tomorrow));
    assertThat(refused.status()).isEqualTo(422);
    assertThat(refused.code()).isEqualTo("INVALID_PAYOUT_JOB");

    Response ran =
        post(
            "/v1/payout-jobs",
            admin,
            "{\"job\":\"ASSEMBLY\",\"ledgerId\":\"%s\",\"currency\":\"USD\",\"payoutDate\":\"%s\"}"
                .formatted(s.ledgerId(), lastBusinessDay()));
    assertThat(ran.status()).as(ran.text()).isEqualTo(201);
    long execution = ran.json().path("executionId").asLong();
    Response status = get("/v1/payout-jobs/" + execution, admin);
    assertThat(status.status()).isEqualTo(200);
    assertThat(status.json().path("job").asString()).isEqualTo("ASSEMBLY");
    assertThat(status.json().path("status").asString()).isEqualTo("COMPLETED");
    Response file =
        post(
            "/v1/payout-jobs",
            admin,
            "{\"job\":\"FILE\",\"ledgerId\":\"%s\",\"currency\":\"USD\",\"payoutDate\":\"%s\"}"
                .formatted(s.ledgerId(), lastBusinessDay()));
    assertThat(file.status()).isEqualTo(422);
    assertThat(file.code()).isEqualTo("INVALID_PAYOUT_JOB");
    assertThat(post("/v1/payout-jobs/" + execution + "/restart", admin, null).code())
        .isEqualTo("PAYOUT_JOB_NOT_RESTARTABLE");
  }

  private static Path writtenFile(UUID ledgerId, UUID fileId) throws Exception {
    try (var files = Files.list(Path.of("build/payout-files-test").resolve(ledgerId.toString()))) {
      return files
          .filter(p -> p.getFileName().toString().endsWith(fileId + ".csv"))
          .findFirst()
          .orElseThrow();
    }
  }
}
