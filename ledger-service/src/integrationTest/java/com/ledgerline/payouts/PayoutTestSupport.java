package com.ledgerline.payouts;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.application.PayoutAssemblyService;
import com.ledgerline.payouts.application.PayoutAssemblyService.Outcome;
import com.ledgerline.payouts.application.PayoutJobService;
import com.ledgerline.payouts.application.PayoutJobService.JobView;
import com.ledgerline.payouts.application.PayoutRun;
import com.ledgerline.settlement.SettlementTestSupport;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Clock;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import tools.jackson.databind.JsonNode;

/**
 * Base of payout tests over real card and wallet payments, settled by the settlement job. Payout
 * dates are UTC business days of the {@code STL-UTC} calendar. The payout jobs refuse dates after
 * today, so tests that need a later payout date assemble through {@link PayoutAssemblyService}
 * directly, in a transaction of their own, exactly as one chunk of the job does.
 */
public abstract class PayoutTestSupport extends SettlementTestSupport {

  protected static final String TOKEN = "dtok_" + "abcdefghijklmnopqrstuvwx";
  protected static final String OTHER_TOKEN = "dtok_" + "zyxwvutsrqponmlkjihgfedc";

  @Autowired protected PayoutJobService payoutJobs;
  @Autowired protected PayoutAssemblyService assembly;
  @Autowired protected PlatformTransactionManager transactionManager;
  @Autowired protected LedgerQueryService ledgerQueries;
  @Autowired protected Clock clock;

  /** Today's UTC date, or the business day before it when today is not one. */
  protected LocalDate lastBusinessDay() {
    LocalDate today = clock.instant().atZone(ZoneOffset.UTC).toLocalDate();
    return UTC_CALENDAR.isBusinessDay(today) ? today : UTC_CALENDAR.previousBusinessDay(today);
  }

  protected Response putSettings(UUID merchantId, String body) {
    return put("/v1/merchants/" + merchantId + "/payout-settings", body);
  }

  /** DAILY settings on STL-UTC with no lag, the given wallet hold and minimum, enabled. */
  protected void dailySettings(UUID merchantId, int walletHold, String minimum, String currency) {
    Response r =
        putSettings(
            merchantId,
            """
            {"schedule":"DAILY","calendarCode":"%s","payoutLagBusinessDays":0,\
            "minimumPayout":{"amount":"%s","currency":"%s"},"destinationToken":"%s",\
            "destinationLast4":"6789","payoutsEnabled":true,"walletHoldBusinessDays":%d}\
            """
                .formatted(CALENDAR, minimum, currency, TOKEN, walletHold));
    assertThat(r.status()).as(r.text()).isEqualTo(200);
  }

  protected UUID merchant(UUID ledgerId, String code, String currency) {
    Response merchant =
        post(
            "/v1/ledgers/" + ledgerId + "/merchants",
            admin,
            """
            {"code":"%s","name":"Merchant %s","currency":"%s","feeBps":0,\
            "feeFixed":{"amount":"0","currency":"%s"}}\
            """
                .formatted(code, code, currency, currency));
    assertThat(merchant.status()).as(merchant.text()).isEqualTo(201);
    return UUID.fromString(merchant.json().path("id").asString());
  }

  protected UUID capturedCard(UUID merchantId, String amount, String currency) {
    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            """
            {"merchantId":"%s","amount":{"amount":"%s","currency":"%s"},"method":"CARD",\
            "cardToken":"tok_visa_ok","captureMode":"AUTOMATIC"}\
            """
                .formatted(merchantId, amount, currency));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    assertThat(created.json().path("status").asString()).isEqualTo("CAPTURED");
    return id(created);
  }

  /**
   * Runs the settlement job that settles the given ledger transactions: the batch of their
   * settlement date, or, when that batch has closed already, the next business day's, where they
   * settle late.
   */
  protected void settle(String integration, UUID ledgerId, String currency, List<UUID> txns) {
    LocalDate date = settlementDateOf(txns);
    while (count(
            "SELECT count(*) FROM ledger.settlement_batches WHERE ledger_id = ? AND currency = '"
                + currency
                + "' AND status = 'CLOSED' AND settlement_date = '"
                + date
                + "'",
            ledgerId)
        > 0) {
      date = UTC_CALENDAR.nextBusinessDay(date);
    }
    assertThat(launch(integration, ledgerId, CurrencyCode.of(currency), date).status())
        .isEqualTo("COMPLETED");
  }

  /** Assembles every merchant of the ledger and currency for the date, one transaction each. */
  protected Map<UUID, Outcome> assemble(UUID ledgerId, String currency, LocalDate date) {
    PayoutRun run =
        new PayoutRun(
            LedgerId.of(ledgerId),
            ledgerQueries.currency(CurrencyCode.of(currency)).orElseThrow(),
            date,
            PRINCIPAL);
    List<UUID> merchants =
        rows(
                "SELECT merchant_id::text FROM ledger.merchant_payout_settings"
                    + " WHERE ledger_id = ? ORDER BY merchant_id",
                ledgerId)
            .stream()
            .map(UUID::fromString)
            .toList();
    Map<UUID, Outcome> outcomes = new LinkedHashMap<>();
    TransactionTemplate tx = new TransactionTemplate(transactionManager);
    for (UUID m : merchants) {
      outcomes.put(m, tx.execute(status -> assembly.assemble(run, m).outcome()));
    }
    return outcomes;
  }

  protected JobView launchAssembly(UUID ledgerId, String currency, LocalDate date) {
    return payoutJobs.launchAssembly(
        LedgerId.of(ledgerId), CurrencyCode.of(currency), date, PRINCIPAL);
  }

  protected JobView launchFile(UUID ledgerId, String currency, LocalDate date) {
    return payoutJobs.launchFile(LedgerId.of(ledgerId), CurrencyCode.of(currency), date, PRINCIPAL);
  }

  protected JsonNode payouts(UUID ledgerId, String query) {
    Response r = get("/v1/ledgers/" + ledgerId + "/payouts" + query, admin);
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    return r.json().path("payouts");
  }

  protected JsonNode payout(UUID payoutId) {
    Response r = get("/v1/payouts/" + payoutId, admin);
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    return r.json();
  }

  protected JsonNode balance(UUID merchantId) {
    Response r = get("/v1/merchants/" + merchantId + "/payout-balance", admin);
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    return r.json();
  }

  protected static long transactions(UUID ledgerId, String kind) {
    return count(
        "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = ? AND kind = '"
            + kind
            + "'",
        ledgerId);
  }

  protected static long payoutEvents(UUID payoutId) {
    return count(
        "SELECT count(*) FROM ledger.outbox_events o JOIN ledger.payout_events e"
            + " ON e.id = o.source_id WHERE o.source_table = 'payout_events' AND e.payout_id = ?",
        payoutId);
  }

  protected static UUID payoutId(JsonNode payout) {
    return UUID.fromString(payout.path("id").asString());
  }

  protected UUID merchantPayable(Setup s) {
    return UUID.fromString(
        text("SELECT payable_account_id::text FROM ledger.merchants WHERE id = ?", s.merchantId()));
  }

  protected UUID inTransit(Setup s) {
    return UUID.fromString(
        text(
            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND currency = 'USD'"
                + " AND system_role = 'PAYOUTS_IN_TRANSIT'",
            s.ledgerId()));
  }
}
