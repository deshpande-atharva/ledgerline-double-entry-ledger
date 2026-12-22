package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.StoredIdempotentResponse;
import com.ledgerline.ledger.persistence.IdempotencyKeyRepository;
import com.ledgerline.ledger.persistence.LedgerRepository;
import com.ledgerline.ledger.persistence.TransactionRepository;
import java.security.MessageDigest;
import java.time.Duration;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Posts a transaction at most once per (principal, idempotency key). The key is claimed, the
 * transaction posted and the response recorded in one database transaction, so either all of them
 * commit or none do. Use {@link TransactionSubmissionService}, which adds retries around this.
 */
@Service
public class IdempotentPostingService {

  private final IdempotencyKeyRepository keys;
  private final LedgerRepository ledgers;
  private final TransactionRepository transactions;
  private final PostingService posting;
  private final Duration lockTimeout;

  IdempotentPostingService(
      IdempotencyKeyRepository keys,
      LedgerRepository ledgers,
      TransactionRepository transactions,
      PostingService posting,
      @Value("${ledgerline.posting.lock-timeout:5s}") Duration lockTimeout) {
    this.keys = keys;
    this.ledgers = ledgers;
    this.transactions = transactions;
    this.posting = posting;
    this.lockTimeout = lockTimeout;
  }

  /**
   * Posts {@code command} unless the key was already used. A committed key with the same request
   * fingerprint returns its recorded response without posting; a different fingerprint is rejected
   * with {@link LedgerErrorCode#IDEMPOTENCY_KEY_REUSED}. A request that fails rolls back its claim,
   * so the key can be retried.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public SubmissionOutcome submit(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] requestFingerprint,
      PostingCommand command,
      ResponseRenderer renderer) {
    keys.setLockTimeout(lockTimeout);
    if (ledgers.find(command.ledgerId()).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + command.ledgerId() + " does not exist");
    }
    if (keys.claim(principal, key, command.ledgerId(), requestFingerprint)) {
      PostingResult result = posting.post(principal, command);
      LedgerTransaction posted =
          transactions
              .find(result.transactionId())
              .orElseThrow(() -> new IllegalStateException("Posted transaction not readable"));
      StoredResponse response = renderer.render(posted);
      keys.complete(principal, key, posted.id(), response.status(), response.body());
      return new SubmissionOutcome(posted.id(), response, false);
    }
    StoredIdempotentResponse stored =
        keys.findCompleted(principal, key)
            .orElseThrow(() ->
                new IllegalStateException("Idempotency key " + key + " exists but is incomplete"));
    if (!MessageDigest.isEqual(stored.requestFingerprint(), requestFingerprint)) {
      throw new LedgerException(
          LedgerErrorCode.IDEMPOTENCY_KEY_REUSED,
          "idempotency key was already used for a different request");
    }
    return new SubmissionOutcome(
        stored.transactionId(), new StoredResponse(stored.status(), stored.body()), true);
  }
}
