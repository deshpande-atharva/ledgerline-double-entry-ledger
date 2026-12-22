package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.time.Instant;
import java.util.Objects;
import java.util.Optional;

/** A request to convert an amount from one account to another account in a different currency. */
public record FxConversionCommand(
    LedgerId ledgerId,
    AccountId sourceAccountId,
    AccountId targetAccountId,
    Money sourceAmount,
    FxRate rate,
    String rateSource,
    String quoteReference,
    String description,
    String externalReference,
    Instant effectiveAt) {

  public static final int MAX_RATE_SOURCE_LENGTH = 64;
  public static final int MAX_QUOTE_REFERENCE_LENGTH = 128;

  public FxConversionCommand {
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(sourceAccountId, "sourceAccountId");
    Objects.requireNonNull(targetAccountId, "targetAccountId");
    Objects.requireNonNull(sourceAmount, "sourceAmount");
    Objects.requireNonNull(rate, "rate");
    requireLength(rateSource, MAX_RATE_SOURCE_LENGTH, "Rate source");
    requireLength(quoteReference, MAX_QUOTE_REFERENCE_LENGTH, "Quote reference");
  }

  public Optional<Instant> effectiveAtIfSet() {
    return Optional.ofNullable(effectiveAt);
  }

  private static void requireLength(String value, int max, String name) {
    if (value == null || value.isEmpty() || value.length() > max) {
      throw new IllegalArgumentException(name + " must be 1 to " + max + " characters");
    }
  }
}
