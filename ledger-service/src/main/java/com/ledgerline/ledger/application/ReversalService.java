package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.ReversalRules;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.TransactionRepository;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Reverses posted transactions with a new REVERSAL transaction that mirrors the original's posted
 * entries. A transaction is reversed at most once, and a reversal is never reversed; the unique
 * index on the link enforces the first even between concurrent requests. The no-negative rule
 * applies to a reversal like any posting.
 */
@Service
public class ReversalService {

  private final TransactionRepository transactions;
  private final PostingService posting;
  private final Clock clock;
  private final DatabaseRejections rejections;

  ReversalService(
      TransactionRepository transactions,
      PostingService posting,
      Clock clock,
      DatabaseRejections rejections) {
    this.rejections = rejections;
    this.transactions = transactions;
    this.posting = posting;
    this.clock = clock;
  }

  /**
   * Reverses {@code targetId}, effective at {@code effectiveAt} or now. The effective time must lie
   * in an open period and must not precede the reversed transaction's.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public LedgerTransaction reverse(
      PrincipalId principal, TransactionId targetId, String description, Instant effectiveAt) {
    transactions.lockReversalsOf(targetId);
    LedgerTransaction target =
        transactions
            .find(targetId)
            .orElseThrow(() ->
                new LedgerException(
                    LedgerErrorCode.TRANSACTION_NOT_FOUND,
                    "transaction " + targetId + " does not exist"));
    ReversalRules.requireReversible(target);
    if (transactions.findReversalOf(targetId).isPresent()) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_ALREADY_REVERSED,
          "transaction " + targetId + " has already been reversed");
    }
    Instant effective =
        (effectiveAt == null ? clock.instant() : effectiveAt).truncatedTo(ChronoUnit.MICROS);
    ReversalRules.requireEffectiveNotBefore(target, effective);
    try {
      PostingResult reversal =
          posting.record(
              principal,
              new PostingCommand(
                  target.ledgerId(),
                  description == null ? "Reversal of " + targetId : description,
                  effective,
                  ReversalRules.mirror(target),
                  null,
                  null,
                  TransactionKind.REVERSAL,
                  null,
                  null),
              TransactionStatus.POSTED,
              targetId);
      transactions.checkLinkConstraints();
      return transactions.find(reversal.transactionId()).orElseThrow();
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
  }
}
