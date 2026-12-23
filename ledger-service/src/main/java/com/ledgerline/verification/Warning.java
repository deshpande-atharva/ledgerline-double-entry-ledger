package com.ledgerline.verification;

import java.util.Map;
import java.util.Objects;

/** A condition found by a verification run that needs attention but breaks no invariant. */
public record Warning(String check, Map<String, String> detail) {

  public Warning {
    Objects.requireNonNull(check, "check");
    detail = Map.copyOf(detail);
  }
}
