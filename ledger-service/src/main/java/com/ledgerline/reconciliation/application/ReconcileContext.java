package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.domain.InboundFile;
import java.time.LocalDate;
import java.util.UUID;

/** The PARSED file being reconciled, locked, and the principal its effects are attributed to. */
record ReconcileContext(InboundFile file, PrincipalId principal) {

  UUID fileId() {
    return file.id();
  }

  UUID ledgerId() {
    return file.ledgerId();
  }

  String currency() {
    return file.currency().orElseThrow();
  }

  LocalDate businessDate() {
    return file.businessDate().orElseThrow();
  }
}
