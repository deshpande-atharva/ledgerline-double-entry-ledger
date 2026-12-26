package com.ledgerline.reconciliation.domain;

import java.util.Optional;

/**
 * Classifies a settlement report line against the settlement item its merchant reference (the
 * processor idempotency key of the capture or refund) leads to. The checks run in a fixed order, so
 * a line has exactly one classification: no item, an item already claimed by another line, then
 * currency, gross, fee and settlement date. A line whose only difference is its date is TIMING: the
 * processor settled the item on another date than Ledgerline's batch.
 */
public final class SettlementMatching {

  private SettlementMatching() {}

  public static ReportLineClass classify(
      ParsedFile.ReportLine line, Optional<ExpectedItem> item, boolean alreadyClaimed) {
    if (item.isEmpty()) {
      return ReportLineClass.UNEXPECTED_IN_REPORT;
    }
    if (alreadyClaimed) {
      return ReportLineClass.DUPLICATE_IN_REPORT;
    }
    ExpectedItem expected = item.get();
    if (!line.currency().equals(expected.currency())) {
      return ReportLineClass.CURRENCY_MISMATCH;
    }
    if (line.grossMinor() != expected.grossMinor()) {
      return ReportLineClass.AMOUNT_MISMATCH;
    }
    if (line.feeMinor() != expected.feeMinor()) {
      return ReportLineClass.FEE_MISMATCH;
    }
    if (!line.settlementDate().equals(expected.settlementDate())) {
      return ReportLineClass.TIMING;
    }
    return ReportLineClass.MATCHED;
  }
}
