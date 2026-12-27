package com.ledgerline.security;

import java.util.Arrays;
import java.util.Optional;

/** Permissions an API key can carry. Scopes are independent: none implies another. */
public enum Scope {
  LEDGER_READ("ledger:read"),
  LEDGER_POST("ledger:post"),
  LEDGER_ADMIN("ledger:admin"),
  LEDGER_APPROVE("ledger:approve");

  private final String value;

  Scope(String value) {
    this.value = value;
  }

  public String value() {
    return value;
  }

  /** The Spring Security authority granted for this scope. */
  public String authority() {
    return "SCOPE_" + value;
  }

  public static Optional<Scope> fromValue(String value) {
    return Arrays.stream(values()).filter(s -> s.value.equals(value)).findFirst();
  }
}
