package com.ledgerline.ledger.domain;

import java.util.Objects;
import java.util.UUID;

public record FxConversionId(UUID value) {

  public FxConversionId {
    Objects.requireNonNull(value, "value");
  }

  public static FxConversionId of(UUID value) {
    return new FxConversionId(value);
  }

  public static FxConversionId random() {
    return new FxConversionId(UUID.randomUUID());
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
