package com.ledgerline.security;

import java.util.Objects;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;

/** An authenticated API key. A key restricted to a ledger may only see that ledger's resources. */
public record ApiKeyPrincipal(UUID keyId, String name, Set<Scope> scopes, Optional<UUID> ledgerId) {

  public ApiKeyPrincipal {
    Objects.requireNonNull(keyId, "keyId");
    Objects.requireNonNull(name, "name");
    scopes = Set.copyOf(scopes);
    Objects.requireNonNull(ledgerId, "ledgerId");
  }

  public boolean canAccessLedger(UUID ledger) {
    return ledgerId.map(ledger::equals).orElse(true);
  }
}
