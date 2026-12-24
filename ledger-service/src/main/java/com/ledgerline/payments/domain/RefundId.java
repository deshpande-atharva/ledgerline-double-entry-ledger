package com.ledgerline.payments.domain;

import java.util.Objects;
import java.util.UUID;

public record RefundId(UUID value) {

  public RefundId {
    Objects.requireNonNull(value, "value");
  }

  public static RefundId of(UUID value) {
    return new RefundId(value);
  }

  public static RefundId random() {
    return new RefundId(UUID.randomUUID());
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
