package com.ledgerline.api;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.security.ApiKeyPrincipal;

/**
 * Ledger scoping for keys restricted to one ledger. A resource outside the key's ledger is reported
 * exactly like a resource that does not exist, so a key cannot learn which ids exist elsewhere.
 */
final class LedgerAccess {

  private LedgerAccess() {}

  static void require(ApiKeyPrincipal principal, LedgerId ledgerId, String resource) {
    if (!principal.canAccessLedger(ledgerId.value())) {
      throw ApiException.notFound(resource);
    }
  }
}
