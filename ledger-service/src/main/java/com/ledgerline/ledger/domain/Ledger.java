package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.Objects;

public record Ledger(LedgerId id, String name, CurrencyCode defaultCurrency) {

  public Ledger {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(defaultCurrency, "defaultCurrency");
    if (name == null || name.isBlank()) {
      throw new IllegalArgumentException("Ledger name must not be blank");
    }
  }
}
