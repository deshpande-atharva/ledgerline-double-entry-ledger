package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.time.Instant;
import java.util.Objects;
import java.util.Optional;

/**
 * Reserved funds moving from a source to a destination account. The authorization is a PENDING
 * transaction; capture posts a separate transaction for the captured amount and archives the
 * authorization; release and expiry archive it without posting anything. A hold managed by payments
 * belongs to a wallet payment and changes state only together with it.
 */
public record Hold(
    HoldId id,
    LedgerId ledgerId,
    TransactionId authorizationTransactionId,
    AccountId sourceAccountId,
    AccountId destinationAccountId,
    Money authorizedAmount,
    HoldState state,
    Optional<Money> capturedAmount,
    Optional<TransactionId> captureTransactionId,
    Instant expiresAt,
    PrincipalId createdBy,
    Optional<PrincipalId> closedBy,
    Instant createdAt,
    Optional<Instant> closedAt,
    boolean managedByPayments) {

  public Hold {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(authorizationTransactionId, "authorizationTransactionId");
    Objects.requireNonNull(sourceAccountId, "sourceAccountId");
    Objects.requireNonNull(destinationAccountId, "destinationAccountId");
    Objects.requireNonNull(authorizedAmount, "authorizedAmount");
    Objects.requireNonNull(state, "state");
    Objects.requireNonNull(capturedAmount, "capturedAmount");
    Objects.requireNonNull(captureTransactionId, "captureTransactionId");
    Objects.requireNonNull(expiresAt, "expiresAt");
    Objects.requireNonNull(createdBy, "createdBy");
    Objects.requireNonNull(closedBy, "closedBy");
    Objects.requireNonNull(createdAt, "createdAt");
    Objects.requireNonNull(closedAt, "closedAt");
  }
}
