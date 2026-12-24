package com.ledgerline.verification;

import com.ledgerline.payments.domain.ReviewSeverity;
import java.util.Map;
import java.util.Objects;

/**
 * A condition found by a verification run that needs attention but breaks no invariant, with the
 * severity of the review it needs.
 */
public record Warning(String check, ReviewSeverity severity, Map<String, String> detail) {

  public Warning {
    Objects.requireNonNull(check, "check");
    Objects.requireNonNull(severity, "severity");
    detail = Map.copyOf(detail);
  }

  /** A warning whose severity follows from its check and reason. */
  public static Warning of(String check, Map<String, String> detail) {
    return new Warning(check, ReviewSeverity.of(check, detail.get("reason")), detail);
  }
}
