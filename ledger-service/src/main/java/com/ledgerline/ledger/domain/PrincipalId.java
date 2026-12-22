package com.ledgerline.ledger.domain;

import java.util.Objects;
import java.util.UUID;

/** The authenticated principal (an API key) to which a ledger change is attributed. */
public record PrincipalId(UUID value) {

  public PrincipalId {
    Objects.requireNonNull(value, "value");
  }

  public static PrincipalId of(UUID value) {
    return new PrincipalId(value);
  }

  @Override
  public String toString() {
    return value.toString();
  }
}
