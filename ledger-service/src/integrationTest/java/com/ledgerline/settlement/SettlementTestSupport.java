package com.ledgerline.settlement;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.PaymentsApiTest;
import com.ledgerline.payments.Simulator;
import com.ledgerline.settlement.application.SettlementJobService;
import com.ledgerline.settlement.application.SettlementJobService.JobView;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

/**
 * Base of settlement tests over real card payments processed by the in-JVM simulators. Items settle
 * on the UTC calendar {@code STL-UTC} with lag 0, so the settlement date of an item is computed
 * here from its recorded time with the same pure function the job uses. Integrations and their
 * settlement terms are shared by every ledger of the database, so each test class uses integration
 * codes of its own.
 */
public abstract class SettlementTestSupport extends PaymentsApiTest {

  protected static final String STL_A = "STL-A";
  protected static final String STL_B = "STL-B";
  protected static final String CALENDAR = "STL-UTC";
  protected static final LocalTime CUTOFF = LocalTime.of(23, 59);
  protected static final CurrencyCode USD = CurrencyCode.of("USD");
  protected static final CurrencyCode EUR = CurrencyCode.of("EUR");
  protected static final BusinessCalendar UTC_CALENDAR =
      new BusinessCalendar(CALENDAR, ZoneOffset.UTC, Set.of());
  protected static final PrincipalId PRINCIPAL = TestPrincipals.SYSTEM;

  @Autowired protected SettlementJobService settlementJobs;
  @Autowired protected VerificationService verification;

  protected record Setup(
      UUID ledgerId,
      UUID merchantId,
      UUID receivable,
      UUID clearing,
      UUID feeExpense,
      UUID wallet,
      UUID bankCash) {}

  @BeforeEach
  void createCalendar() {
    Response calendar =
        post(
            "/v1/business-calendars",
            admin,
            "{\"code\":\"%s\",\"timeZone\":\"UTC\"}".formatted(CALENDAR));
    assertThat(calendar.status()).as(calendar.text()).isIn(201, 409);
  }

  protected Setup setUp(
      String integration, Simulator simulator, String currency, int bps, String fixed) {
    return setUp(integration, simulator, currency, bps, fixed, 0);
  }

  /** A ledger with one merchant and one processor of {@code integration} at {@code priority}. */
  protected Setup setUp(
      String integration,
      Simulator simulator,
      String currency,
      int bps,
      String fixed,
      int priority) {
    LedgerFixture ledger = createLedger(admin, currency);
    Response merchant =
        post(
            "/v1/ledgers/" + ledger.ledgerId() + "/merchants",
            admin,
            """
            {"code":"M1","name":"Merchant one","currency":"%s","feeBps":0,\
            "feeFixed":{"amount":"0","currency":"%s"}}\
            """
                .formatted(currency, currency));
    assertThat(merchant.status()).as(merchant.text()).isEqualTo(201);
    UUID receivable =
        addProcessor(ledger.ledgerId(), integration, simulator, currency, bps, fixed, priority);
    return new Setup(
        ledger.ledgerId(),
        UUID.fromString(merchant.json().path("id").asString()),
        receivable,
        ledger.account("SETTLEMENT_CLEARING"),
        ledger.account("PROCESSOR_FEE_EXPENSE"),
        ledger.account("CUSTOMER_WALLETS"),
        ledger.account("BANK_CASH"));
  }

  /**
   * Registers {@code integration} on {@code simulator} with settlement terms and a fee schedule,
   * and a processor of it in the ledger at {@code priority}; returns the processor's receivable
   * account. New payments route to the lowest priority, so a processor added below the existing
   * ones takes the ledger's next payments.
   */
  protected UUID addProcessor(
      UUID ledgerId,
      String integration,
      Simulator simulator,
      String currency,
      int bps,
      String fixed,
      int priority) {
    integration(integration, simulator.url());
    Response processor =
        post(
            "/v1/ledgers/" + ledgerId + "/processors",
            admin,
            "{\"integrationCode\":\"%s\",\"currency\":\"%s\",\"priority\":%d,\"enabled\":true}"
                .formatted(integration, currency, priority));
    assertThat(processor.status()).as(processor.text()).isEqualTo(201);
    Response terms =
        put(
            "/v1/processor-integrations/%s/settlement-terms/%s".formatted(integration, currency),
            "{\"calendar\":\"%s\",\"cutoffLocalTime\":\"23:59\",\"settlementLagBusinessDays\":0}"
                .formatted(CALENDAR));
    assertThat(terms.status()).as(terms.text()).isEqualTo(200);
    Response fees =
        put(
            "/v1/processor-integrations/%s/fee-schedules/%s".formatted(integration, currency),
            "{\"feeBps\":%d,\"feeFixed\":{\"amount\":\"%s\",\"currency\":\"%s\"},\"refundFeePolicy\":\"NONE\"}"
                .formatted(bps, fixed, currency));
    assertThat(fees.status()).as(fees.text()).isEqualTo(200);
    return UUID.fromString(processor.json().path("receivableAccountId").asString());
  }

  protected Response put(String path, String body) {
    return call(org.springframework.http.HttpMethod.PUT, path, admin, Map.of(), body);
  }

  protected UUID capturedCard(Setup s, String amount, String currency) {
    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            """
            {"merchantId":"%s","amount":{"amount":"%s","currency":"%s"},"method":"CARD",\
            "cardToken":"tok_visa_ok","captureMode":"AUTOMATIC"}\
            """
                .formatted(s.merchantId(), amount, currency));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    assertThat(created.json().path("status").asString()).isEqualTo("CAPTURED");
    return id(created);
  }

  protected UUID refunded(UUID paymentId, String amount, String currency) {
    Response response =
        postWithKey(
            "/v1/payments/" + paymentId + "/refunds",
            admin,
            UUID.randomUUID().toString(),
            "{\"amount\":{\"amount\":\"%s\",\"currency\":\"%s\"},\"reason\":\"test\"}"
                .formatted(amount, currency));
    assertThat(response.status()).as(response.text()).isIn(200, 201, 202);
    UUID refundId = id(response);
    awaitRefund(refundId, "SUCCEEDED", java.time.Duration.ofSeconds(10));
    return refundId;
  }

  /** The settlement date of the items recorded by these ledger transactions; all must agree. */
  protected static LocalDate settlementDateOf(List<UUID> transactionIds) {
    SettlementTerms terms = new SettlementTerms(UUID.randomUUID(), USD, CALENDAR, CUTOFF, 0);
    List<LocalDate> dates = new ArrayList<>();
    for (UUID id : transactionIds) {
      Instant at =
          Instant.ofEpochSecond(
              0,
              Long.parseLong(
                      text(
                          "SELECT (extract(epoch FROM effective_at) * 1000000)::bigint"
                              + " FROM ledger.ledger_transactions WHERE id = ?",
                          id))
                  * 1000);
      dates.add(SettlementDates.settlementDate(at, terms, UTC_CALENDAR));
    }
    assertThat(dates).as("items of one batch").containsOnly(dates.get(0));
    return dates.get(0);
  }

  protected static UUID captureTransaction(UUID paymentId) {
    return UUID.fromString(
        text(
            "SELECT capture_transaction_id::text FROM ledger.payment_intents WHERE id = ?",
            paymentId));
  }

  protected static UUID refundTransaction(UUID refundId) {
    return UUID.fromString(
        text(
            "SELECT refund_transaction_id::text FROM ledger.payment_refunds WHERE id = ?",
            refundId));
  }

  protected static String text(String sql, Object parameter) {
    try (Connection connection = connectAsOwner();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      statement.setObject(1, parameter);
      try (ResultSet rs = statement.executeQuery()) {
        assertThat(rs.next()).as(sql).isTrue();
        return rs.getString(1);
      }
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }

  protected static List<String> rows(String sql, Object parameter) {
    try (Connection connection = connectAsOwner();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      statement.setObject(1, parameter);
      List<String> out = new ArrayList<>();
      try (ResultSet rs = statement.executeQuery()) {
        int columns = rs.getMetaData().getColumnCount();
        while (rs.next()) {
          List<String> row = new ArrayList<>();
          for (int i = 1; i <= columns; i++) {
            row.add(rs.getString(i));
          }
          out.add(String.join("|", row));
        }
      }
      return out;
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }

  protected JsonNode onlyBatch(UUID ledgerId) {
    Response list = get("/v1/ledgers/" + ledgerId + "/settlement-batches", admin);
    assertThat(list.status()).as(list.text()).isEqualTo(200);
    assertThat(list.json().path("batches")).hasSize(1);
    return batch(UUID.fromString(list.json().path("batches").get(0).path("id").asString()));
  }

  protected JsonNode batch(UUID batchId) {
    Response batch = get("/v1/settlement-batches/" + batchId, admin);
    assertThat(batch.status()).as(batch.text()).isEqualTo(200);
    return batch.json();
  }

  protected JsonNode batchOn(UUID ledgerId, LocalDate date) {
    Response list =
        get("/v1/ledgers/" + ledgerId + "/settlement-batches?from=" + date + "&to=" + date, admin);
    assertThat(list.status()).as(list.text()).isEqualTo(200);
    assertThat(list.json().path("batches")).hasSize(1);
    return batch(UUID.fromString(list.json().path("batches").get(0).path("id").asString()));
  }

  protected static long settlementTransactions(UUID ledgerId) {
    return count(
        "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = ? AND kind = 'SETTLEMENT'",
        ledgerId);
  }

  protected static long closedEvents(UUID batchId) {
    return count(
        "SELECT count(*) FROM ledger.outbox_events WHERE source_table = 'settlement_batches'"
            + " AND source_id = ?",
        batchId);
  }

  protected void assertVerifiesClean(UUID ledgerId) {
    VerificationRun run =
        verification.run(LedgerId.of(ledgerId), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }

  protected JobView launch(
      String integration, UUID ledgerId, CurrencyCode currency, LocalDate date) {
    return settlementJobs.launch(integration, LedgerId.of(ledgerId), currency, date, PRINCIPAL);
  }
}
