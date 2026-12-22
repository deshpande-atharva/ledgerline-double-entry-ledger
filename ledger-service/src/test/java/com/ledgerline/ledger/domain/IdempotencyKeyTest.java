package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;

class IdempotencyKeyTest {

  @Test
  void acceptsOneToTwoHundredFiftyFivePrintableAsciiCharacters() {
    assertThat(IdempotencyKey.isValid("a")).isTrue();
    assertThat(IdempotencyKey.isValid("!~order:2026-12-22/42")).isTrue();
    assertThat(IdempotencyKey.isValid("k".repeat(255))).isTrue();
    assertThat(new IdempotencyKey("order-1").value()).isEqualTo("order-1");
  }

  @Test
  void rejectsEmptyTooLongSpacesControlAndNonAscii() {
    for (String value :
        new String[] {
          null, "", "k".repeat(256), "has space", "tab\t", "line\n", "caf\u00e9", "\u0000"
        }) {
      assertThat(IdempotencyKey.isValid(value)).as(String.valueOf(value)).isFalse();
    }
    assertThatThrownBy(() -> new IdempotencyKey("has space"))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
