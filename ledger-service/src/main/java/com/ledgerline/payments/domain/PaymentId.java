package com.ledgerline.payments.domain;

import java.util.Objects;
import java.util.UUID;

public record PaymentId(UUID value) {

  public PaymentId {
    Objects.requireNonNull(value, "value");
  }

  public static PaymentId of(UUID value) {
    return new PaymentId(value);
  }

  public static PaymentId random() {
    return new PaymentId(UUID.randomUUID());
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
