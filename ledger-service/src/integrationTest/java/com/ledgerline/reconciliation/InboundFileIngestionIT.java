package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.security.Scope;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

class InboundFileIngestionIT extends ReconciliationTestSupport {

  private static final LocalDate DAY_ONE = LocalDate.of(2026, 12, 21);

  private UUID ledger() {
    return createLedger(admin, "USD").ledgerId();
  }

  private static String unknownCredit(String reference, long amount) {
    return unknownCredit(reference, amount, 0);
  }

  private static String unknownCredit(String reference, long amount, long opening) {
    return statement(
        "USD",
        DAY_ONE,
        opening,
        List.of("2026-12-21," + reference + ",INCOMING TRANSFER," + amount + ",REF-1"));
  }

  private static long ingestedEvents(UUID fileId, String status) {
    return count(
        "SELECT count(*) FROM ledger.outbox_events WHERE aggregate_type = 'INBOUND_FILE'"
            + " AND aggregate_id = ? AND event_type = 'InboundFileIngested'"
            + " AND payload_json ->> 'status' = '"
            + status
            + "'",
        fileId);
  }

  @Test
  void theSameBytesAreRegisteredOnceAndOneChangedByteMakesANewFile() {
    UUID ledgerId = ledger();
    byte[] bytes = unknownCredit("B-1", 500).getBytes(StandardCharsets.US_ASCII);

    Response first = upload(ledgerId, "BANK_STATEMENT", BANK, bytes);
    assertThat(first.status()).as(first.text()).isEqualTo(201);
    JsonNode file = first.json();
    assertThat(file.path("status").asString()).isEqualTo("RECONCILED");
    assertThat(file.path("sha256").asString()).hasSize(64);
    assertThat(file.path("lineCount").asInt()).isEqualTo(1);
    assertThat(file.path("openingBalanceMinor").asLong()).isZero();
    assertThat(file.path("closingBalanceMinor").asLong()).isEqualTo(500);
    assertThat(file.path("job").path("status").asString()).isEqualTo("COMPLETED");
    UUID id = fileId(file);
    assertThat(classifications("bank_statement_lines", id)).containsExactly("UNEXPECTED_CREDIT");
    assertThat(openBreakKinds(ledgerId)).containsExactly("UNEXPECTED_CREDIT");

    Response again = upload(ledgerId, "BANK_STATEMENT", BANK, bytes);
    assertThat(again.status()).as(again.text()).isEqualTo(200);
    assertThat(fileId(again.json())).isEqualTo(id);
    assertThat(staged("bank_statement_lines", id)).isEqualTo(1);
    assertThat(openBreakKinds(ledgerId)).containsExactly("UNEXPECTED_CREDIT");
    assertThat(ingestedEvents(id, "RECONCILED")).isEqualTo(1);

    byte[] changed = unknownCredit("B-2", 500, 500).getBytes(StandardCharsets.US_ASCII);
    Response other = upload(ledgerId, "BANK_STATEMENT", BANK, changed);
    assertThat(other.status()).as(other.text()).isEqualTo(201);
    assertThat(fileId(other.json())).isNotEqualTo(id);
    assertThat(count("SELECT count(*) FROM ledger.inbound_files WHERE ledger_id = ?", ledgerId))
        .isEqualTo(2);
    assertVerifiesClean(ledgerId);
  }

  @Test
  void aFileFailingValidationIsRejectedWholeAndStagesNothing() {
    UUID ledgerId = ledger();
    String good = unknownCredit("B-3", 700);
    String badCount = good.replace("T,1,", "T,2,");
    String unbalanced = good.replace(",0,700\n", ",0,701\n");
    String formula = good.replace("INCOMING TRANSFER", "=HYPERLINK(1)");
    String quoted = good.replace("INCOMING TRANSFER", "\"INCOMING\"");
    String crlf = good.replace("\n", "\r\n");
    record Case(String content, String reason) {}
    List<Case> cases =
        List.of(
            new Case(badCount, "TRAILER_COUNT_MISMATCH"),
            new Case(unbalanced, "STATEMENT_UNBALANCED"),
            new Case(formula, null),
            new Case(quoted, null),
            new Case(crlf, null));
    for (Case c : cases) {
      Response r =
          upload(ledgerId, "BANK_STATEMENT", BANK, c.content().getBytes(StandardCharsets.UTF_8));
      assertThat(r.status()).as(r.text()).isEqualTo(201);
      JsonNode file = r.json();
      assertThat(file.path("status").asString()).as(c.content()).isEqualTo("REJECTED");
      if (c.reason() != null) {
        assertThat(file.path("rejectReason").asString()).isEqualTo(c.reason());
      } else {
        assertThat(file.path("rejectReason").asString()).isNotEmpty();
      }
      assertThat(file.path("rejectDetail").asString()).isNotEmpty();
      assertThat(staged("bank_statement_lines", fileId(file))).isZero();
      assertThat(ingestedEvents(fileId(file), "REJECTED")).isEqualTo(1);
    }
    assertThat(breaks(ledgerId, "")).isEmpty();
    assertThat(bankTransactions(ledgerId)).isZero();

    Response unknownIntegration =
        upload(
            ledgerId,
            "SETTLEMENT_REPORT",
            "NO-SUCH-INTEGRATION",
            "H,1,2026-12-21,USD,X\n".getBytes(StandardCharsets.US_ASCII));
    assertThat(unknownIntegration.json().path("status").asString()).isEqualTo("REJECTED");
    assertThat(unknownIntegration.json().path("rejectReason").asString())
        .isIn("UNKNOWN_SOURCE", "MALFORMED_COLUMNS", "MALFORMED_TRAILER");
  }

  @Test
  void concurrentUploadsOfTheSameBytesRegisterOneFileAndStageItsLinesOnce() throws Exception {
    UUID ledgerId = ledger();
    byte[] bytes = unknownCredit("B-4", 900).getBytes(StandardCharsets.US_ASCII);
    int uploads = 6;
    ExecutorService pool = Executors.newFixedThreadPool(uploads);
    List<Future<Response>> results = new ArrayList<>();
    try {
      for (int i = 0; i < uploads; i++) {
        Callable<Response> task = () -> upload(ledgerId, "BANK_STATEMENT", BANK, bytes);
        results.add(pool.submit(task));
      }
      List<Integer> statuses = new ArrayList<>();
      List<String> ids = new ArrayList<>();
      for (Future<Response> f : results) {
        Response r = f.get(120, TimeUnit.SECONDS);
        statuses.add(r.status());
        ids.add(r.json().path("id").asString());
      }
      assertThat(statuses).containsOnly(200, 201);
      assertThat(statuses.stream().filter(s -> s == 201)).hasSize(1);
      assertThat(ids).containsOnly(ids.getFirst());
    } finally {
      pool.shutdownNow();
    }
    UUID id =
        UUID.fromString(
            text("SELECT id::text FROM ledger.inbound_files WHERE ledger_id = ?", ledgerId));
    assertThat(staged("bank_statement_lines", id)).isEqualTo(1);
    assertThat(text("SELECT status FROM ledger.inbound_files WHERE id = ?", id))
        .isEqualTo("RECONCILED");
    assertThat(breaks(ledgerId, "")).hasSize(1);
    assertThat(ingestedEvents(id, "RECONCILED")).isEqualTo(1);
  }

  @Test
  void uploadsNeedTheAdminScopeAndTheLedgerAndStayWithinTheSizeLimit() {
    UUID ledgerId = ledger();
    byte[] bytes = unknownCredit("B-5", 100).getBytes(StandardCharsets.US_ASCII);
    String reader = issueKey(Scope.LEDGER_READ);
    assertThat(upload(ledgerId, "BANK_STATEMENT", BANK, bytes, reader).status()).isEqualTo(403);
    String otherLedger = issueKeyForLedger(ledger(), Scope.LEDGER_ADMIN, Scope.LEDGER_READ).token();
    assertThat(upload(ledgerId, "BANK_STATEMENT", BANK, bytes, otherLedger).status())
        .isEqualTo(404);
    assertThat(count("SELECT count(*) FROM ledger.inbound_files WHERE ledger_id = ?", ledgerId))
        .isZero();

    Response elsewhere = upload(ledger(), "BANK_STATEMENT", BANK, bytes);
    assertThat(elsewhere.status()).isEqualTo(201);
    Response reused = upload(ledgerId, "BANK_STATEMENT", BANK, bytes);
    assertThat(reused.status()).as(reused.text()).isEqualTo(422);
    assertThat(reused.code()).isEqualTo("INVALID_INBOUND_FILE");

    byte[] huge = new byte[10 * 1024 * 1024 + 1];
    java.util.Arrays.fill(huge, (byte) 'A');
    Response tooLarge = upload(ledgerId, "BANK_STATEMENT", BANK, huge);
    assertThat(tooLarge.status()).as(tooLarge.text()).isEqualTo(413);

    Response empty = upload(ledgerId, "BANK_STATEMENT", BANK, new byte[0]);
    assertThat(empty.status()).as(empty.text()).isIn(400, 422);
    Response badSource = upload(ledgerId, "BANK_STATEMENT", "no spaces allowed", bytes);
    assertThat(badSource.status()).isEqualTo(422);
    assertThat(count("SELECT count(*) FROM ledger.inbound_files WHERE ledger_id = ?", ledgerId))
        .isZero();
  }

  @Test
  void filesAndBreaksAreListedOldestFirstWithKeysetCursors() {
    UUID ledgerId = ledger();
    long opening = 0;
    for (int i = 0; i < 3; i++) {
      uploaded(ledgerId, "BANK_STATEMENT", BANK, unknownCredit("L-" + i, 10 + i, opening));
      opening += 10 + i;
    }
    Response page = get("/v1/ledgers/" + ledgerId + "/inbound-files?limit=2", admin);
    assertThat(page.status()).as(page.text()).isEqualTo(200);
    assertThat(page.json().path("files")).hasSize(2);
    String cursor = page.json().path("nextCursor").asString();
    Response rest =
        get("/v1/ledgers/" + ledgerId + "/inbound-files?limit=2&cursor=" + cursor, admin);
    assertThat(rest.json().path("files")).hasSize(1);
    assertThat(rest.json().path("nextCursor").isNull()).isTrue();
    assertThat(get("/v1/ledgers/" + ledgerId + "/inbound-files?cursor=rb1.AAAA", admin).status())
        .isEqualTo(400);

    Response breakPage =
        get("/v1/ledgers/" + ledgerId + "/reconciliation-breaks?limit=2&open=true", admin);
    assertThat(breakPage.json().path("breaks")).hasSize(2);
    assertThat(openBreakKinds(ledgerId)).containsOnly("UNEXPECTED_CREDIT");
    String breakCursor = breakPage.json().path("nextCursor").asString();
    assertThat(
            get(
                    "/v1/ledgers/"
                        + ledgerId
                        + "/reconciliation-breaks?limit=2&open=true&cursor="
                        + breakCursor,
                    admin)
                .json()
                .path("breaks"))
        .hasSize(1);
    JsonNode one = breakPage.json().path("breaks").get(0);
    Response fetched =
        get(
            "/v1/ledgers/" + ledgerId + "/reconciliation-breaks/" + one.path("id").asString(),
            admin);
    assertThat(fetched.json().path("kind").asString()).isEqualTo("UNEXPECTED_CREDIT");
    assertThat(
            get(
                    "/v1/ledgers/"
                        + ledger()
                        + "/reconciliation-breaks/"
                        + one.path("id").asString(),
                    admin)
                .status())
        .isEqualTo(404);

    Response summary =
        get(
            "/v1/ledgers/" + ledgerId + "/reconciliation-summary?currency=USD&date=" + DAY_ONE,
            admin);
    assertThat(summary.status()).as(summary.text()).isEqualTo(200);
    assertThat(summary.json().path("files").get(0).path("count").asLong()).isEqualTo(3);
    assertThat(summary.json().path("unrecognizedStatementMinor").asLong()).isEqualTo(33);
  }
}
