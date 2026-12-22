package com.ledgerline.verification;

import java.util.Map;
import java.util.Objects;

/** One failed check: the invariant, the check that found it, and identifying details. */
public record Violation(String invariant, String check, Map<String, String> detail) {

  public Violation {
    Objects.requireNonNull(invariant, "invariant");
    Objects.requireNonNull(check, "check");
    detail = Map.copyOf(detail);
  }
}
