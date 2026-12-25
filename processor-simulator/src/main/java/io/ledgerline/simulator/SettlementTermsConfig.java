package io.ledgerline.simulator;

import java.math.BigDecimal;
import java.math.RoundingMode;
import java.time.DayOfWeek;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.time.ZonedDateTime;
import java.util.Objects;
import java.util.Set;

/**
 * The simulator's own copy of its settlement terms and fee schedule for one currency, kept apart
 * from the platform's configuration on purpose: the report it produces is independent evidence.
 * Items applied on a business day before the local cutoff trade that day, others on the next
 * business day; they settle {@code lagBusinessDays} business days after the trade day. The fee is
 * basis points of the absolute gross rounded half-even plus a fixed amount, never more than the
 * absolute gross; refunds carry a fee only when {@code chargeRefunds} is set.
 */
public record SettlementTermsConfig(
    String currency,
    ZoneId zone,
    Set<LocalDate> holidays,
    LocalTime cutoffLocalTime,
    int lagBusinessDays,
    int feeBps,
    long feeFixedMinor,
    boolean chargeRefunds) {

  private static final int SEARCH_LIMIT = 3660;

  public SettlementTermsConfig {
    Objects.requireNonNull(currency, "currency");
    Objects.requireNonNull(zone, "zone");
    Objects.requireNonNull(cutoffLocalTime, "cutoffLocalTime");
    holidays = Set.copyOf(holidays);
    if (!currency.matches("[A-Z]{3}")) {
      throw new IllegalArgumentException("currency must be an ISO 4217 code");
    }
    if (lagBusinessDays < 0 || lagBusinessDays > 30) {
      throw new IllegalArgumentException("lag must be between 0 and 30 business days");
    }
    if (feeBps < 0 || feeBps > 10_000 || feeFixedMinor < 0) {
      throw new IllegalArgumentException("fees must be within 0..10000 bps and not negative");
    }
  }

  public boolean isBusinessDay(LocalDate date) {
    DayOfWeek day = date.getDayOfWeek();
    return day != DayOfWeek.SATURDAY && day != DayOfWeek.SUNDAY && !holidays.contains(date);
  }

  public LocalDate nextBusinessDay(LocalDate date) {
    LocalDate d = date;
    for (int i = 0; i < SEARCH_LIMIT; i++) {
      d = d.plusDays(1);
      if (isBusinessDay(d)) {
        return d;
      }
    }
    throw new IllegalStateException("no business day within " + SEARCH_LIMIT + " days");
  }

  public LocalDate settlementDate(Instant appliedAt) {
    LocalDate local = appliedAt.atZone(zone).toLocalDate();
    Instant cutoff = ZonedDateTime.of(local, cutoffLocalTime, zone).toInstant();
    LocalDate day =
        isBusinessDay(local) && appliedAt.isBefore(cutoff) ? local : nextBusinessDay(local);
    for (int i = 0; i < lagBusinessDays; i++) {
      day = nextBusinessDay(day);
    }
    return day;
  }

  public long feeFor(Operation operation, long grossMinor) {
    if (operation == Operation.REFUND && !chargeRefunds) {
      return 0;
    }
    BigDecimal absolute = BigDecimal.valueOf(grossMinor).abs();
    return absolute
        .multiply(BigDecimal.valueOf(feeBps))
        .divide(BigDecimal.valueOf(10_000), 0, RoundingMode.HALF_EVEN)
        .add(BigDecimal.valueOf(feeFixedMinor))
        .min(absolute)
        .longValueExact();
  }
}
