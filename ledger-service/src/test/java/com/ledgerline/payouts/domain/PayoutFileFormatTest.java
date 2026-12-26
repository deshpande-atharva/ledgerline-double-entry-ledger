package com.ledgerline.payouts.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.payouts.domain.PayoutFileFormat.Line;
import com.ledgerline.payouts.domain.PayoutFileFormat.Rendered;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class PayoutFileFormatTest {

  private static final UUID LEDGER = UUID.fromString("22222222-2222-2222-2222-222222222222");
  private static final LocalDate DATE = LocalDate.of(2026, 12, 28);
  private static final CurrencyUnit KWD = new CurrencyUnit(CurrencyCode.of("KWD"), 3);
  private static final CurrencyUnit JPY = new CurrencyUnit(CurrencyCode.of("JPY"), 0);
  private static final String TOKEN = "dtok_" + "abcdefghijklmnopqrstuvwx";

  private static Line line(String payout, String merchant, long amount) {
    return new Line(UUID.fromString(payout), merchant, TOKEN, "6789", amount);
  }

  private static final List<Line> LINES =
      List.of(
          line("00000000-0000-0000-0000-000000000003", "M-B", 1500),
          line("00000000-0000-0000-0000-000000000002", "M-A", 1),
          line("00000000-0000-0000-0000-000000000001", "M-B", 1234567));

  @Test
  void theFileIdIsDerivedFromTheLedgerCurrencyDateAndSequence() {
    UUID first = PayoutFileFormat.fileId(LEDGER, "KWD", DATE, 1);
    assertThat(PayoutFileFormat.fileId(LEDGER, "KWD", DATE, 1)).isEqualTo(first);
    assertThat(PayoutFileFormat.fileId(LEDGER, "KWD", DATE, 2)).isNotEqualTo(first);
    assertThat(PayoutFileFormat.fileId(LEDGER, "USD", DATE, 1)).isNotEqualTo(first);
    assertThat(PayoutFileFormat.fileId(LEDGER, "KWD", DATE.plusDays(1), 1)).isNotEqualTo(first);
  }

  @Test
  void aFileHasAHeaderOrderedDetailLinesAndATrailerOverItsBody() {
    UUID fileId = PayoutFileFormat.fileId(LEDGER, "KWD", DATE, 1);
    Rendered rendered = PayoutFileFormat.render(fileId, DATE, KWD, LINES);
    String text = new String(rendered.content(), StandardCharsets.US_ASCII);
    String[] lines = text.split("\n", -1);
    assertThat(lines).hasSize(6);
    assertThat(lines[0]).isEqualTo("H,LLPAYOUT-1," + fileId + ",2026-12-28,KWD");
    assertThat(lines[1])
        .isEqualTo("D,00000000-0000-0000-0000-000000000002,M-A," + TOKEN + ",6789,0.001");
    assertThat(lines[2])
        .isEqualTo("D,00000000-0000-0000-0000-000000000001,M-B," + TOKEN + ",6789,1234.567");
    assertThat(lines[3])
        .isEqualTo("D,00000000-0000-0000-0000-000000000003,M-B," + TOKEN + ",6789,1.500");
    String body = String.join("\n", lines[0], lines[1], lines[2], lines[3]) + "\n";
    assertThat(lines[4])
        .isEqualTo(
            "T,3,1236.068," + PayoutFileFormat.sha256(body.getBytes(StandardCharsets.US_ASCII)));
    assertThat(lines[5]).isEmpty();
    assertThat(rendered.payoutCount()).isEqualTo(3);
    assertThat(rendered.totalMinor()).isEqualTo(1236068);
    assertThat(rendered.sha256()).isEqualTo(PayoutFileFormat.sha256(rendered.content()));
  }

  @Test
  void theContentDependsOnlyOnItsInputsNotTheirOrder() {
    UUID fileId = PayoutFileFormat.fileId(LEDGER, "JPY", DATE, 1);
    List<Line> shuffled = new ArrayList<>(LINES);
    Collections.reverse(shuffled);
    Rendered a = PayoutFileFormat.render(fileId, DATE, JPY, LINES);
    awaitNextSecond();
    Rendered b = PayoutFileFormat.render(fileId, DATE, JPY, shuffled);
    assertThat(b.content()).isEqualTo(a.content());
    assertThat(b.sha256()).isEqualTo(a.sha256());
    assertThat(new String(a.content(), StandardCharsets.US_ASCII)).contains(",1500\n");
  }

  /**
   * Lets the system clock pass a whole second, so that a clock reading in the file, at any
   * precision down to seconds, differs between two renders.
   */
  private static void awaitNextSecond() {
    Instant start = Instant.now();
    while (Instant.now().getEpochSecond() == start.getEpochSecond()) {
      Thread.onSpinWait();
    }
  }

  @Test
  void aTotalBeyondTheLongRangeIsRefused() {
    UUID fileId = PayoutFileFormat.fileId(LEDGER, "JPY", DATE, 1);
    List<Line> huge =
        List.of(
            line("00000000-0000-0000-0000-000000000001", "M-A", Long.MAX_VALUE),
            line("00000000-0000-0000-0000-000000000002", "M-A", 1));
    assertThatThrownBy(() -> PayoutFileFormat.render(fileId, DATE, JPY, huge))
        .isInstanceOf(ArithmeticException.class);
  }
}
