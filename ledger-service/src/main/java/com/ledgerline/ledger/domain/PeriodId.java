package com.ledgerline.ledger.domain;

import java.util.Objects;
import java.util.UUID;

public record PeriodId(UUID value) {

  public PeriodId {
    Objects.requireNonNull(value, "value");
  }

  public static PeriodId random() {
    return new PeriodId(UUID.randomUUID());
  }

  public static PeriodId of(UUID value) {
    return new PeriodId(value);
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
