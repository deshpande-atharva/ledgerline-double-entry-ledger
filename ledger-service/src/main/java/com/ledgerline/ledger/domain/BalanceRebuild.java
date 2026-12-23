package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.List;
import java.util.Objects;
import java.util.UUID;

/**
 * A recorded rebuild of a ledger's balances from its journal. A VERIFY run lists the accounts whose
 * balance rows differ and changes nothing; a REPAIR run rewrites them and lists their values before
 * and after.
 */
public record BalanceRebuild(
    UUID id,
    LedgerId ledgerId,
    Mode mode,
    PrincipalId requestedBy,
    Instant startedAt,
    Instant finishedAt,
    long accountsChecked,
    List<BalanceDifference> differences,
    int repairedAccounts) {

  public enum Mode {
    VERIFY,
    REPAIR
  }

  public BalanceRebuild {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(mode, "mode");
    Objects.requireNonNull(requestedBy, "requestedBy");
    differences = List.copyOf(differences);
  }
}
