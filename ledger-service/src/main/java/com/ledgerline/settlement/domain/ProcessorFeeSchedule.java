package com.ledgerline.settlement.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.math.BigDecimal;
import java.math.RoundingMode;
import java.util.Objects;
import java.util.UUID;

/**
 * The fee a processor withholds per settled item in one currency: basis points of the item's
 * absolute gross, rounded HALF_EVEN, plus a fixed amount, never more than the absolute gross.
 */
public record ProcessorFeeSchedule(
    UUID integrationId,
    CurrencyCode currency,
    int feeBps,
    long feeFixedMinor,
    RefundFeePolicy refundFeePolicy) {

  private static final BigDecimal BASIS_POINTS = BigDecimal.valueOf(10_000);

  public ProcessorFeeSchedule {
    Objects.requireNonNull(integrationId, "integrationId");
    Objects.requireNonNull(currency, "currency");
    Objects.requireNonNull(refundFeePolicy, "refundFeePolicy");
    if (feeBps < 0 || feeBps > 10_000) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_FEE_SCHEDULE, "fee basis points are between 0 and 10000");
    }
    if (feeFixedMinor < 0) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_FEE_SCHEDULE, "the fixed fee is not negative");
    }
  }

  /**
   * The processor fee of an item: {@code min(round_half_even(|gross| * bps / 10000) + fixed,
   * |gross|)} for a capture, and for a refund the same under {@link RefundFeePolicy#CHARGE} or zero
   * under {@link RefundFeePolicy#NONE}.
   */
  public long feeFor(SettlementItemKind kind, long grossMinor) {
    if (kind == SettlementItemKind.CAPTURE ? grossMinor <= 0 : grossMinor >= 0) {
      throw new IllegalArgumentException(
          "a "
              + kind
              + " has a "
              + (kind == SettlementItemKind.CAPTURE ? "positive" : "negative")
              + " gross");
    }
    if (kind == SettlementItemKind.REFUND && refundFeePolicy == RefundFeePolicy.NONE) {
      return 0;
    }
    BigDecimal absolute = BigDecimal.valueOf(grossMinor).abs();
    BigDecimal fee =
        absolute
            .multiply(BigDecimal.valueOf(feeBps))
            .divide(BASIS_POINTS, 0, RoundingMode.HALF_EVEN)
            .add(BigDecimal.valueOf(feeFixedMinor));
    return fee.min(absolute).longValueExact();
  }
}
