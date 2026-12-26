package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.domain.FileStatus;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import com.ledgerline.reconciliation.persistence.StagedLineRepository;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Optional;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Reconciles a PARSED file in one transaction that locks the file row first: every staged line is
 * classified, breaks and postings are recorded, and the file becomes RECONCILED with its event. A
 * failure rolls all of it back and leaves the file PARSED, so running it again starts afresh; the
 * unique match constraints guarantee no line, item, deposit or payout clearance is recorded twice
 * even so. Effects are attributed to the principal that registered the file.
 */
@Service
public class ReconciliationService {

  private final InboundFileRepository files;
  private final StagedLineRepository lines;
  private final BreakRepository breaks;
  private final SettlementReportReconciler settlementReports;
  private final PayoutStatusReconciler payoutStatus;
  private final BankStatementReconciler bankStatements;
  private final ReconciliationEvents events;
  private final ReconciliationMetrics metrics;
  private final Clock clock;

  ReconciliationService(
      InboundFileRepository files,
      StagedLineRepository lines,
      BreakRepository breaks,
      SettlementReportReconciler settlementReports,
      PayoutStatusReconciler payoutStatus,
      BankStatementReconciler bankStatements,
      ReconciliationEvents events,
      ReconciliationMetrics metrics,
      Clock clock) {
    this.files = files;
    this.lines = lines;
    this.breaks = breaks;
    this.settlementReports = settlementReports;
    this.payoutStatus = payoutStatus;
    this.bankStatements = bankStatements;
    this.events = events;
    this.metrics = metrics;
    this.clock = clock;
  }

  @Transactional
  public InboundFile reconcile(UUID fileId) {
    InboundFile file = files.lock(fileId).orElseThrow();
    if (file.status() != FileStatus.PARSED) {
      return file;
    }
    ReconcileContext ctx = new ReconcileContext(file, PrincipalId.of(file.receivedBy()));
    switch (file.kind()) {
      case SETTLEMENT_REPORT -> settlementReports.reconcile(ctx);
      case PAYOUT_STATUS -> payoutStatus.reconcile(ctx);
      case BANK_STATEMENT -> bankStatements.reconcile(ctx);
    }
    Instant now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    files.markReconciled(fileId, now);
    InboundFile reconciled = files.find(fileId).orElseThrow();
    long matched = lines.matchedLines(fileId);
    long opened = breaks.openedByFile(fileId);
    events.fileFinished(reconciled, Optional.of((int) matched), Optional.of((int) opened), now);
    metrics.fileFinished(file.kind().name(), FileStatus.RECONCILED.name());
    metrics.linesMatched(file.kind().name(), matched);
    return reconciled;
  }
}
