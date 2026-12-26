package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

class PayoutStatusReconciliationIT extends ReconciliationTestSupport {

  private static final String PS_A = "PS-A";

  private record Submitted(UUID fileId, LocalDate date, List<JsonNode> payouts) {}

  private Submitted submitted(Setup s, String... amounts) {
    List<UUID> merchants = new ArrayList<>();
    for (int i = 0; i < amounts.length; i++) {
      UUID m = i == 0 ? s.merchantId() : merchant(s.ledgerId(), "M" + (i + 1), "USD");
      dailySettings(m, 2, "1.00", "USD");
      merchants.add(m);
    }
    List<UUID> txns = new ArrayList<>();
    for (int i = 0; i < amounts.length; i++) {
      txns.add(captureTransaction(capturedCard(merchants.get(i), amounts[i], "USD")));
    }
    settle(PS_A, s.ledgerId(), "USD", txns);
    LocalDate date = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", date);
    UUID fileId = launchFile(s.ledgerId(), "USD", date).payoutFileId().orElseThrow();
    List<JsonNode> payouts = new ArrayList<>();
    for (UUID m : merchants) {
      payouts.add(
          stream(payouts(s.ledgerId(), "?status=SUBMITTED"))
              .filter(p -> p.path("merchantId").asString().equals(m.toString()))
              .findFirst()
              .orElseThrow());
    }
    return new Submitted(fileId, date, payouts);
  }

  private static String statusFile(Submitted f, String bankReference, List<String> details) {
    StringBuilder body = new StringBuilder();
    body.append("H,LLPAYOUTSTATUS-1,")
        .append(f.fileId())
        .append(',')
        .append(f.date())
        .append(",USD,")
        .append(bankReference)
        .append('\n');
    body.append("record_type,payout_id,status,amount,return_reason\n");
    long paid = 0;
    long returned = 0;
    for (String d : details) {
      body.append("D,").append(d).append('\n');
      String[] fields = d.split(",", -1);
      long cents = new java.math.BigDecimal(fields[2]).movePointRight(2).longValueExact();
      if (fields[1].equals("PAID")) {
        paid += cents;
      } else {
        returned += cents;
      }
    }
    return body
        + "T,"
        + details.size()
        + ","
        + java.math.BigDecimal.valueOf(paid, 2).toPlainString()
        + ","
        + java.math.BigDecimal.valueOf(returned, 2).toPlainString()
        + ","
        + sha256(body.toString())
        + "\n";
  }

  private static String sha256(String text) {
    try {
      return HexFormat.of()
          .formatHex(
              MessageDigest.getInstance("SHA-256")
                  .digest(text.getBytes(StandardCharsets.US_ASCII)));
    } catch (java.security.NoSuchAlgorithmException e) {
      throw new IllegalStateException(e);
    }
  }

  private static String line(JsonNode payout, String status, String amount, String reason) {
    return payout.path("id").asString() + "," + status + "," + amount + "," + reason;
  }

  private static String amount(JsonNode payout) {
    return payout.path("amount").path("amount").asString();
  }

  @Test
  void matchingLinesDrivePaidAndReturnedAndAnomaliesChangeNothing() {
    Setup s = setUp(PS_A, SIM_A, "USD", 0, "0");
    Submitted f = submitted(s, "10.00", "20.00", "30.00", "40.00");
    JsonNode paid = f.payouts().get(0);
    JsonNode returned = f.payouts().get(1);
    JsonNode altered = f.payouts().get(2);
    JsonNode missing = f.payouts().get(3);
    String content =
        statusFile(
            f,
            "BANK-1",
            List.of(
                line(paid, "PAID", amount(paid), ""),
                line(returned, "RETURNED", amount(returned), "ACCOUNT_CLOSED"),
                line(altered, "PAID", "29.99", ""),
                line(paid, "PAID", amount(paid), ""),
                UUID.randomUUID() + ",PAID,5.00,"));

    JsonNode file = uploaded(s.ledgerId(), "PAYOUT_STATUS", BANK, content);

    assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");
    assertThat(file.path("payoutFileId").asString()).isEqualTo(f.fileId().toString());
    assertThat(classifications("payout_status_lines", fileId(file)))
        .containsExactly(
            "APPLIED", "APPLIED", "AMOUNT_MISMATCH", "DUPLICATE_IN_STATUS", "UNEXPECTED_IN_STATUS");
    assertThat(payout(payoutId(paid)).path("status").asString()).isEqualTo("PAID");
    assertThat(payout(payoutId(returned)).path("status").asString()).isEqualTo("RETURNED");
    assertThat(payout(payoutId(altered)).path("status").asString()).isEqualTo("SUBMITTED");
    assertThat(payout(payoutId(missing)).path("status").asString()).isEqualTo("SUBMITTED");
    assertThat(
            text(
                "SELECT destination_status FROM ledger.merchant_payout_settings"
                    + " WHERE merchant_id = ?",
                UUID.fromString(returned.path("merchantId").asString())))
        .isEqualTo("INVALID");
    assertThat(openBreakKinds(s.ledgerId()))
        .containsExactly(
            "AMOUNT_MISMATCH", "DUPLICATE_IN_STATUS", "MISSING_IN_STATUS", "UNEXPECTED_IN_STATUS");
    assertThat(transactions(s.ledgerId(), "PAYOUT_REVERSAL")).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());

    String later =
        statusFile(
            f,
            "BANK-2",
            List.of(
                line(paid, "PAID", amount(paid), ""),
                line(returned, "PAID", amount(returned), ""),
                line(missing, "PAID", amount(missing), "")));
    JsonNode second = uploaded(s.ledgerId(), "PAYOUT_STATUS", BANK, later);
    assertThat(classifications("payout_status_lines", fileId(second)))
        .containsExactly("ALREADY_RECORDED", "OUTCOME_CONFLICT", "APPLIED");
    assertThat(payout(payoutId(returned)).path("status").asString()).isEqualTo("RETURNED");
    assertThat(payout(payoutId(missing)).path("status").asString()).isEqualTo("PAID");
    assertThat(transactions(s.ledgerId(), "PAYOUT_REVERSAL")).isEqualTo(1);
    assertThat(openBreakKinds(s.ledgerId())).contains("OUTCOME_CONFLICT");
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aStatusFileForAnotherPayoutFileOrDateIsRejected() {
    Setup s = setUp(PS_A, SIM_A, "USD", 0, "0");
    Submitted f = submitted(s, "15.00");
    JsonNode only = f.payouts().get(0);
    Submitted unknown = new Submitted(UUID.randomUUID(), f.date(), f.payouts());
    JsonNode rejected =
        uploaded(
            s.ledgerId(),
            "PAYOUT_STATUS",
            BANK,
            statusFile(unknown, "BANK-3", List.of(line(only, "PAID", amount(only), ""))));
    assertThat(rejected.path("status").asString()).isEqualTo("REJECTED");
    assertThat(rejected.path("rejectReason").asString()).isEqualTo("UNKNOWN_PAYOUT_FILE");

    Submitted otherDate = new Submitted(f.fileId(), f.date().minusDays(1), f.payouts());
    JsonNode mismatch =
        uploaded(
            s.ledgerId(),
            "PAYOUT_STATUS",
            BANK,
            statusFile(otherDate, "BANK-4", List.of(line(only, "PAID", amount(only), ""))));
    assertThat(mismatch.path("rejectReason").asString()).isEqualTo("PAYOUT_FILE_MISMATCH");

    String tampered =
        statusFile(f, "BANK-5", List.of(line(only, "PAID", amount(only), "")))
            .replace("BANK-5", "BANK-6");
    JsonNode bad = uploaded(s.ledgerId(), "PAYOUT_STATUS", BANK, tampered);
    assertThat(bad.path("status").asString()).isEqualTo("REJECTED");
    assertThat(payout(payoutId(only)).path("status").asString()).isEqualTo("SUBMITTED");
    assertThat(staged("payout_status_lines", fileId(bad))).isZero();
  }
}
