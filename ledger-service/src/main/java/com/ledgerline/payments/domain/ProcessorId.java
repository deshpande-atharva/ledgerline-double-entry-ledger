package com.ledgerline.payments.domain;

import java.util.Objects;
import java.util.UUID;

public record ProcessorId(UUID value) {

  public ProcessorId {
    Objects.requireNonNull(value, "value");
  }

  public static ProcessorId of(UUID value) {
    return new ProcessorId(value);
  }

  public static ProcessorId random() {
    return new ProcessorId(UUID.randomUUID());
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
