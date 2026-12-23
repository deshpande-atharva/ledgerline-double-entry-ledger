package com.ledgerline.verification;

import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;

/**
 * The persisted outcome of verifying one ledger against one database snapshot. Violations break an
 * invariant and fail the run; warnings flag conditions that need attention but break none.
 */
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
    List<Violation> violations,
    List<Warning> warnings) {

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
    warnings = List.copyOf(warnings);
  }
}
