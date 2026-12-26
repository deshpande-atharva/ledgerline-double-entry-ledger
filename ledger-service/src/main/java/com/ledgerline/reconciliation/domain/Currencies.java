package com.ledgerline.reconciliation.domain;

import java.util.OptionalInt;

/** The minor-unit exponent of each supported currency. */
@FunctionalInterface
public interface Currencies {

  OptionalInt exponent(String code);
}
