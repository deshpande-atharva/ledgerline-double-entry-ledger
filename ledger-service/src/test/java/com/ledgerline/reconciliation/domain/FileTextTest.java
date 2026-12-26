package com.ledgerline.reconciliation.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;

class FileTextTest {

  private static void rejected(byte[] content, RejectReason reason) {
    assertThatThrownBy(() -> FileText.lines(content))
        .isInstanceOfSatisfying(FileRejection.class, e -> assertThat(e.reason()).isEqualTo(reason));
  }

  @Test
  void splitsLineFeedTerminatedPrintableAscii() {
    assertThat(FileText.lines(ParserFixtures.bytes("a,b\n,c\n"))).containsExactly("a,b", ",c");
    assertThat(FileText.fields(",a,,")).containsExactly("", "a", "", "");
  }

  @Test
  void rejectsWhatIsNotStrictText() {
    rejected(new byte[0], RejectReason.EMPTY_FILE);
    rejected(ParserFixtures.bytes("a,b"), RejectReason.NOT_TEXT);
    rejected(ParserFixtures.bytes("a,b\r\n"), RejectReason.NOT_TEXT);
    rejected(ParserFixtures.bytes("a,\"b,c\"\n"), RejectReason.NOT_TEXT);
    rejected(ParserFixtures.bytes("a\tb\n"), RejectReason.NOT_TEXT);
    rejected(new byte[] {'a', (byte) 0xc3, (byte) 0xa9, '\n'}, RejectReason.NOT_TEXT);
    rejected(
        ParserFixtures.bytes("x".repeat(FileText.MAX_LINE_LENGTH + 1) + "\n"),
        RejectReason.LINE_TOO_LONG);
  }
}
