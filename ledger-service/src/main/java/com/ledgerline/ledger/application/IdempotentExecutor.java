package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.StoredIdempotentResponse;
import com.ledgerline.ledger.persistence.IdempotencyKeyRepository;
import com.ledgerline.ledger.persistence.LedgerRepository;
import java.security.MessageDigest;
import java.time.Duration;
import java.util.function.Supplier;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Performs an operation at most once per (principal, idempotency key). The key is claimed, the
 * operation performed and its response recorded in one database transaction, so either all of them
 * commit or none do. Use {@link IdempotentSubmissions}, which adds retries around this.
 */
@Service
public class IdempotentExecutor {

  private final IdempotencyKeyRepository keys;
  private final LedgerRepository ledgers;
  private final Duration lockTimeout;

  IdempotentExecutor(
      IdempotencyKeyRepository keys,
      LedgerRepository ledgers,
      @Value("${ledgerline.posting.lock-timeout:5s}") Duration lockTimeout) {
    this.keys = keys;
    this.ledgers = ledgers;
    this.lockTimeout = lockTimeout;
  }

  /**
   * Performs {@code operation} unless the key was already used. The key is claimed before the
   * operation takes any other lock. A committed key with the same request fingerprint returns its
   * recorded response without performing anything; a different fingerprint is rejected with {@link
   * LedgerErrorCode#IDEMPOTENCY_KEY_REUSED}. An operation that fails rolls back its claim, so the
   * key can be retried.
   *
   * @param operation runs inside this method's transaction and returns the response to record
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public SubmissionOutcome execute(IdempotentRequest request, Supplier<OperationResult> operation) {
    keys.setLockTimeout(lockTimeout);
    if (ledgers.find(request.ledgerId()).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + request.ledgerId() + " does not exist");
    }
    if (keys.claim(
        request.principal(),
        request.key(),
        request.ledgerId(),
        request.operation().name(),
        request.fingerprint())) {
      OperationResult result = operation.get();
      keys.complete(
          request.principal(),
          request.key(),
          result.transactionId(),
          result.resourceType().name(),
          result.resourceId(),
          result.response().status(),
          result.response().body(),
          result.response().location());
      return new SubmissionOutcome(
          result.transactionId(), result.resourceId(), result.response(), false);
    }
    StoredIdempotentResponse stored =
        keys.findCompleted(request.principal(), request.key())
            .orElseThrow(() ->
                new IllegalStateException(
                    "Idempotency key " + request.key() + " exists but is incomplete"));
    if (!MessageDigest.isEqual(stored.requestFingerprint(), request.fingerprint())) {
      throw new LedgerException(
          LedgerErrorCode.IDEMPOTENCY_KEY_REUSED,
          "idempotency key was already used for a different request");
    }
    return new SubmissionOutcome(
        stored.transactionId().orElse(null),
        stored.resourceId(),
        new StoredResponse(stored.status(), stored.body(), stored.location()),
        true);
  }
}
