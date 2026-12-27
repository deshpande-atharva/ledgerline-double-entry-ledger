package com.ledgerline.reconciliation.domain;

import java.time.LocalDate;
import java.time.format.DateTimeFormatter;
import java.util.Optional;
import java.util.UUID;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * The counterparty references a bank statement line carries, which both the bank and Ledgerline
 * derive from shared facts: {@code STL:<integration>:<yyyyMMdd>} for a processor's deposit of one
 * settlement date, {@code PAYOUT:<payoutId>} for a payout debit, and {@code FEE} for a bank fee.
 */
public final class StatementReferences {

  public static final String FEE = "FEE";

  private static final DateTimeFormatter DAY = DateTimeFormatter.BASIC_ISO_DATE;
  private static final Pattern SETTLEMENT =
      Pattern.compile("^STL:([A-Za-z0-9._-]{1,48}):([0-9]{8})$");
  private static final Pattern INTEGRATION_PREFIX = Pattern.compile("^STL:([A-Za-z0-9._-]{1,48}):");
  private static final Pattern PAYOUT =
      Pattern.compile("^PAYOUT:([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$");

  private StatementReferences() {}

  /** A processor deposit's reference: integration and settlement date. */
  public record Deposit(String integrationCode, LocalDate settlementDate) {}

  public static String deposit(String integrationCode, LocalDate settlementDate) {
    return "STL:" + integrationCode + ":" + DAY.format(settlementDate);
  }

  public static String payout(UUID payoutId) {
    return "PAYOUT:" + payoutId;
  }

  public static Optional<Deposit> parseDeposit(String reference) {
    Matcher m = SETTLEMENT.matcher(reference);
    if (!m.matches()) {
      return Optional.empty();
    }
    try {
      return Optional.of(new Deposit(m.group(1), LocalDate.parse(m.group(2), DAY)));
    } catch (RuntimeException e) {
      return Optional.empty();
    }
  }

  /** The kind of subject a reference still names when its prefix survived degradation. */
  public static Optional<SubjectType> kindHint(String reference) {
    if (reference.startsWith("STL:")) {
      return Optional.of(SubjectType.SETTLEMENT_BATCH);
    }
    if (reference.startsWith("PAYOUT:")) {
      return Optional.of(SubjectType.PAYOUT);
    }
    return Optional.empty();
  }

  /** The integration code a deposit reference still names when it survived to its separator. */
  public static Optional<String> integrationHint(String reference) {
    Matcher m = INTEGRATION_PREFIX.matcher(reference);
    return m.find() ? Optional.of(m.group(1)) : Optional.empty();
  }

  public static Optional<UUID> parsePayout(String reference) {
    Matcher m = PAYOUT.matcher(reference);
    return m.matches() ? Optional.of(UUID.fromString(m.group(1))) : Optional.empty();
  }
}
