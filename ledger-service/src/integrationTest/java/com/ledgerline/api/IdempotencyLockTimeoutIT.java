package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.security.IssuedApiKey;
import com.ledgerline.security.Scope;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.time.Duration;
import java.util.EnumSet;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

/**
 * A request whose idempotency key is held by another open transaction waits at most the lock
 * timeout per attempt, then fails with 503 so the client retries later with the same key.
 */
@SpringBootTest(
    webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
    properties = {
      "ledgerline.posting.lock-timeout=" + IdempotencyLockTimeoutIT.LOCK_TIMEOUT_MS + "ms",
      "ledgerline.posting.retry.max-attempts=3"
    })
class IdempotencyLockTimeoutIT extends ApiIntegrationTest {

  static final int LOCK_TIMEOUT_MS = 300;

  @Autowired MeterRegistry meters;

  @Test
  void requestWaitsForAnInFlightHolderOfItsKeyThenFailsTransientlyAndCanBeRetried()
      throws Exception {
    IssuedApiKey key =
        apiKeys.issue(
            "lock-timeout",
            EnumSet.of(Scope.LEDGER_POST, Scope.LEDGER_ADMIN, Scope.LEDGER_READ),
            null);
    LedgerFixture ledger = createLedger(key.token(), "USD");
    String body =
        transfer(ledger.account("BANK_CASH"), ledger.account("MERCHANT_PAYABLE"), "3.00", "USD");
    double retriesBefore = retries();

    try (Connection holder = connectAsOwner()) {
      holder.setAutoCommit(false);
      try (PreparedStatement claim =
          holder.prepareStatement(
              "INSERT INTO ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id,"
                  + " operation, request_fingerprint) VALUES (?, 'held-key', ?,"
                  + " 'POST_TRANSACTION', decode(repeat('ab', 32), 'hex'))")) {
        claim.setObject(1, key.keyId());
        claim.setObject(2, ledger.ledgerId());
        claim.executeUpdate();
      }

      long started = System.nanoTime();
      Response blocked = postTransaction(ledger.ledgerId(), key.token(), "held-key", body);
      Duration waited = Duration.ofNanos(System.nanoTime() - started);

      assertThat(blocked.status()).isEqualTo(503);
      assertThat(blocked.code()).isEqualTo("TRANSIENT_FAILURE");
      assertThat(blocked.headers().getFirst("Retry-After")).isEqualTo("1");
      assertThat(blocked.json().path("detail").asString()).contains("55P03");
      assertThat(waited).isGreaterThanOrEqualTo(Duration.ofMillis(3L * LOCK_TIMEOUT_MS));
      assertThat(retries() - retriesBefore).isEqualTo(2);

      holder.rollback();
    }

    Response afterRelease = postTransaction(ledger.ledgerId(), key.token(), "held-key", body);
    Response replay = postTransaction(ledger.ledgerId(), key.token(), "held-key", body);

    assertThat(afterRelease.status()).isEqualTo(201);
    assertThat(afterRelease.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
  }

  private double retries() {
    Counter counter = meters.find("ledger.posting.retries").tag("sqlstate", "55P03").counter();
    return counter == null ? 0 : counter.count();
  }
}
