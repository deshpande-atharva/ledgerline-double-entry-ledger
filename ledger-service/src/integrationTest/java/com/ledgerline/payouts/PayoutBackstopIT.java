package com.ledgerline.payouts;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyLong;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.doAnswer;
import static org.mockito.Mockito.doReturn;

import com.ledgerline.ledger.application.PayoutPostings;
import com.ledgerline.ledger.application.PayoutPostings.PostedPayout;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.payouts.application.PayoutAssemblyService.Outcome;
import com.ledgerline.payouts.application.PayoutIntegrityIncidents;
import com.ledgerline.payouts.application.PayoutRun;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.Warning;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean;
import org.springframework.test.util.AopTestUtils;
import org.springframework.transaction.support.TransactionTemplate;
import tools.jackson.databind.JsonNode;

/**
 * Payout writes the database rejects at commit after they passed the application's checks: an
 * unfunded payout (LL155) and an inconsistent one (LL152). The integration {@code PO-K} belongs to
 * this class alone.
 */
@ExtendWith(OutputCaptureExtension.class)
class PayoutBackstopIT extends PayoutTestSupport {

  private static final String PO_K = "PO-K";

  @MockitoSpyBean PayoutPostings postings;
  @Autowired PayoutIntegrityIncidents incidents;
  @Autowired MeterRegistry registry;

  @Test
  void anInconsistentPayoutWriteIsA500WithARecordedCriticalIncident(CapturedOutput output)
      throws SQLException {
    Setup s = setUp(PO_K, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    settle(
        PO_K,
        s.ledgerId(),
        "USD",
        List.of(captureTransaction(capturedCard(s.merchantId(), "12.00", "USD"))));
    LocalDate date = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", date);
    launchFile(s.ledgerId(), "USD", date);
    UUID payout = payoutId(payouts(s.ledgerId(), "").get(0));
    try (Connection owner = connectAsOwner()) {
      owner.setAutoCommit(false);
      try (Statement statement = owner.createStatement()) {
        statement.execute("ALTER TABLE ledger.payouts DISABLE TRIGGER USER");
        statement.execute(
            "UPDATE ledger.payouts SET amount_minor = amount_minor + 1 WHERE id = '"
                + payout
                + "'");
        statement.execute("ALTER TABLE ledger.payouts ENABLE TRIGGER USER");
      }
      owner.commit();
    }
    double before = backstops("payouts_consistent");
    long criticalBefore = incidents.reviewItemCounts().get(ReviewSeverity.CRITICAL);

    Response r = post("/v1/payouts/" + payout + "/paid", admin, null);

    assertThat(r.status()).as(r.text()).isEqualTo(500);
    assertThat(r.code()).isEqualTo("PAYOUT_INTEGRITY_VIOLATION");
    assertThat(payout(payout).path("status").asString()).isEqualTo("SUBMITTED");
    assertThat(backstops("payouts_consistent")).isEqualTo(before + 1);
    assertThat(incidents.reviewItemCounts().get(ReviewSeverity.CRITICAL))
        .isEqualTo(criticalBefore + 1);
    assertThat(output.getOut())
        .contains("ERROR")
        .contains("Payout integrity violation rejected at commit: operation=MARK_PAID")
        .contains("payoutId=" + payout);

    JsonNode open =
        get("/v1/ledgers/" + s.ledgerId() + "/payout-incidents?open=true", admin).json();
    assertThat(open).hasSize(1);
    JsonNode incident = open.get(0);
    assertThat(incident.path("payoutId").asString()).isEqualTo(payout.toString());
    assertThat(incident.path("operation").asString()).isEqualTo("MARK_PAID");
    assertThat(incident.path("sqlState").asString()).isEqualTo("LL152");
    assertThat(incident.path("resolvedAt").isNull()).isTrue();

    VerificationRun run =
        verification.run(LedgerId.of(s.ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
    List<Warning> critical =
        run.warnings().stream()
            .filter(w -> w.check().equals(ReviewSeverity.PAYOUT_INTEGRITY_INCIDENT))
            .toList();
    assertThat(critical).hasSize(1);
    assertThat(critical.get(0).severity()).isEqualTo(ReviewSeverity.CRITICAL);
    assertThat(critical.get(0).detail())
        .containsEntry("incidentId", incident.path("id").asString())
        .containsEntry("payoutId", payout.toString());

    String id = incident.path("id").asString();
    assertThat(post("/v1/payout-incidents/" + id + "/resolve", admin, "{\"note\":\" \"}").status())
        .isEqualTo(400);
    Response resolved =
        post("/v1/payout-incidents/" + id + "/resolve", admin, "{\"note\":\"amount repaired\"}");
    assertThat(resolved.status()).as(resolved.text()).isEqualTo(200);
    assertThat(resolved.json().path("resolutionNote").asString()).isEqualTo("amount repaired");
    Response again = post("/v1/payout-incidents/" + id + "/resolve", admin, "{\"note\":\"other\"}");
    assertThat(again.json().path("resolutionNote").asString()).isEqualTo("amount repaired");
    assertThat(incidents.reviewItemCounts().get(ReviewSeverity.CRITICAL)).isEqualTo(criticalBefore);
    assertThat(get("/v1/ledgers/" + s.ledgerId() + "/payout-incidents?open=true", admin).json())
        .isEmpty();
    assertThat(
            post(
                    "/v1/payout-incidents/" + UUID.randomUUID() + "/resolve",
                    admin,
                    "{\"note\":\"x\"}")
                .code())
        .isEqualTo("PAYOUT_INCIDENT_NOT_FOUND");
    assertThat(
            post(
                    "/v1/payout-incidents/" + id + "/resolve",
                    issueKey(com.ledgerline.security.Scope.LEDGER_READ),
                    "{\"note\":\"x\"}")
                .status())
        .isEqualTo(403);
  }

  @Test
  void anUnfundedPayoutPassingTheApplicationChecksIsInsufficientMerchantBalance() {
    Setup s = setUp(PO_K, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    settle(
        PO_K,
        s.ledgerId(),
        "USD",
        List.of(captureTransaction(capturedCard(s.merchantId(), "20.00", "USD"))));
    UUID payable = merchantPayable(s);
    UUID suspense =
        UUID.fromString(
            text(
                "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND code = 'SUSPENSE'",
                s.ledgerId()));
    Response drained =
        postTransaction(
            s.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(payable, suspense, "15.00", "USD"));
    assertThat(drained.status()).as(drained.text()).isEqualTo(201);

    PayoutPostings spy = AopTestUtils.getTargetObject(postings);
    doReturn(Long.MAX_VALUE).when(spy).availableMinor(any());
    doAnswer(
            call -> {
              PostedPayout real = (PostedPayout) call.callRealMethod();
              return new PostedPayout(real.transactionId(), real.effectiveAt(), Long.MAX_VALUE);
            })
        .when(spy)
        .postPayout(any(), any(), any(), any(), anyLong(), anyString(), anyString());
    double before = backstops("payouts_funded");
    LocalDate date = lastBusinessDay();
    PayoutRun run =
        new PayoutRun(
            LedgerId.of(s.ledgerId()),
            ledgerQueries.currency(CurrencyCode.of("USD")).orElseThrow(),
            date,
            com.ledgerline.payouts.application.PayoutJobService.SYSTEM_PRINCIPAL);

    assertThatThrownBy(() ->
            new TransactionTemplate(transactionManager)
                .execute(status -> assembly.assemble(run, s.merchantId())))
        .isInstanceOfSatisfying(
            PayoutException.class,
            e -> assertThat(e.code()).isEqualTo(PayoutErrorCode.INSUFFICIENT_MERCHANT_BALANCE));
    assertThat(backstops("payouts_funded")).isEqualTo(before + 1);
    assertThat(payouts(s.ledgerId(), "")).isEmpty();
    assertThat(postedBalance(payable)).isEqualTo(500);
    assertVerifiesClean(s.ledgerId());

    org.mockito.Mockito.reset(spy);
    assertThat(assemble(s.ledgerId(), "USD", date))
        .containsEntry(s.merchantId(), Outcome.INSUFFICIENT_BALANCE);
  }

  private double backstops(String constraint) {
    Counter counter =
        registry
            .find("ledger.database.backstop.rejections")
            .tag("constraint", constraint)
            .tag("mapped", "true")
            .counter();
    return counter == null ? 0 : counter.count();
  }
}
