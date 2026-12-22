package com.ledgerline.ledger.domain;

import java.util.Objects;
import java.util.UUID;

public record LedgerId(UUID value) implements Comparable<LedgerId> {

  public LedgerId {
    Objects.requireNonNull(value, "value");
  }

  public static LedgerId random() {
    return new LedgerId(UUID.randomUUID());
  }

  public static LedgerId of(UUID value) {
    return new LedgerId(value);
  }

  @Override
  public int compareTo(LedgerId other) {
    return value.compareTo(other.value);
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
