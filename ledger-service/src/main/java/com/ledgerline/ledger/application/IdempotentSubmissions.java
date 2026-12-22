package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.persistence.LedgerSqlErrors;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Duration;
import java.util.Optional;
import java.util.concurrent.ThreadLocalRandom;
import java.util.function.Supplier;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;

/**
 * Entry point for every idempotent, financially effective operation. Runs each attempt as a
 * complete database transaction through {@link IdempotentExecutor} and retries, with jittered
 * exponential backoff, when an attempt fails with a lock or serialization error. Because every
 * attempt claims the idempotency key afresh, a retry can never produce a second effect.
 *
 * <p>The {@code ledger.posting.*} metrics count all of these operations; the duration timer is
 * tagged with the operation.
 */
@Service
public class IdempotentSubmissions {

  private final IdempotentExecutor executor;
  private final MeterRegistry registry;
  private final int maxAttempts;
  private final Duration initialBackoff;
  private final Counter attempts;
  private final Counter replays;
  private final Counter keyReuseRejections;

  IdempotentSubmissions(
      IdempotentExecutor executor,
      MeterRegistry registry,
      @Value("${ledgerline.posting.retry.max-attempts:3}") int maxAttempts,
      @Value("${ledgerline.posting.retry.initial-backoff:25ms}") Duration initialBackoff) {
    if (maxAttempts < 1) {
      throw new IllegalArgumentException("max-attempts must be at least 1");
    }
    this.executor = executor;
    this.registry = registry;
    this.maxAttempts = maxAttempts;
    this.initialBackoff = initialBackoff;
    this.attempts =
        Counter.builder("ledger.posting.attempts")
            .description("Database transactions started for idempotent operations")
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
        .description("Idempotent operation attempts retried after a transient database failure")
        .tag("sqlstate", sqlState)
        .register(registry);
  }

  /**
   * Performs {@code operation} at most once for the request's key, retrying transient failures.
   *
   * @param operation runs inside the executor's transaction; it may run more than once if an
   *     attempt fails transiently, but at most one run commits
   */
  public SubmissionOutcome submit(IdempotentRequest request, Supplier<OperationResult> operation) {
    Timer.Sample sample = Timer.start(registry);
    String outcome = "error";
    try {
      SubmissionOutcome result = submitWithRetry(request, operation);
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
              .description("Duration of idempotent operations, including retries")
              .tag("operation", request.operation().name().toLowerCase())
              .tag("outcome", outcome)
              .register(registry));
    }
  }

  private SubmissionOutcome submitWithRetry(
      IdempotentRequest request, Supplier<OperationResult> operation) {
    for (int attempt = 1; ; attempt++) {
      attempts.increment();
      try {
        return executor.execute(request, operation);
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
      throw new IllegalStateException("Interrupted while waiting to retry", e);
    }
  }
}
