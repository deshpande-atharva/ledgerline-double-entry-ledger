package com.ledgerline.shared.money;

/** Overflow-checked arithmetic on minor-unit amounts. */
public final class MoneyMath {

  private MoneyMath() {}

  public static long add(long a, long b) {
    try {
      return Math.addExact(a, b);
    } catch (ArithmeticException e) {
      throw new AmountOverflowException("Overflow adding " + a + " and " + b);
    }
  }

  public static long subtract(long a, long b) {
    try {
      return Math.subtractExact(a, b);
    } catch (ArithmeticException e) {
      throw new AmountOverflowException("Overflow subtracting " + b + " from " + a);
    }
  }

  public static long negate(long a) {
    try {
      return Math.negateExact(a);
    } catch (ArithmeticException e) {
      throw new AmountOverflowException("Overflow negating " + a);
    }
  }
}
