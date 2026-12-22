package com.ledgerline.shared.money;

import java.util.Objects;

/** An exact amount of money: a signed count of minor units in one currency. */
public record Money(long amountMinor, CurrencyCode currency) {

  public Money {
    Objects.requireNonNull(currency, "currency");
  }

  public static Money of(long amountMinor, CurrencyCode currency) {
    return new Money(amountMinor, currency);
  }

  public static Money zero(CurrencyCode currency) {
    return new Money(0, currency);
  }

  public Money plus(Money other) {
    requireSameCurrency(other);
    return new Money(MoneyMath.add(amountMinor, other.amountMinor), currency);
  }

  public Money minus(Money other) {
    requireSameCurrency(other);
    return new Money(MoneyMath.subtract(amountMinor, other.amountMinor), currency);
  }

  public Money negate() {
    return new Money(MoneyMath.negate(amountMinor), currency);
  }

  public boolean isZero() {
    return amountMinor == 0;
  }

  public boolean isPositive() {
    return amountMinor > 0;
  }

  public boolean isNegative() {
    return amountMinor < 0;
  }

  private void requireSameCurrency(Money other) {
    if (!currency.equals(other.currency)) {
      throw new CurrencyMismatchException(currency, other.currency);
    }
  }

  @Override
  public String toString() {
    return amountMinor + " " + currency + " (minor units)";
  }
}
