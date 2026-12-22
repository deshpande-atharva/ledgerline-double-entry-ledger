package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.Objects;
import java.util.Optional;

/** A half-open accounting period [startsAt, endsAt) of one ledger. */
public record AccountingPeriod(
    PeriodId id,
    LedgerId ledgerId,
    Instant startsAt,
    Instant endsAt,
    PeriodStatus status,
    Optional<Instant> closedAt,
    Optional<PrincipalId> closedBy) {

  public AccountingPeriod {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(status, "status");
    Objects.requireNonNull(closedAt, "closedAt");
    Objects.requireNonNull(closedBy, "closedBy");
    PeriodRange.requireValid(startsAt, endsAt);
  }

  public boolean covers(Instant instant) {
    return PeriodRange.covers(startsAt, endsAt, instant);
  }

  public boolean open() {
    return status == PeriodStatus.OPEN;
  }
}
