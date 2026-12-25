package com.ledgerline.settlement.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.time.LocalTime;
import java.util.Objects;
import java.util.UUID;

/**
 * How an integration settles one currency: on the given calendar, items captured before the local
 * cutoff time of a business day are settled {@code lagBusinessDays} business days later.
 */
public record SettlementTerms(
    UUID integrationId,
    CurrencyCode currency,
    String calendarCode,
    LocalTime cutoffLocalTime,
    int lagBusinessDays) {

  public static final int MAX_LAG = 30;

  public SettlementTerms {
    Objects.requireNonNull(integrationId, "integrationId");
    Objects.requireNonNull(currency, "currency");
    Objects.requireNonNull(calendarCode, "calendarCode");
    Objects.requireNonNull(cutoffLocalTime, "cutoffLocalTime");
    if (cutoffLocalTime.getSecond() != 0 || cutoffLocalTime.getNano() != 0) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_SETTLEMENT_TERMS, "the cutoff is a whole minute");
    }
    if (lagBusinessDays < 0 || lagBusinessDays > MAX_LAG) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_SETTLEMENT_TERMS,
          "the settlement lag is between 0 and " + MAX_LAG + " business days");
    }
  }
}
