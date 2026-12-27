package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.reconciliation.application.ReconciliationConsistencyReader;
import com.ledgerline.reconciliation.domain.RuleSet;
import com.ledgerline.security.Scope;
import com.ledgerline.verification.VerificationRun;
import io.ledgerline.simulator.BankStatementGenerator;
import io.ledgerline.simulator.BankStatementGenerator.AgreedFee;
import io.ledgerline.simulator.BankStatementGenerator.PaidPayout;
import io.ledgerline.simulator.SettlementTermsConfig;
import io.ledgerline.simulator.StatementFormat;
import java.time.LocalDate;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

class BankStatementReconciliationIT extends ReconciliationTestSupport {

  private static final String BS_A = "BS-A";
  private static final SettlementTermsConfig TERMS = simulatorTerms("USD", 250, 10);

  @Autowired private ReconciliationConsistencyReader reviewItems;

  private record Flow(Setup s, List<UUID> payments, LocalDate date, long net, JsonNode payout) {}

  /** Two captures settled in one batch and the merchant's payout of them, marked PAID. */
  private Flow paidFlow() {
    Setup s = setUp(BS_A, SIM_A, "USD", 250, "0.10");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    List<UUID> payments =
        List.of(capturedCard(s, "100.00", "USD"), capturedCard(s, "50.00", "USD"));
    List<UUID> txns =
        payments.stream().map(BankStatementReconciliationIT::captureTransaction).toList();
    settle(BS_A, s.ledgerId(), "USD", txns);
    LocalDate date = settlementDateOf(txns);
    long net = onlyBatch(s.ledgerId()).path("net").path("amount").asLong(-1);
    net =
        Long.parseLong(
            text(
                "SELECT net_minor::text FROM ledger.settlement_batches WHERE ledger_id = ?",
                s.ledgerId()));
    launchAssembly(s.ledgerId(), "USD", lastBusinessDay());
    launchFile(s.ledgerId(), "USD", lastBusinessDay());
    JsonNode payout = payouts(s.ledgerId(), "?status=SUBMITTED").get(0);
    Response paid = post("/v1/payouts/" + payoutId(payout) + "/paid", admin, null);
    assertThat(paid.status()).as(paid.text()).isEqualTo(200);
    return new Flow(s, payments, date, net, payout);
  }

  private static long payoutAmount(JsonNode payout) {
    return new java.math.BigDecimal(payout.path("amount").path("amount").asString())
        .movePointRight(2)
        .longValueExact();
  }

  private String simulated(Flow f, LocalDate date, long opening, AgreedFee fee) {
    return simulated(f, date, opening, fee, StatementFormat.LLBANKSTMT, Map.of());
  }

  private String simulated(
      Flow f,
      LocalDate date,
      long opening,
      AgreedFee fee,
      StatementFormat format,
      Map<io.ledgerline.simulator.BankDiscrepancy, Double> rates) {
    return new BankStatementGenerator()
        .generate(
            "ACC-1",
            "USD",
            date,
            opening,
            BankStatementGenerator.deposits(BS_A, operationsOf(SIM_A, f.payments()), TERMS),
            List.of(new PaidPayout(payoutId(f.payout()), payoutAmount(f.payout()))),
            fee,
            TERMS,
            1,
            rates)
        .content(format);
  }

  private UUID inTransitAccount(Setup s) {
    return inTransit(s);
  }

  private UUID bankFeeExpense(UUID ledgerId) {
    return UUID.fromString(
        text(
            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND currency = 'USD'"
                + " AND system_role = 'BANK_FEE_EXPENSE'",
            ledgerId));
  }

  private String resolve(UUID ledgerId, String breakId, String body) {
    Response r =
        post(
            "/v1/ledgers/" + ledgerId + "/reconciliation-breaks/" + breakId + "/resolve",
            admin,
            body);
    return r.status() + " " + (r.status() == 200 ? r.json().path("status").asString() : r.code());
  }

  private static JsonNode only(JsonNode array, String kind) {
    return stream(array)
        .filter(b -> b.path("kind").asString().equals(kind))
        .findFirst()
        .orElseThrow();
  }

  @Test
  void matchedLinesRecognizeBankCashOnceAndClearTheClearingAndInTransitAccounts() {
    Flow f = paidFlow();
    Setup s = f.s();
    assertThat(postedBalance(s.clearing())).isEqualTo(f.net());
    assertThat(postedBalance(inTransitAccount(s))).isEqualTo(payoutAmount(f.payout()));
    String content = simulated(f, f.date(), 1_000_000, new AgreedFee("SERVICE", 2_500));

    JsonNode file = uploaded(s.ledgerId(), "BANK_STATEMENT", BANK, content);

    assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");
    assertThat(classifications("bank_statement_lines", fileId(file)))
        .containsExactlyInAnyOrder("DEPOSIT_MATCHED", "PAYOUT_MATCHED", "FEE_MATCHED");
    assertThat(bankTransactions(s.ledgerId())).isEqualTo(3);
    assertThat(transactions(s.ledgerId(), "BANK_DEPOSIT")).isEqualTo(1);
    assertThat(transactions(s.ledgerId(), "PAYOUT_CLEARED")).isEqualTo(1);
    assertThat(transactions(s.ledgerId(), "BANK_FEE")).isEqualTo(1);
    assertThat(postedBalance(s.bankCash())).isEqualTo(f.net() - payoutAmount(f.payout()) - 2_500);
    assertThat(postedBalance(s.clearing())).isZero();
    assertThat(postedBalance(inTransitAccount(s))).isZero();
    assertThat(postedBalance(bankFeeExpense(s.ledgerId()))).isEqualTo(2_500);
    assertThat(breaks(s.ledgerId(), "")).isEmpty();
    assertThat(
            count(
                "SELECT count(*) FROM ledger.bank_statement_lines l"
                    + " JOIN ledger.ledger_transactions t ON t.id = l.transaction_id"
                    + " WHERE l.file_id = ? AND t.external_reference = 'bank-line:' || l.id",
                fileId(file)))
        .isEqualTo(3);
    assertVerifiesClean(s.ledgerId());

    Response again = upload(s.ledgerId(), "BANK_STATEMENT", BANK, content.getBytes());
    assertThat(again.status()).isEqualTo(200);
    Response retried =
        post(
            "/v1/ledgers/" + s.ledgerId() + "/inbound-files/" + fileId(file) + "/reconcile",
            admin,
            null);
    assertThat(retried.status()).isEqualTo(200);
    assertThat(bankTransactions(s.ledgerId())).isEqualTo(3);

    String next =
        statement(
            "USD",
            f.date().plusDays(1),
            file.path("closingBalanceMinor").asLong(),
            List.of(
                f.date().plusDays(1)
                    + ",B-DUP,PROCESSOR SETTLEMENT,"
                    + f.net()
                    + ","
                    + depositReference(BS_A, f.date())));
    JsonNode replayed = uploaded(s.ledgerId(), "BANK_STATEMENT", BANK, next);
    assertThat(classifications("bank_statement_lines", fileId(replayed)))
        .containsExactly("DUPLICATE_LINE");
    assertThat(bankTransactions(s.ledgerId())).isEqualTo(3);
    assertThat(openBreakKinds(s.ledgerId())).containsExactly("DUPLICATE_LINE");
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void unmatchedLinesAreBreaksThatPostNothingAndAWriteOffLinksAnAdjustmentOfBankCash() {
    Flow f = paidFlow();
    Setup s = f.s();
    LocalDate d = f.date();
    String party = "PAYOUT:" + payoutId(f.payout());
    String content =
        statement(
            "USD",
            d,
            0,
            List.of(
                d + ",X-1,PROCESSOR SETTLEMENT," + (f.net() + 1) + "," + depositReference(BS_A, d),
                d + ",X-2,INCOMING TRANSFER,4200,REF-9",
                d + ",X-3,MERCHANT PAYOUT," + -(payoutAmount(f.payout()) - 5) + "," + party,
                d + ",X-4,UNEXPLAINED CHARGE,-700,FEE",
                d + ",X-4,UNEXPLAINED CHARGE,-700,FEE",
                d + ",X-5,OUTGOING TRANSFER,-300,REF-10"));

    JsonNode file = uploaded(s.ledgerId(), "BANK_STATEMENT", BANK, content);

    assertThat(classifications("bank_statement_lines", fileId(file)))
        .containsExactly(
            "DEPOSIT_AMOUNT_MISMATCH",
            "UNEXPECTED_CREDIT",
            "PAYOUT_AMOUNT_MISMATCH",
            "UNEXPLAINED_FEE",
            "DUPLICATE_LINE",
            "UNEXPECTED_DEBIT");
    assertThat(bankTransactions(s.ledgerId())).isZero();
    assertThat(postedBalance(s.bankCash())).isZero();
    assertThat(openBreakKinds(s.ledgerId()))
        .containsExactly(
            "DEPOSIT_AMOUNT_MISMATCH",
            "DUPLICATE_LINE",
            "PAYOUT_AMOUNT_MISMATCH",
            "UNEXPECTED_CREDIT",
            "UNEXPECTED_DEBIT",
            "UNEXPLAINED_FEE");
    assertVerifiesClean(s.ledgerId());

    LocalDate d2 = d.plusDays(2);
    long closing =
        Long.parseLong(
            text(
                "SELECT closing_balance_minor::text FROM ledger.inbound_files WHERE id = ?",
                fileId(file)));
    uploaded(
        s.ledgerId(),
        "BANK_STATEMENT",
        BANK,
        statement("USD", d2, closing, List.of(d2 + ",X-6,INTEREST,1,REF-11")));
    assertThat(openBreakKinds(s.ledgerId()))
        .doesNotContain("MISSING_DEPOSIT", "MISSING_PAYOUT_DEBIT");
    assertThat(
            rows(
                "SELECT subject_type || ':' || status || ':' || (break_id IS NOT NULL)"
                    + " FROM ledger.reconciliation_expectations WHERE ledger_id = ?"
                    + " ORDER BY subject_type",
                s.ledgerId()))
        .containsExactly("BATCH_DEPOSIT:BREAK:true", "PAYOUT_DEBIT:BREAK:true");

    JsonNode fee = only(breaks(s.ledgerId(), "?open=true"), "UNEXPLAINED_FEE");
    String breakId = fee.path("id").asString();
    assertThat(resolve(s.ledgerId(), breakId, "{\"resolution\":\"WRITTEN_OFF\",\"note\":\"x\"}"))
        .isEqualTo("422 RESOLUTION_REQUIRES_APPROVAL");
    UUID unrelated = captureTransaction(f.payments().get(0));
    assertThat(
            resolve(
                s.ledgerId(),
                breakId,
                "{\"resolution\":\"WRITTEN_OFF\",\"note\":\"x\",\"adjustmentTransactionId\":\"%s\"}"
                    .formatted(unrelated)))
        .isEqualTo("422 RESOLUTION_REQUIRES_APPROVAL");
    String entries =
        """
        [{"accountId":"%s","direction":"DEBIT","amount":{"amount":"7.00","currency":"USD"}},\
        {"accountId":"%s","direction":"CREDIT","amount":{"amount":"7.00","currency":"USD"}}]\
        """
            .formatted(bankFeeExpense(s.ledgerId()), s.bankCash());
    Response direct =
        postTransaction(
            s.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            """
            {"kind":"ADJUSTMENT","reason":"unexplained bank charge","adjustsTransactionId":"%s",\
            "entries":%s}\
            """
                .formatted(unrelated, entries));
    assertThat(direct.status()).as(direct.text()).isEqualTo(422);
    assertThat(direct.code()).isEqualTo("ADJUSTMENT_REQUIRES_APPROVAL");

    Response proposed =
        postIdempotent(
            "/v1/ledgers/" + s.ledgerId() + "/approval-requests",
            admin,
            UUID.randomUUID().toString(),
            """
            {"action":"WRITE_OFF","reason":"unexplained bank charge","breakId":"%s",\
            "adjustment":{"description":"bank charge","adjustsTransactionId":"%s","entries":%s}}\
            """
                .formatted(breakId, unrelated, entries));
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);
    assertThat(proposed.json().path("status").asString()).isEqualTo("PROPOSED");
    assertThat(
            get("/v1/ledgers/" + s.ledgerId() + "/reconciliation-breaks/" + breakId, admin)
                .json()
                .path("status")
                .asString())
        .isEqualTo("OPEN");
    Response approved =
        postIdempotent(
            "/v1/approval-requests/" + proposed.json().path("id").asString() + "/approve",
            issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE),
            UUID.randomUUID().toString(),
            "{\"note\":\"charge accepted\"}");
    assertThat(approved.status()).as(approved.text()).isEqualTo(200);
    assertThat(approved.json().path("status").asString()).isEqualTo("EXECUTED");
    String adjustmentId = approved.json().path("executedTransactionId").asString();
    String body =
        "{\"resolution\":\"WRITTEN_OFF\",\"note\":\"charge accepted\",\"adjustmentTransactionId\":\"%s\"}"
            .formatted(adjustmentId);

    assertThat(resolve(s.ledgerId(), breakId, body)).isEqualTo("200 RESOLVED");
    assertThat(resolve(s.ledgerId(), breakId, "{\"resolution\":\"FALSE_POSITIVE\",\"note\":\"y\"}"))
        .isEqualTo("409 BREAK_ALREADY_RESOLVED");
    JsonNode resolved =
        get("/v1/ledgers/" + s.ledgerId() + "/reconciliation-breaks/" + breakId, admin).json();
    assertThat(resolved.path("resolution").asString()).isEqualTo("WRITTEN_OFF");
    assertThat(resolved.path("adjustmentTransactionId").asString()).isEqualTo(adjustmentId);
    assertThat(
            count(
                "SELECT count(*) FROM ledger.outbox_events WHERE aggregate_id = ?"
                    + " AND event_type = 'ReconciliationBreakResolved'",
                UUID.fromString(breakId)))
        .isEqualTo(1);
    JsonNode credit = only(breaks(s.ledgerId(), "?open=true"), "UNEXPECTED_CREDIT");
    assertThat(
            resolve(
                s.ledgerId(),
                credit.path("id").asString(),
                "{\"resolution\":\"AUTO_TIMING\",\"note\":\"y\"}"))
        .isEqualTo("422 INVALID_BREAK_RESOLUTION");
    assertThat(
            resolve(
                s.ledgerId(),
                credit.path("id").asString(),
                "{\"resolution\":\"EXTERNAL_FIX\",\"note\":\"returned by the bank\"}"))
        .isEqualTo("200 RESOLVED");
    String reader = issueKey(com.ledgerline.security.Scope.LEDGER_READ);
    assertThat(
            post(
                    "/v1/ledgers/"
                        + s.ledgerId()
                        + "/reconciliation-breaks/"
                        + credit.path("id").asString()
                        + "/resolve",
                    reader,
                    "{\"resolution\":\"EXTERNAL_FIX\",\"note\":\"x\"}")
                .status())
        .isEqualTo(403);
    VerificationRun run =
        verification.run(LedgerId.of(s.ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }

  /** The classifications of a file's lines, in order, with the rule set version of each. */
  private static List<String> versionedClassifications(UUID fileId) {
    return rows(
        "SELECT classification || ':' || rule_set_version"
            + " FROM ledger.bank_statement_lines WHERE file_id = ? ORDER BY line_no",
        fileId);
  }

  private String mixedStatement(Flow f) {
    LocalDate d = f.date();
    return statement(
        "USD",
        d,
        0,
        List.of(
            d + ",R-1,PROCESSOR SETTLEMENT," + f.net() + "," + depositReference(BS_A, d),
            d + ",R-2,INCOMING TRANSFER,4200,REF-9",
            d
                + ",R-3,MERCHANT PAYOUT,"
                + -(payoutAmount(f.payout()) - 5)
                + ",PAYOUT:"
                + payoutId(f.payout()),
            d + ",R-4,UNEXPLAINED CHARGE,-700,FEE",
            d + ",R-4,UNEXPLAINED CHARGE,-700,FEE"));
  }

  @Test
  void theSameInputsUnderTheSameRuleSetVersionGiveTheSameClassifications() {
    Flow first = paidFlow();
    Flow second = paidFlow();

    JsonNode a = uploaded(first.s().ledgerId(), "BANK_STATEMENT", BANK, mixedStatement(first));
    JsonNode b = uploaded(second.s().ledgerId(), "BANK_STATEMENT", BANK, mixedStatement(second));

    assertThat(versionedClassifications(fileId(a)))
        .containsExactly(
            "DEPOSIT_MATCHED:" + RuleSet.VERSION,
            "UNEXPECTED_CREDIT:" + RuleSet.VERSION,
            "PAYOUT_AMOUNT_MISMATCH:" + RuleSet.VERSION,
            "UNEXPLAINED_FEE:" + RuleSet.VERSION,
            "DUPLICATE_LINE:" + RuleSet.VERSION)
        .isEqualTo(versionedClassifications(fileId(b)));
    assertThat(openBreakKinds(first.s().ledgerId()))
        .isEqualTo(openBreakKinds(second.s().ledgerId()));
    for (Flow f : List.of(first, second)) {
      UUID ledgerId = f.s().ledgerId();
      assertThat(
              rows(
                  "SELECT DISTINCT rule_set_version FROM ledger.reconciliation_breaks"
                      + " WHERE ledger_id = ?",
                  ledgerId))
          .containsExactly(RuleSet.VERSION);
      assertThat(
              rows(
                  "SELECT DISTINCT rule_set_version FROM ledger.reconciliation_expectations"
                      + " WHERE ledger_id = ?",
                  ledgerId))
          .containsExactly(RuleSet.VERSION);
      assertThat(stream(breaks(ledgerId, "")).map(x -> x.path("ruleSetVersion").asString()))
          .containsOnly(RuleSet.VERSION);
    }
  }

  @Test
  void aCamt053StatementReconcilesExactlyAsTheSameStatementInCsv() {
    Map<io.ledgerline.simulator.BankDiscrepancy, Double> rates =
        Map.of(
            io.ledgerline.simulator.BankDiscrepancy.UNKNOWN_CREDIT, 1.0,
            io.ledgerline.simulator.BankDiscrepancy.UNEXPLAINED_FEE, 1.0);
    Flow viaCsv = paidFlow();
    Flow viaCamt = paidFlow();
    AgreedFee fee = new AgreedFee("SERVICE", 2_500);

    JsonNode csv =
        uploaded(
            viaCsv.s().ledgerId(),
            "BANK_STATEMENT",
            BANK,
            simulated(viaCsv, viaCsv.date(), 1_000_000, fee, StatementFormat.LLBANKSTMT, rates));
    JsonNode camt =
        uploaded(
            viaCamt.s().ledgerId(),
            "BANK_STATEMENT",
            BANK,
            simulated(viaCamt, viaCamt.date(), 1_000_000, fee, StatementFormat.CAMT_053, rates));

    assertThat(camt.path("status").asString()).as(camt.toString()).isEqualTo("RECONCILED");
    assertThat(camt.path("formatVersion").asString()).isEqualTo("camt.053.001.08");
    assertThat(csv.path("formatVersion").asString()).isEqualTo("LLBANKSTMT-1");
    assertThat(versionedClassifications(fileId(camt)))
        .isEqualTo(versionedClassifications(fileId(csv)))
        .contains("DEPOSIT_MATCHED:" + RuleSet.VERSION, "UNEXPECTED_CREDIT:" + RuleSet.VERSION);
    assertThat(openBreakKinds(viaCamt.s().ledgerId()))
        .isEqualTo(openBreakKinds(viaCsv.s().ledgerId()))
        .contains("UNEXPECTED_CREDIT", "UNEXPLAINED_FEE");
    assertThat(bankTransactions(viaCamt.s().ledgerId()))
        .isEqualTo(bankTransactions(viaCsv.s().ledgerId()))
        .isEqualTo(3);
    assertThat(postedBalance(viaCamt.s().bankCash()))
        .isEqualTo(postedBalance(viaCsv.s().bankCash()));
    assertVerifiesClean(viaCamt.s().ledgerId());
  }

  @Test
  void aCamt053StatementOutsideTheSubsetIsRejectedWholeAndStagesNothing() {
    Flow f = paidFlow();
    String valid = simulated(f, f.date(), 0, AgreedFee.NONE, StatementFormat.CAMT_053, Map.of());
    String invalid = valid.replaceFirst("<Sts>", "<RvslInd>true</RvslInd><Sts>");

    JsonNode file = uploaded(f.s().ledgerId(), "BANK_STATEMENT", BANK, invalid);

    assertThat(file.path("status").asString()).isEqualTo("REJECTED");
    assertThat(file.path("rejectReason").asString()).isEqualTo("SCHEMA_INVALID");
    assertThat(staged("bank_statement_lines", fileId(file))).isZero();
    assertThat(bankTransactions(f.s().ledgerId())).isZero();

    String doctype =
        valid.replaceFirst(
            "\\?>", "?>\n<!DOCTYPE Document [<!ENTITY x SYSTEM \"file:///etc/passwd\">]>");
    JsonNode hostile = uploaded(f.s().ledgerId(), "BANK_STATEMENT", BANK, doctype);
    assertThat(hostile.path("rejectReason").asString()).isEqualTo("XML_DOCTYPE_FORBIDDEN");
    assertThat(staged("bank_statement_lines", fileId(hostile))).isZero();
  }

  @Test
  void splitAndLateDepositsAndMissingPayoutDebitsAreFollowedAcrossStatements() {
    Flow f = paidFlow();
    Setup s = f.s();
    LocalDate d = f.date();
    String party = "PAYOUT:" + payoutId(f.payout());
    long first = f.net() / 3;

    JsonNode split =
        uploaded(
            s.ledgerId(),
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD",
                d,
                0,
                List.of(
                    d + ",S-1,PROCESSOR SETTLEMENT," + first + "," + depositReference(BS_A, d),
                    d
                        + ",S-2,PROCESSOR SETTLEMENT,"
                        + (f.net() - first)
                        + ","
                        + depositReference(BS_A, d))));
    assertThat(classifications("bank_statement_lines", fileId(split)))
        .containsExactly("DEPOSIT_SPLIT", "DEPOSIT_SPLIT");
    assertThat(bankTransactions(s.ledgerId())).isZero();
    long opening = f.net();

    LocalDate d2 = d.plusDays(2);
    JsonNode later =
        uploaded(
            s.ledgerId(),
            "BANK_STATEMENT",
            BANK,
            statement("USD", d2, opening, List.of(d2 + ",S-3,INTEREST,1,REF-11")));
    assertThat(openBreakKinds(s.ledgerId()))
        .contains("MISSING_PAYOUT_DEBIT")
        .doesNotContain("MISSING_DEPOSIT");
    assertThat(later.path("status").asString()).isEqualTo("RECONCILED");

    LocalDate d3 = d.plusDays(3);
    JsonNode debit =
        uploaded(
            s.ledgerId(),
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD",
                d3,
                opening + 1,
                List.of(d3 + ",S-4,MERCHANT PAYOUT," + -payoutAmount(f.payout()) + "," + party)));
    assertThat(classifications("bank_statement_lines", fileId(debit)))
        .containsExactly("PAYOUT_MATCHED");
    assertThat(
            stream(breaks(s.ledgerId(), "?kind=MISSING_PAYOUT_DEBIT"))
                .map(b -> b.path("resolution").asString()))
        .containsExactly("MATCHED_LATER");
    assertThat(postedBalance(inTransitAccount(s))).isZero();
    assertThat(transactions(s.ledgerId(), "PAYOUT_CLEARED")).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aDepositOnALaterStatementIsMatchedLateAndResolvesItsMissingDepositBreak() {
    Flow f = paidFlow();
    Setup s = f.s();
    LocalDate d = f.date();
    uploaded(s.ledgerId(), "BANK_STATEMENT", BANK, statement("USD", d, 0, List.of()));
    assertThat(breaks(s.ledgerId(), "")).isEmpty();
    LocalDate d2 = d.plusDays(2);
    uploaded(s.ledgerId(), "BANK_STATEMENT", BANK, statement("USD", d2, 0, List.of()));
    assertThat(openBreakKinds(s.ledgerId())).contains("MISSING_DEPOSIT");

    LocalDate d3 = d.plusDays(3);
    JsonNode late =
        uploaded(
            s.ledgerId(),
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD",
                d3,
                0,
                List.of(
                    d3
                        + ",L-1,PROCESSOR SETTLEMENT,"
                        + f.net()
                        + ","
                        + depositReference(BS_A, d))));

    assertThat(classifications("bank_statement_lines", fileId(late)))
        .containsExactly("DEPOSIT_MATCHED");
    assertThat(
            text(
                "SELECT late::text FROM ledger.bank_statement_lines WHERE file_id = ?",
                fileId(late)))
        .isEqualTo("true");
    assertThat(
            stream(breaks(s.ledgerId(), "?kind=MISSING_DEPOSIT"))
                .map(b -> b.path("resolution").asString()))
        .containsExactly("MATCHED_LATER");
    assertThat(postedBalance(s.clearing())).isZero();
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void requiringReconciledSettlementHoldsCardItemsUntilTheirDepositIsMatched() {
    Setup s = setUp(BS_A, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    Response settings =
        put(
            "/v1/ledgers/" + s.ledgerId() + "/reconciliation-settings",
            "{\"requireReconciledSettlement\":true}");
    assertThat(settings.status()).as(settings.text()).isEqualTo(200);
    assertThat(
            get("/v1/ledgers/" + s.ledgerId() + "/reconciliation-settings", admin)
                .json()
                .path("requireReconciledSettlement")
                .asBoolean())
        .isTrue();
    UUID payment = capturedCard(s, "25.00", "USD");
    settle(BS_A, s.ledgerId(), "USD", List.of(captureTransaction(payment)));
    LocalDate d = settlementDateOf(List.of(captureTransaction(payment)));
    LocalDate payoutDate = lastBusinessDay();

    launchAssembly(s.ledgerId(), "USD", payoutDate);
    assertThat(payouts(s.ledgerId(), "")).isEmpty();

    uploaded(
        s.ledgerId(),
        "BANK_STATEMENT",
        BANK,
        statement(
            "USD",
            d,
            0,
            List.of(d + ",R-1,PROCESSOR SETTLEMENT,2500," + depositReference(BS_A, d))));
    assertThat(transactions(s.ledgerId(), "BANK_DEPOSIT")).isEqualTo(1);
    assertThat(assemble(s.ledgerId(), "USD", payoutDate))
        .containsValue(com.ledgerline.payouts.application.PayoutAssemblyService.Outcome.CREATED);
    assertThat(payouts(s.ledgerId(), "")).hasSize(1);
    assertVerifiesClean(s.ledgerId());

    Response off =
        put(
            "/v1/ledgers/" + s.ledgerId() + "/reconciliation-settings",
            "{\"requireReconciledSettlement\":false}");
    assertThat(off.json().path("requireReconciledSettlement").asBoolean()).isFalse();
    String reader = issueKey(com.ledgerline.security.Scope.LEDGER_READ);
    assertThat(
            call(
                    org.springframework.http.HttpMethod.PUT,
                    "/v1/ledgers/" + s.ledgerId() + "/reconciliation-settings",
                    reader,
                    Map.of(),
                    "{\"requireReconciledSettlement\":true}")
                .status())
        .isEqualTo(403);
  }

  @Test
  void bankCashMovedWithoutAStatementIsAHighCashBalanceDifference() {
    Setup s = setUp(BS_A, SIM_A, "USD", 0, "0");
    Response moved =
        postTransaction(
            s.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(s.bankCash(), ledgerAccount(s.ledgerId(), "SUSPENSE"), "5.00", "USD"));
    assertThat(moved.status()).as(moved.text()).isEqualTo(201);

    JsonNode file =
        uploaded(
            s.ledgerId(),
            "BANK_STATEMENT",
            BANK,
            statement("USD", LocalDate.of(2026, 12, 22), 0, List.of()));

    assertThat(file.path("status").asString()).isEqualTo("RECONCILED");
    JsonNode cash = only(breaks(s.ledgerId(), "?open=true"), "CASH_BALANCE_DIFFERENCE");
    assertThat(cash.path("expectedMinor").asLong()).isZero();
    assertThat(cash.path("actualMinor").asLong()).isEqualTo(500);
    VerificationRun run =
        verification.run(LedgerId.of(s.ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .anySatisfy(w -> {
          assertThat(w.check()).isEqualTo(ReviewSeverity.CASH_BALANCE_DIFFERENCE);
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
        })
        .anySatisfy(w -> assertThat(w.check()).isEqualTo(ReviewSeverity.BANK_CASH_OTHER_MOVEMENTS));
    assertThat(reviewItems.reviewItemCounts().get(ReviewSeverity.HIGH)).isPositive();
  }

  private UUID ledgerAccount(UUID ledgerId, String code) {
    return UUID.fromString(
        text(
            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND code = '" + code + "'",
            ledgerId));
  }
}
