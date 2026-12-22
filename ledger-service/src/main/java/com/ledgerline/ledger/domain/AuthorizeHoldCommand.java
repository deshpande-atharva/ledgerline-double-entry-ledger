package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.time.Instant;
import java.util.Objects;

/** A request to reserve {@code amount} moving from a source to a destination account. */
public record AuthorizeHoldCommand(
    LedgerId ledgerId,
    AccountId sourceAccountId,
    AccountId destinationAccountId,
    Money amount,
    Instant expiresAt,
    String description,
    String externalReference) {

  public AuthorizeHoldCommand {
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(sourceAccountId, "sourceAccountId");
    Objects.requireNonNull(destinationAccountId, "destinationAccountId");
    Objects.requireNonNull(amount, "amount");
    Objects.requireNonNull(expiresAt, "expiresAt");
  }
}
