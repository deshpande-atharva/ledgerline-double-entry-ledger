package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.reconciliation.application.InboundFilePoller;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;

class InboundFilePollerIT extends ReconciliationTestSupport {

  private static final Path ROOT;

  static {
    try {
      ROOT = Files.createTempDirectory("inbound-files");
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }

  @DynamicPropertySource
  static void poller(DynamicPropertyRegistry registry) {
    registry.add("ledgerline.reconciliation.poller.enabled", () -> "true");
    registry.add("ledgerline.reconciliation.poller.directory", ROOT::toString);
    registry.add("ledgerline.reconciliation.poller.interval", () -> "PT1H");
  }

  @Autowired private InboundFilePoller poller;

  private static Path drop(String relative, String content) throws IOException {
    Path path = ROOT.resolve("inbox").resolve(relative);
    Files.createDirectories(path.getParent());
    Files.writeString(path, content, StandardCharsets.US_ASCII);
    return path;
  }

  @Test
  void filesDroppedInTheInboxAreRegisteredOnceAndMovedByOutcome() throws IOException {
    UUID ledgerId = createLedger(admin, "USD").ledgerId();
    LocalDate date = LocalDate.parse("2026-12-28");
    String valid =
        statement(
            "USD",
            date,
            0,
            List.of(date + ",PL-" + ledgerId.toString().substring(0, 8) + ",INCOMING,100,REF-1"));
    String invalid = valid.replace("T,1,100,0,100", "T,2,100,0,100");
    String dir = ledgerId + "/BANK_STATEMENT/" + BANK + "/";
    drop(dir + "a.csv", valid);
    drop(dir + "b.csv", invalid);
    Path stray = drop("not-a-ledger.csv", valid);

    assertThat(poller.pollOnce()).isEqualTo(2);

    assertThat(ROOT.resolve("processed").resolve(dir + "a.csv")).exists();
    assertThat(ROOT.resolve("rejected").resolve(dir + "b.csv")).exists();
    assertThat(ROOT.resolve("inbox").resolve(dir)).isEmptyDirectory();
    assertThat(stray).exists();
    assertThat(
            rows(
                "SELECT file_name || ':' || status || ':' || coalesce(reject_reason, '')"
                    + " FROM ledger.inbound_files WHERE ledger_id = ? ORDER BY file_name",
                ledgerId))
        .containsExactly("a.csv:RECONCILED:", "b.csv:REJECTED:TRAILER_COUNT_MISMATCH");
    assertThat(openBreakKinds(ledgerId)).containsExactly("UNEXPECTED_CREDIT");
    assertThat(poller.pollOnce()).isZero();

    drop(dir + "again.csv", valid);
    assertThat(poller.pollOnce()).isEqualTo(1);
    assertThat(ROOT.resolve("processed").resolve(dir + "again.csv")).exists();
    assertThat(count("SELECT count(*) FROM ledger.inbound_files WHERE ledger_id = ?", ledgerId))
        .isEqualTo(2);
  }
}
