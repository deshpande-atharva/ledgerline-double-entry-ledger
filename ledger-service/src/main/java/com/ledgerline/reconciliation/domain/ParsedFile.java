package com.ledgerline.reconciliation.domain;

import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.UUID;

/** An inbound file that passed whole-file validation, with every line parsed. */
public record ParsedFile(
    String formatVersion,
    String currency,
    LocalDate businessDate,
    String reference,
    long totalMinor,
    Optional<UUID> payoutFileId,
    OptionalLong openingBalanceMinor,
    OptionalLong closingBalanceMinor,
    List<? extends Line> lines) {

  public ParsedFile {
    lines = List.copyOf(lines);
  }

  /** A parsed line, with its line number in the file. */
  public sealed interface Line permits ReportLine, StatusLine, StatementLine {
    int lineNo();
  }

  /** A settlement report row. Amounts are signed minor units; refunds have a negative gross. */
  public record ReportLine(
      int lineNo,
      LocalDate settlementDate,
      String batchReference,
      String processorReference,
      String merchantReference,
      String authorizationReference,
      String operation,
      long grossMinor,
      long feeMinor,
      long netMinor,
      String currency,
      Instant capturedAt)
      implements Line {}

  /** A payout status line; the amount is in minor units of the file's currency. */
  public record StatusLine(
      int lineNo, UUID payoutId, String status, long amountMinor, Optional<String> returnReason)
      implements Line {}

  /** A bank statement line; the amount is signed, credits to the bank account positive. */
  public record StatementLine(
      int lineNo,
      LocalDate valueDate,
      String bankReference,
      String description,
      long amountMinor,
      String counterpartyReference)
      implements Line {}
}
