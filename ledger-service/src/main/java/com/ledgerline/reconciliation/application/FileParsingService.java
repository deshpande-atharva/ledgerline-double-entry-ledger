package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.reconciliation.domain.BankStatementParser;
import com.ledgerline.reconciliation.domain.Currencies;
import com.ledgerline.reconciliation.domain.FileRejection;
import com.ledgerline.reconciliation.domain.FileStatus;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.domain.ParsedFile;
import com.ledgerline.reconciliation.domain.PayoutStatusParser;
import com.ledgerline.reconciliation.domain.RejectReason;
import com.ledgerline.reconciliation.domain.SettlementReportParser;
import com.ledgerline.reconciliation.iso20022.Camt053Parser;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import com.ledgerline.reconciliation.persistence.ReferenceRepository;
import com.ledgerline.reconciliation.persistence.ReferenceRepository.PayoutFileRef;
import com.ledgerline.reconciliation.persistence.StagedLineRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Optional;
import java.util.OptionalInt;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Validates a RECEIVED file whole and stages its lines, in one transaction that locks the file row
 * first. A file that fails any check is REJECTED with a reason and stages nothing; a file that
 * passes becomes PARSED with every line staged. A file that is no longer RECEIVED is left as it is.
 */
@Service
public class FileParsingService {

  private final InboundFileRepository files;
  private final StagedLineRepository lines;
  private final ReferenceRepository references;
  private final LedgerQueryService ledger;
  private final ReconciliationEvents events;
  private final ReconciliationMetrics metrics;
  private final Clock clock;

  FileParsingService(
      InboundFileRepository files,
      StagedLineRepository lines,
      ReferenceRepository references,
      LedgerQueryService ledger,
      ReconciliationEvents events,
      ReconciliationMetrics metrics,
      Clock clock) {
    this.files = files;
    this.lines = lines;
    this.references = references;
    this.ledger = ledger;
    this.events = events;
    this.metrics = metrics;
    this.clock = clock;
  }

  @Transactional
  public InboundFile parse(UUID fileId) {
    InboundFile file = files.lock(fileId).orElseThrow();
    if (file.status() != FileStatus.RECEIVED) {
      return file;
    }
    Instant now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    try {
      ParsedFile parsed = validate(file, files.content(fileId));
      lines.insert(fileId, parsed.lines());
      files.markParsed(fileId, parsed, now);
    } catch (FileRejection rejection) {
      files.markRejected(fileId, rejection.reason(), rejection.detail(), now);
      InboundFile rejected = files.find(fileId).orElseThrow();
      events.fileFinished(rejected, Optional.empty(), Optional.empty(), now);
      metrics.fileFinished(rejected.kind().name(), FileStatus.REJECTED.name());
      return rejected;
    }
    return files.find(fileId).orElseThrow();
  }

  private ParsedFile validate(InboundFile file, byte[] content) {
    Currencies currencies =
        code -> {
          if (!code.matches("^[A-Z]{3}$")) {
            return OptionalInt.empty();
          }
          return ledger
              .currency(CurrencyCode.of(code))
              .map(CurrencyUnit::minorUnitExponent)
              .map(OptionalInt::of)
              .orElse(OptionalInt.empty());
        };
    return switch (file.kind()) {
      case SETTLEMENT_REPORT -> {
        if (!references.integrationExists(file.source())) {
          throw new FileRejection(
              RejectReason.UNKNOWN_SOURCE, "no processor integration has code " + file.source());
        }
        yield SettlementReportParser.parse(content, currencies);
      }
      case PAYOUT_STATUS -> {
        ParsedFile parsed = PayoutStatusParser.parse(content, currencies);
        UUID payoutFileId = parsed.payoutFileId().orElseThrow();
        PayoutFileRef payoutFile =
            references
                .payoutFile(payoutFileId)
                .filter(f -> f.ledgerId().equals(file.ledgerId()))
                .orElseThrow(() ->
                    new FileRejection(
                        RejectReason.UNKNOWN_PAYOUT_FILE,
                        "payout file " + payoutFileId + " does not exist in the ledger"));
        if (!payoutFile.currency().equals(parsed.currency())
            || !payoutFile.payoutDate().equals(parsed.businessDate())) {
          throw new FileRejection(
              RejectReason.PAYOUT_FILE_MISMATCH,
              "payout file %s is for %s %s, not %s %s"
                  .formatted(
                      payoutFileId,
                      payoutFile.currency(),
                      payoutFile.payoutDate(),
                      parsed.currency(),
                      parsed.businessDate()));
        }
        yield parsed;
      }
      case BANK_STATEMENT ->
          Camt053Parser.looksLikeXml(content)
              ? Camt053Parser.parse(content, currencies)
              : BankStatementParser.parse(content, currencies);
    };
  }
}
