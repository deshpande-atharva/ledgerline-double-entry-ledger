package com.ledgerline.ledger.domain;

import java.util.Objects;
import java.util.UUID;

public record HoldId(UUID value) {

  public HoldId {
    Objects.requireNonNull(value, "value");
  }

  public static HoldId random() {
    return new HoldId(UUID.randomUUID());
  }

  public static HoldId of(UUID value) {
    return new HoldId(value);
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
