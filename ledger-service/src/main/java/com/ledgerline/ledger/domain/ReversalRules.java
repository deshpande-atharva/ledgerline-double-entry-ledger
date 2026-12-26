package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.List;

/** Validation and entry construction for reversals. Pure functions over domain values. */
public final class ReversalRules {

  private ReversalRules() {}

  /**
   * Only posted transactions can be reversed, and never a reversal: correcting a reversal is done
   * by posting the original movement again, as a new transaction.
   */
  public static void requireReversible(LedgerTransaction target) {
    if (target.status() != TransactionStatus.POSTED) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE,
          "transaction " + target.id() + " is " + target.status() + "; only POSTED is reversible");
    }
    if (target.kind() == TransactionKind.REVERSAL) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE,
          "transaction " + target.id() + " is itself a reversal");
    }
    if (target.kind() == TransactionKind.PAYOUT
        || target.kind() == TransactionKind.PAYOUT_REVERSAL) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE,
          "transaction "
              + target.id()
              + " belongs to a payout; payouts are corrected by canceling or returning them,"
              + " not reversed");
    }
    if (target.kind().bankReconciliation()) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE,
          "transaction "
              + target.id()
              + " recognizes a matched bank statement line; bank cash is corrected through the"
              + " reconciliation break register, not reversed");
    }
    if (target.kind() == TransactionKind.SETTLEMENT) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE,
          "transaction "
              + target.id()
              + " settles a batch; settlements are corrected through"
              + " reconciliation, not reversed");
    }
  }

  public static void requireEffectiveNotBefore(LedgerTransaction target, Instant effectiveAt) {
    if (effectiveAt.isBefore(target.effectiveAt())) {
      throw new LedgerException(
          LedgerErrorCode.REVERSAL_EFFECTIVE_BEFORE_TARGET,
          "a reversal cannot be effective at %s, before the reversed transaction (%s)"
              .formatted(effectiveAt, target.effectiveAt()));
    }
  }

  /** The target's posted entries with every direction flipped, in the target's entry order. */
  public static List<EntryLine> mirror(LedgerTransaction target) {
    List<EntryLine> lines =
        target.entries().stream()
            .filter(e -> e.status() == EntryStatus.POSTED)
            .map(e -> new EntryLine(e.accountId(), e.direction().opposite(), e.amount()))
            .toList();
    if (lines.size() < 2) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE,
          "transaction " + target.id() + " has no posted entries to reverse");
    }
    return lines;
  }
}
