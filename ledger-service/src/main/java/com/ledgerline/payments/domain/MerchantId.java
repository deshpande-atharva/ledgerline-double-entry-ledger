package com.ledgerline.payments.domain;

import java.util.Objects;
import java.util.UUID;

public record MerchantId(UUID value) {

  public MerchantId {
    Objects.requireNonNull(value, "value");
  }

  public static MerchantId of(UUID value) {
    return new MerchantId(value);
  }

  public static MerchantId random() {
    return new MerchantId(UUID.randomUUID());
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
