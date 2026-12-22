package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.math.BigDecimal;
import java.time.Instant;
import java.util.Objects;

/**
 * A recorded FX conversion: the rate applied, the exact unrounded target in target minor units, the
 * rounding mode and the residual left by rounding, and the transaction that posted its legs.
 */
public record FxConversion(
    FxConversionId id,
    LedgerId ledgerId,
    TransactionId transactionId,
    AccountId sourceAccountId,
    AccountId targetAccountId,
    Money sourceAmount,
    Money targetAmount,
    BigDecimal rate,
    BigDecimal unroundedTargetMinor,
    String roundingMode,
    BigDecimal residualMinor,
    String rateSource,
    String quoteReference,
    PrincipalId createdBy,
    Instant createdAt) {

  public FxConversion {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(transactionId, "transactionId");
    Objects.requireNonNull(sourceAccountId, "sourceAccountId");
    Objects.requireNonNull(targetAccountId, "targetAccountId");
    Objects.requireNonNull(sourceAmount, "sourceAmount");
    Objects.requireNonNull(targetAmount, "targetAmount");
    Objects.requireNonNull(rate, "rate");
    Objects.requireNonNull(unroundedTargetMinor, "unroundedTargetMinor");
    Objects.requireNonNull(roundingMode, "roundingMode");
    Objects.requireNonNull(residualMinor, "residualMinor");
    Objects.requireNonNull(rateSource, "rateSource");
    Objects.requireNonNull(quoteReference, "quoteReference");
    Objects.requireNonNull(createdBy, "createdBy");
    Objects.requireNonNull(createdAt, "createdAt");
  }
}
