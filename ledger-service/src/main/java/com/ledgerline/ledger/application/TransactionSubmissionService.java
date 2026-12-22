package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.persistence.LedgerSqlErrors;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Duration;
import java.util.Optional;
import java.util.concurrent.ThreadLocalRandom;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;

/**
 * Entry point for idempotent postings. Runs each attempt as a complete database transaction and
 * retries, with jittered exponential backoff, when an attempt fails with a lock or serialization
 * error. Because every attempt claims the idempotency key afresh, a retry can never produce a
 * second effect.
 */
@Service
public class TransactionSubmissionService {

  private final IdempotentPostingService delegate;
  private final MeterRegistry registry;
  private final int maxAttempts;
  private final Duration initialBackoff;
  private final Counter attempts;
  private final Counter replays;
  private final Counter keyReuseRejections;

  TransactionSubmissionService(
      IdempotentPostingService delegate,
      MeterRegistry registry,
      @Value("${ledgerline.posting.retry.max-attempts:3}") int maxAttempts,
      @Value("${ledgerline.posting.retry.initial-backoff:25ms}") Duration initialBackoff) {
    if (maxAttempts < 1) {
      throw new IllegalArgumentException("max-attempts must be at least 1");
    }
    this.delegate = delegate;
    this.registry = registry;
    this.maxAttempts = maxAttempts;
    this.initialBackoff = initialBackoff;
    this.attempts =
        Counter.builder("ledger.posting.attempts")
            .description("Database transactions started for idempotent postings")
            .register(registry);
    this.replays =
        Counter.builder("ledger.idempotency.replays")
            .description("Requests answered from a recorded idempotent response")
            .register(registry);
    this.keyReuseRejections =
        Counter.builder("ledger.idempotency.key.reuse.rejections")
            .description("Requests rejected because their key was used for a different request")
            .register(registry);
    LedgerSqlErrors.TRANSIENT_SQL_STATES.forEach(this::retryCounter);
  }

  private Counter retryCounter(String sqlState) {
    return Counter.builder("ledger.posting.retries")
        .description("Posting attempts retried after a transient database failure")
        .tag("sqlstate", sqlState)
        .register(registry);
  }

  public SubmissionOutcome submit(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] requestFingerprint,
      PostingCommand command,
      ResponseRenderer renderer) {
    Timer.Sample sample = Timer.start(registry);
    String outcome = "error";
    try {
      SubmissionOutcome result =
          submitWithRetry(principal, key, requestFingerprint, command, renderer);
      outcome = result.replayed() ? "replayed" : "posted";
      if (result.replayed()) {
        replays.increment();
      }
      return result;
    } catch (LedgerException e) {
      if (e.code() == LedgerErrorCode.IDEMPOTENCY_KEY_REUSED) {
        outcome = "key_reused";
        keyReuseRejections.increment();
      } else {
        outcome = "rejected";
      }
      throw e;
    } catch (TransientPostingFailureException e) {
      outcome = "retries_exhausted";
      throw e;
    } finally {
      sample.stop(
          Timer.builder("ledger.posting.duration")
              .description("Duration of idempotent posting requests, including retries")
              .tag("outcome", outcome)
              .register(registry));
    }
  }

  private SubmissionOutcome submitWithRetry(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] requestFingerprint,
      PostingCommand command,
      ResponseRenderer renderer) {
    for (int attempt = 1; ; attempt++) {
      attempts.increment();
      try {
        return delegate.submit(principal, key, requestFingerprint, command, renderer);
      } catch (RuntimeException e) {
        Optional<String> sqlState = LedgerSqlErrors.transientSqlState(e);
        if (sqlState.isEmpty() || e instanceof LedgerException) {
          throw e;
        }
        if (attempt >= maxAttempts) {
          throw new TransientPostingFailureException(sqlState.get(), attempt, e);
        }
        retryCounter(sqlState.get()).increment();
        pause(attempt);
      }
    }
  }

  private void pause(int failedAttempt) {
    long base = initialBackoff.toMillis() << (failedAttempt - 1);
    long millis = base + ThreadLocalRandom.current().nextLong(base + 1);
    try {
      Thread.sleep(millis);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IllegalStateException("Interrupted while waiting to retry a posting", e);
    }
  }
}
