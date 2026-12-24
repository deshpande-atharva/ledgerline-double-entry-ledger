package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import java.time.Instant;
import java.util.Optional;

/** A refund of part or all of a captured payment, in the payment's currency. */
public record Refund(
    RefundId id,
    PaymentId paymentId,
    LedgerId ledgerId,
    long amountMinor,
    String reason,
    RefundStatus status,
    Optional<TransactionId> refundTransactionId,
    Optional<Instant> nextResolutionAt,
    PrincipalId createdBy,
    Instant createdAt,
    Optional<Instant> completedAt) {

  public Refund withStatus(RefundStatus next, Instant at) {
    if (!status.canMoveTo(next)) {
      throw new IllegalStateException(
          "refund " + id + " may not move from " + status + " to " + next);
    }
    return new Refund(
        id,
        paymentId,
        ledgerId,
        amountMinor,
        reason,
        next,
        refundTransactionId,
        next.terminal() ? Optional.empty() : nextResolutionAt,
        createdBy,
        createdAt,
        next.terminal() ? Optional.of(at) : completedAt);
  }

  public Refund succeeded(TransactionId transaction, Instant at) {
    Refund done = withStatus(RefundStatus.SUCCEEDED, at);
    return new Refund(
        id,
        paymentId,
        ledgerId,
        amountMinor,
        reason,
        done.status(),
        Optional.of(transaction),
        Optional.empty(),
        createdBy,
        createdAt,
        done.completedAt());
  }

  public Refund withNextResolutionAt(Instant next) {
    return new Refund(
        id,
        paymentId,
        ledgerId,
        amountMinor,
        reason,
        status,
        refundTransactionId,
        Optional.ofNullable(next),
        createdBy,
        createdAt,
        completedAt);
  }
}
