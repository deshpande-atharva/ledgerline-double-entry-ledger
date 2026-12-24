package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.payments.adapter.HttpProcessorClient;
import com.ledgerline.payments.application.PaymentJobs;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.HttpMethod;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import tools.jackson.databind.JsonNode;

/**
 * Base of payment tests: two processor simulators in the test JVM, short processor timeouts, and
 * helpers that set up a ledger with a merchant, both simulators as processors and a funded wallet.
 * Background payment jobs are off; tests run them explicitly through {@link PaymentJobs}.
 */
public abstract class PaymentsApiTest extends ApiIntegrationTest {

  protected static final Simulator SIM_A = Simulator.start(11);
  protected static final Simulator SIM_B = Simulator.start(22);
  protected static final String SIM_A_CALLBACK_SECRET = "sim-a-callback-secret-for-tests";
  protected static final String SIM_B_CALLBACK_SECRET = "sim-b-callback-secret-for-tests";

  @DynamicPropertySource
  static void paymentProperties(DynamicPropertyRegistry registry) {
    registry.add("ledgerline.payments.processor.connect-timeout", () -> "500ms");
    registry.add("ledgerline.payments.processor.read-timeout", () -> "1s");
    registry.add("ledgerline.payments.recovery.margin", () -> "500ms");
    registry.add("ledgerline.payments.resolver.settle-window", () -> "2s");
    registry.add("ledgerline.payments.resolver.retry-delay", () -> "100ms");
    registry.add("ledgerline.payments.resolver.max-delay", () -> "400ms");
    registry.add("ledgerline.payments.resolver.lease", () -> "5s");
    registry.add("ledgerline.payments.circuit-breaker.minimum-calls", () -> "4");
    registry.add("ledgerline.payments.circuit-breaker.sliding-window-size", () -> "4");
    registry.add("ledgerline.payments.circuit-breaker.wait-in-open", () -> "60s");
    registry.add("ledgerline.payments.inquiry-circuit-breaker.minimum-calls", () -> "4");
    registry.add("ledgerline.payments.inquiry-circuit-breaker.sliding-window-size", () -> "4");
    registry.add("ledgerline.payments.inquiry-circuit-breaker.wait-in-open", () -> "2s");
    registry.add("ledgerline.payments.inquiry-circuit-breaker.half-open-calls", () -> "1");
    registry.add("ledgerline.payments.callbacks.secrets[SIM-A]", () -> SIM_A_CALLBACK_SECRET);
    registry.add("ledgerline.payments.callbacks.secrets[SIM-B]", () -> SIM_B_CALLBACK_SECRET);
    registry.add("ledgerline.payments.callbacks.retry-delay", () -> "200ms");
    registry.add("ledgerline.payments.callbacks.unmatched-window", () -> "1s");
    registry.add("ledgerline.payments.verification.callback-pending-warning", () -> "2s");
    registry.add("ledgerline.review-items.cache", () -> "0s");
  }

  @Autowired protected PaymentJobs jobs;
  @Autowired protected HttpProcessorClient processorClient;

  protected String admin;

  @BeforeEach
  protected void resetSimulators() {
    SIM_A.reset();
    SIM_B.reset();
    admin = allScopesKey();
  }

  /** Runs recovery and resolution until the payment reaches {@code status} or time runs out. */
  protected JsonNode awaitStatus(UUID paymentId, String status, java.time.Duration timeout) {
    long deadline = System.nanoTime() + timeout.toNanos();
    JsonNode current = payment(paymentId);
    while (!current.path("status").asString().equals(status)) {
      if (System.nanoTime() > deadline) {
        throw new AssertionError(
            "payment "
                + paymentId
                + " is "
                + current.path("status").asString()
                + ", not "
                + status
                + ": "
                + current);
      }
      jobs.recoverInterrupted();
      jobs.resolveDue();
      try {
        Thread.sleep(50);
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        throw new AssertionError(e);
      }
      current = payment(paymentId);
    }
    return current;
  }

  /** A ledger with a merchant, processors SIM-A (priority 0) and SIM-B (1), and a wallet. */
  public record PaymentFixture(
      LedgerFixture ledger,
      UUID merchantId,
      UUID merchantPayable,
      UUID simA,
      UUID simB,
      UUID simAReceivable,
      UUID simBReceivable,
      UUID wallet) {

    public UUID account(String code) {
      return ledger.account(code);
    }
  }

  protected PaymentFixture fixture(int feeBps, String feeFixed, String walletFunds) {
    LedgerFixture ledger = createLedger(admin, "USD");
    Response merchant =
        post(
            "/v1/ledgers/" + ledger.ledgerId() + "/merchants",
            admin,
            """
            {"code":"M1","name":"Merchant one","currency":"USD","feeBps":%d,\
            "feeFixed":{"amount":"%s","currency":"USD"}}\
            """
                .formatted(feeBps, feeFixed));
    assertThat(merchant.status()).as(merchant.text()).isEqualTo(201);
    JsonNode simA = processor(ledger.ledgerId(), "SIM-A", SIM_A, 0);
    JsonNode simB = processor(ledger.ledgerId(), "SIM-B", SIM_B, 1);
    UUID wallet = ledger.account("CUSTOMER_WALLETS");
    if (walletFunds != null) {
      Response funded =
          postTransaction(
              ledger.ledgerId(),
              admin,
              UUID.randomUUID().toString(),
              transfer(ledger.account("BANK_CASH"), wallet, walletFunds, "USD"));
      assertThat(funded.status()).as(funded.text()).isEqualTo(201);
    }
    return new PaymentFixture(
        ledger,
        UUID.fromString(merchant.json().path("id").asString()),
        UUID.fromString(merchant.json().path("payableAccountId").asString()),
        uuid(simA, "id"),
        uuid(simB, "id"),
        uuid(simA, "receivableAccountId"),
        uuid(simB, "receivableAccountId"),
        wallet);
  }

  protected JsonNode processor(UUID ledgerId, String code, Simulator simulator, int priority) {
    integration(code, simulator.url());
    Response created =
        post(
            "/v1/ledgers/" + ledgerId + "/processors",
            admin,
            """
            {"integrationCode":"%s","currency":"USD","priority":%d,"enabled":true}\
            """
                .formatted(code, priority));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    return created.json();
  }

  /**
   * Registers the processor integration {@code code} at {@code baseUrl}, or confirms it exists with
   * that URL: integrations are shared by every ledger of the database.
   */
  protected JsonNode integration(String code, String baseUrl) {
    Response created =
        post(
            "/v1/processor-integrations",
            admin,
            "{\"code\":\"%s\",\"baseUrl\":\"%s\",\"enabled\":true}".formatted(code, baseUrl));
    if (created.status() == 409) {
      Response existing = get("/v1/processor-integrations/" + code, admin);
      assertThat(existing.json().path("baseUrl").asString()).isEqualTo(baseUrl);
      return existing.json();
    }
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    return created.json();
  }

  private static UUID uuid(JsonNode node, String field) {
    return UUID.fromString(node.path(field).asString());
  }

  protected Response postWithKey(String path, String token, String key, String body) {
    Map<String, String> headers = new HashMap<>();
    if (key != null) {
      headers.put("Idempotency-Key", key);
    }
    return call(HttpMethod.POST, path, token, headers, body);
  }

  protected Response createPayment(String key, String body) {
    return postWithKey("/v1/payments", admin, key, body);
  }

  protected static String cardPayment(UUID merchantId, String amount, String token, String mode) {
    return """
    {"merchantId":"%s","amount":{"amount":"%s","currency":"USD"},"method":"CARD",\
    "cardToken":"%s","captureMode":"%s"}\
    """
        .formatted(merchantId, amount, token, mode);
  }

  protected static String walletPayment(UUID merchantId, String amount, UUID wallet, String mode) {
    return """
    {"merchantId":"%s","amount":{"amount":"%s","currency":"USD"},"method":"WALLET",\
    "walletAccountId":"%s","captureMode":"%s"}\
    """
        .formatted(merchantId, amount, wallet, mode);
  }

  protected static String amountBody(String amount) {
    return "{\"amount\":{\"amount\":\"%s\",\"currency\":\"USD\"}}".formatted(amount);
  }

  protected Response capture(UUID paymentId, String key, String amount) {
    return postWithKey("/v1/payments/" + paymentId + "/capture", admin, key, amountBody(amount));
  }

  protected Response cancel(UUID paymentId, String key) {
    return postWithKey("/v1/payments/" + paymentId + "/cancel", admin, key, null);
  }

  protected JsonNode payment(UUID paymentId) {
    Response response = get("/v1/payments/" + paymentId, admin);
    assertThat(response.status()).as(response.text()).isEqualTo(200);
    return response.json();
  }

  protected static UUID id(Response response) {
    return UUID.fromString(response.json().path("id").asString());
  }

  /** The posted balance of an account, in minor units, signed by its normal side. */
  protected long postedBalance(UUID accountId) {
    JsonNode balance = get("/v1/accounts/" + accountId + "/balance", admin).json();
    return new java.math.BigDecimal(balance.path("posted").path("amount").asString())
        .movePointRight(2)
        .longValueExact();
  }

  protected long availableBalance(UUID accountId) {
    JsonNode balance = get("/v1/accounts/" + accountId + "/balance", admin).json();
    return new java.math.BigDecimal(balance.path("available").path("amount").asString())
        .movePointRight(2)
        .longValueExact();
  }

  /** Counts rows with a single-parameter query run as the owner role. */
  protected static long count(String sql, Object parameter) {
    try (Connection connection = connectAsOwner();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      statement.setObject(1, parameter);
      try (ResultSet rs = statement.executeQuery()) {
        rs.next();
        return rs.getLong(1);
      }
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }

  protected static String refundBody(String amount, String reason) {
    return "{\"amount\":{\"amount\":\"%s\",\"currency\":\"USD\"},\"reason\":\"%s\"}"
        .formatted(amount, reason);
  }

  protected Response refund(UUID paymentId, String key, String amount) {
    return postWithKey(
        "/v1/payments/" + paymentId + "/refunds",
        admin,
        key,
        refundBody(amount, "customer request"));
  }

  protected JsonNode refundOf(UUID refundId) {
    Response response = get("/v1/refunds/" + refundId, admin);
    assertThat(response.status()).as(response.text()).isEqualTo(200);
    return response.json();
  }

  /** Runs recovery and resolution until the refund reaches {@code status} or time runs out. */
  protected JsonNode awaitRefund(UUID refundId, String status, java.time.Duration timeout) {
    long deadline = System.nanoTime() + timeout.toNanos();
    JsonNode current = refundOf(refundId);
    while (!current.path("status").asString().equals(status)) {
      if (System.nanoTime() > deadline) {
        throw new AssertionError("refund " + refundId + " is not " + status + ": " + current);
      }
      jobs.recoverInterrupted();
      jobs.resolveDue();
      try {
        Thread.sleep(50);
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        throw new AssertionError(e);
      }
      current = refundOf(refundId);
    }
    return current;
  }

  /** The number of POSTED REFUND transactions recorded by refunds of a payment. */
  protected static long refundTransactions(UUID paymentId) {
    return count(
        "SELECT count(*) FROM ledger.ledger_transactions t JOIN ledger.payment_refunds r"
            + " ON t.id = r.refund_transaction_id"
            + " WHERE r.payment_id = ? AND t.kind = 'REFUND' AND t.status = 'POSTED'",
        paymentId);
  }

  /** The number of REFUND transactions in a ledger, recorded by a refund or not. */
  protected static long ledgerRefundTransactions(UUID ledgerId) {
    return count(
        "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = ? AND kind = 'REFUND'",
        ledgerId);
  }

  /** The number of ledger transactions of {@code kind} recorded for a payment. */
  protected static long paymentTransactions(UUID paymentId, String kind) {
    return count(
        "SELECT count(*) FROM ledger.ledger_transactions t JOIN ledger.payment_intents p"
            + " ON t.id IN (p.capture_transaction_id, p.fee_transaction_id)"
            + " WHERE p.id = ? AND t.kind = '"
            + kind
            + "'",
        paymentId);
  }
}
