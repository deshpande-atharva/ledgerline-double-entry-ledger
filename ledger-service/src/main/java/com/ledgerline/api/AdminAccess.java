package com.ledgerline.api;

import com.ledgerline.security.ApiKeyPrincipal;
import org.springframework.http.HttpStatus;

/** Access rules for operations that span all ledgers. */
final class AdminAccess {

  private AdminAccess() {}

  static void requireUnrestricted(ApiKeyPrincipal principal) {
    if (principal.ledgerId().isPresent()) {
      throw new ApiException(
          HttpStatus.FORBIDDEN,
          "LEDGER_RESTRICTED_KEY",
          "this operation spans all ledgers and needs a key not restricted to a ledger");
    }
  }
}
