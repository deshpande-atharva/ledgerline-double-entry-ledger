package com.ledgerline.payments.domain;

import java.math.BigDecimal;
import java.math.RoundingMode;

/** Merchant fees: basis points of the captured amount, rounded HALF_EVEN, plus a fixed amount. */
public final class Fees {

  private static final BigDecimal BASIS_POINTS = BigDecimal.valueOf(10_000);

  private Fees() {}

  /**
   * {@code round_half_even(amount * bps / 10000) + fixed}, capped at {@code amount}: a fee never
   * exceeds the money captured, so the merchant's share of a capture is never negative.
   */
  public static long fee(long amountMinor, int bps, long fixedMinor) {
    if (amountMinor <= 0) {
      throw new IllegalArgumentException("amount must be positive");
    }
    if (bps < 0 || bps > 10_000 || fixedMinor < 0) {
      throw new IllegalArgumentException("fee schedule is invalid");
    }
    BigDecimal percentage =
        BigDecimal.valueOf(amountMinor)
            .multiply(BigDecimal.valueOf(bps))
            .divide(BASIS_POINTS, 0, RoundingMode.HALF_EVEN);
    BigDecimal total = percentage.add(BigDecimal.valueOf(fixedMinor));
    return total.min(BigDecimal.valueOf(amountMinor)).longValueExact();
  }
}
