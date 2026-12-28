package com.ledgerline.payments;

import com.ledgerline.payments.application.CallbackSignature;
import io.ledgerline.simulator.CallbackSender;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.function.Predicate;
import org.springframework.http.HttpMethod;

/** Helpers for tests of processor callbacks: simulator callback setup and inbox queries. */
abstract class CallbacksApiTest extends PaymentsApiTest {

  /** Points SIM-A's callbacks at this service, delivered {@code delayMillis} after processing. */
  protected void enableCallbacks(long delayMillis) {
    SIM_A
        .callbacks()
        .configure(
            new CallbackSender.Settings(
                true,
                "http://localhost:" + port + "/v1/processor-callbacks/SIM-A",
                SIM_A_CALLBACK_SECRET,
                delayMillis));
  }

  /**
   * Posts a signed callback. The timestamp header carries whole epoch seconds, so {@code signedAt}
   * is rounded from its millisecond value to the nearest second rather than truncated: the header
   * lies within half a second of the requested instant in either direction.
   */
  protected Response postCallback(String code, String secret, Instant signedAt, String body) {
    String timestamp = Long.toString(Math.floorDiv(signedAt.toEpochMilli() + 500, 1000));
    return call(
        HttpMethod.POST,
        "/v1/processor-callbacks/" + code,
        null,
        Map.of(
            "Processor-Timestamp",
            timestamp,
            "Processor-Signature",
            CallbackSignature.sign(secret, timestamp, body)),
        body);
  }

  protected static String callbackBody(
      String eventId, String operation, String key, String outcome) {
    return """
    {"eventId":"%s","operation":"%s","idempotencyKey":"%s","outcome":"%s",\
    "occurredAt":"%s"}\
    """
        .formatted(eventId, operation, key, outcome, Instant.now());
  }

  /** One inbox row: status, processing attempts and whether a retry is scheduled. */
  protected record InboxRow(String eventId, String status, int attempts, boolean retryScheduled) {}

  protected static List<InboxRow> inbox(String where, Object parameter) {
    try (Connection connection = connectAsOwner();
        PreparedStatement statement =
            connection.prepareStatement(
                "SELECT processor_event_id, status, processing_attempts,"
                    + " next_retry_at IS NOT NULL AS retry FROM ledger.processor_callbacks"
                    + " WHERE "
                    + where
                    + " ORDER BY received_at, id")) {
      statement.setObject(1, parameter);
      List<InboxRow> rows = new ArrayList<>();
      try (ResultSet rs = statement.executeQuery()) {
        while (rs.next()) {
          rows.add(new InboxRow(rs.getString(1), rs.getString(2), rs.getInt(3), rs.getBoolean(4)));
        }
      }
      return rows;
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }

  protected static List<InboxRow> inboxOf(UUID paymentId) {
    return inbox("payment_id = ?", paymentId);
  }

  protected static List<InboxRow> inboxEvent(String eventId) {
    return inbox("processor_event_id = ?", eventId);
  }

  /** Waits until the inbox rows selected satisfy {@code done}, and returns them. */
  protected static List<InboxRow> awaitInbox(
      String where, Object parameter, Predicate<List<InboxRow>> done, Duration timeout) {
    long deadline = System.nanoTime() + timeout.toNanos();
    List<InboxRow> rows = inbox(where, parameter);
    while (!done.test(rows)) {
      if (System.nanoTime() > deadline) {
        throw new AssertionError("inbox rows where " + where + " " + parameter + ": " + rows);
      }
      sleep(50);
      rows = inbox(where, parameter);
    }
    return rows;
  }

  /** Polls the payment, without running any job, until it reaches {@code status}. */
  protected tools.jackson.databind.JsonNode awaitStatusWithoutJobs(
      UUID paymentId, String status, Duration timeout) {
    long deadline = System.nanoTime() + timeout.toNanos();
    tools.jackson.databind.JsonNode current = payment(paymentId);
    while (!current.path("status").asString().equals(status)) {
      if (System.nanoTime() > deadline) {
        throw new AssertionError("payment " + paymentId + " is not " + status + ": " + current);
      }
      sleep(50);
      current = payment(paymentId);
    }
    return current;
  }

  protected static void sleep(long millis) {
    try {
      Thread.sleep(millis);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new AssertionError(e);
    }
  }
}
