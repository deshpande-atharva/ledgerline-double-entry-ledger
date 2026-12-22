package com.ledgerline.verification;

import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;

/** The persisted outcome of verifying one ledger against one database snapshot. */
public record VerificationRun(
    UUID id,
    UUID ledgerId,
    Trigger trigger,
    Optional<UUID> requestedBy,
    Instant startedAt,
    Instant finishedAt,
    Status status,
    String snapshotIsolation,
    long transactionsChecked,
    long entriesChecked,
    long accountsChecked,
    List<Violation> violations) {

  public enum Trigger {
    SCHEDULED,
    ON_DEMAND
  }

  public enum Status {
    PASSED,
    FAILED
  }

  public VerificationRun {
    violations = List.copyOf(violations);
  }
}
