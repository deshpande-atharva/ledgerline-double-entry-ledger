package com.ledgerline.ledger.domain;

import java.util.Objects;
import java.util.UUID;

public record TransactionId(UUID value) implements Comparable<TransactionId> {

  public TransactionId {
    Objects.requireNonNull(value, "value");
  }

  public static TransactionId random() {
    return new TransactionId(UUID.randomUUID());
  }

  public static TransactionId of(UUID value) {
    return new TransactionId(value);
  }

  @Override
  public int compareTo(TransactionId other) {
    return value.compareTo(other.value);
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
