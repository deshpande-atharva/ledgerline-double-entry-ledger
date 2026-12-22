package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.security.Scope;
import io.micrometer.core.instrument.MeterRegistry;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.jdbc.core.simple.JdbcClient;

/** Idempotent posting over HTTP: replay, key reuse, concurrent retries and failed attempts. */
class IdempotencyIT extends ApiIntegrationTest {

  @Autowired JdbcClient jdbc;
  @Autowired MeterRegistry meters;

  private String token;
  private LedgerFixture ledger;

  @BeforeEach
  void setUp() {
    token = issueKey(Scope.LEDGER_READ, Scope.LEDGER_POST, Scope.LEDGER_ADMIN);
    ledger = createLedger(token, "USD");
  }

  private String cashToPayable(String amount) {
    return transfer(ledger.account("BANK_CASH"), ledger.account("MERCHANT_PAYABLE"), amount, "USD");
  }

  private long transactionCount() {
    return jdbc.sql("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :id")
        .param("id", ledger.ledgerId())
        .query(Long.class)
        .single();
  }

  private double counter(String name) {
    var counter = meters.find(name).counter();
    return counter == null ? 0 : counter.count();
  }

  @Test
  void replayReturnsTheOriginalStatusAndBodyByteForByteAndPostsNothing() {
    double replaysBefore = counter("ledger.idempotency.replays");
    Response first = postTransaction(ledger.ledgerId(), token, "order-1", cashToPayable("10.00"));
    Response second = postTransaction(ledger.ledgerId(), token, "order-1", cashToPayable("10.00"));

    assertThat(first.status()).isEqualTo(201);
    assertThat(second.status()).isEqualTo(first.status());
    assertThat(second.body()).isEqualTo(first.body());
    assertThat(first.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    assertThat(second.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(second.headers().getLocation()).isEqualTo(first.headers().getLocation());
    assertThat(transactionCount()).isEqualTo(1);
    assertThat(counter("ledger.idempotency.replays")).isEqualTo(replaysBefore + 1);
  }

  @Test
  void replayMatchesARequestThatDiffersOnlyInFormattingAndKeyOrder() {
    Response first = postTransaction(ledger.ledgerId(), token, "order-2", cashToPayable("4.00"));
    String reordered =
        """
        {
          "entries": [
            {"amount": {"currency": "USD", "amount": "4.00"}, "direction": "DEBIT", "accountId": "%s"},
            {"direction": "CREDIT", "accountId": "%s", "amount": {"amount": "4.00", "currency": "USD"}}
          ],
          "description": "transfer"
        }\
        """
            .formatted(ledger.account("BANK_CASH"), ledger.account("MERCHANT_PAYABLE"));
    Response second = postTransaction(ledger.ledgerId(), token, "order-2", reordered);

    assertThat(second.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(second.body()).isEqualTo(first.body());
    assertThat(transactionCount()).isEqualTo(1);
  }

  @Test
  void sameKeyWithADifferentRequestIsRejected() {
    double rejectionsBefore = counter("ledger.idempotency.key.reuse.rejections");
    postTransaction(ledger.ledgerId(), token, "order-3", cashToPayable("10.00"));

    Response differentAmount =
        postTransaction(ledger.ledgerId(), token, "order-3", cashToPayable("10.01"));
    LedgerFixture other = createLedger(token, "USD");
    Response differentLedger =
        postTransaction(
            other.ledgerId(),
            token,
            "order-3",
            transfer(
                other.account("BANK_CASH"), other.account("MERCHANT_PAYABLE"), "10.00", "USD"));

    assertThat(differentAmount.status()).isEqualTo(422);
    assertThat(differentAmount.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
    assertThat(differentLedger.status()).isEqualTo(422);
    assertThat(differentLedger.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
    assertThat(transactionCount()).isEqualTo(1);
    assertThat(counter("ledger.idempotency.key.reuse.rejections")).isEqualTo(rejectionsBefore + 2);
  }

  @Test
  void fiftyConcurrentIdenticalRequestsPostExactlyOnceAndAllGetTheSameResponse() throws Exception {
    int requests = 50;
    String body = cashToPayable("7.77");
    ExecutorService pool = Executors.newFixedThreadPool(requests);
    CountDownLatch start = new CountDownLatch(1);
    List<Future<Response>> futures = new ArrayList<>();
    try {
      for (int i = 0; i < requests; i++) {
        Callable<Response> call =
            () -> {
              start.await();
              return postTransaction(ledger.ledgerId(), token, "concurrent-1", body);
            };
        futures.add(pool.submit(call));
      }
      start.countDown();
      List<Response> responses = new ArrayList<>();
      for (Future<Response> f : futures) {
        responses.add(f.get(2, TimeUnit.MINUTES));
      }

      assertThat(responses).allSatisfy(r -> assertThat(r.status()).as(r.text()).isEqualTo(201));
      byte[] expected = responses.getFirst().body();
      assertThat(responses).allSatisfy(r -> assertThat(r.body()).isEqualTo(expected));
      long fresh =
          responses.stream()
              .filter(r -> "false".equals(r.headers().getFirst("Idempotent-Replayed")))
              .count();
      assertThat(fresh).isEqualTo(1);
      assertThat(transactionCount()).isEqualTo(1);
    } finally {
      pool.shutdownNow();
    }
  }

  @Test
  void keysAreNamespacedPerApiKey() {
    String otherToken = issueKey(Scope.LEDGER_POST);

    Response mine = postTransaction(ledger.ledgerId(), token, "shared-key", cashToPayable("1.00"));
    Response theirs =
        postTransaction(ledger.ledgerId(), otherToken, "shared-key", cashToPayable("1.00"));

    assertThat(mine.status()).isEqualTo(201);
    assertThat(theirs.status()).isEqualTo(201);
    assertThat(theirs.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    assertThat(theirs.json().path("id")).isNotEqualTo(mine.json().path("id"));
    assertThat(transactionCount()).isEqualTo(2);
  }

  @Test
  void aRejectedRequestDoesNotConsumeItsKey() {
    String spend =
        transfer(
            ledger.account("CUSTOMER_WALLETS"), ledger.account("MERCHANT_PAYABLE"), "25.00", "USD");
    Response rejected = postTransaction(ledger.ledgerId(), token, "spend-1", spend);
    assertThat(rejected.status()).isEqualTo(422);
    assertThat(rejected.code()).isEqualTo("INSUFFICIENT_AVAILABLE_BALANCE");

    Response topUp =
        postTransaction(
            ledger.ledgerId(),
            token,
            "top-up-1",
            transfer(
                ledger.account("BANK_CASH"), ledger.account("CUSTOMER_WALLETS"), "25.00", "USD"));
    assertThat(topUp.status()).isEqualTo(201);

    Response retried = postTransaction(ledger.ledgerId(), token, "spend-1", spend);
    Response replayed = postTransaction(ledger.ledgerId(), token, "spend-1", spend);

    assertThat(retried.status()).isEqualTo(201);
    assertThat(retried.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    assertThat(replayed.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replayed.body()).isEqualTo(retried.body());
    assertThat(transactionCount()).isEqualTo(2);
  }

  @Test
  void keyRowsRecordTheFingerprintTransactionAndExactResponse() {
    Response posted = postTransaction(ledger.ledgerId(), token, "order-9", cashToPayable("9.00"));

    var row =
        jdbc.sql(
                "SELECT transaction_id::text AS tx, response_status, response_body,"
                    + " octet_length(request_fingerprint) AS fp_len"
                    + " FROM ledger.idempotency_keys WHERE idempotency_key = 'order-9'"
                    + " AND ledger_id = :ledger")
            .param("ledger", ledger.ledgerId())
            .query()
            .singleRow();
    assertThat(row.get("tx")).isEqualTo(posted.json().path("id").asString());
    assertThat(((Number) row.get("response_status")).intValue()).isEqualTo(201);
    assertThat(row.get("response_body")).isEqualTo(posted.text());
    assertThat(((Number) row.get("fp_len")).intValue()).isEqualTo(32);
  }

  @Test
  void unusedKeyIdIsStillUnusedAfterAFailedRequest() {
    postTransaction(
        ledger.ledgerId(),
        token,
        "never-stored",
        transfer(ledger.account("BANK_CASH"), UUID.randomUUID(), "1.00", "USD"));

    long rows =
        jdbc.sql(
                "SELECT count(*) FROM ledger.idempotency_keys WHERE idempotency_key = 'never-stored'")
            .query(Long.class)
            .single();
    assertThat(rows).isZero();
  }
}
