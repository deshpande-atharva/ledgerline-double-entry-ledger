package com.ledgerline.payments.domain;

import java.util.Objects;
import java.util.UUID;

public record AttemptId(UUID value) {

  public AttemptId {
    Objects.requireNonNull(value, "value");
  }

  public static AttemptId of(UUID value) {
    return new AttemptId(value);
  }

  public static AttemptId random() {
    return new AttemptId(UUID.randomUUID());
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
