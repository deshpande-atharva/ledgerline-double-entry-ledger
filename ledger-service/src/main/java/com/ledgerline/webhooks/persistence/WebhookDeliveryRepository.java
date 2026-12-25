package com.ledgerline.webhooks.persistence;

import com.ledgerline.webhooks.domain.DeliveryAttempt;
import com.ledgerline.webhooks.domain.DeliveryCursor;
import com.ledgerline.webhooks.domain.DeliveryStatus;
import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.UnrecordedDelivery;
import com.ledgerline.webhooks.domain.WebhookDelivery;
import com.ledgerline.webhooks.domain.WebhookEventType;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.Arrays;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.stream.Collectors;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Webhook deliveries and their attempts. Times come from the database clock. */
@Repository
public class WebhookDeliveryRepository {

  private static final String COLUMNS =
      "d.id, d.endpoint_id, d.event_id, d.event_type, d.payload, d.status, d.attempt_count,"
          + " d.cycle_attempts, d.redeliveries, d.max_attempts, d.next_attempt_at, d.lease_id, d.lease_until,"
          + " d.last_http_status, d.last_error_class, d.created_at, d.completed_at";

  /** Error class of a delivery failed at claim time because its last attempt went unrecorded. */
  public static final String ATTEMPTS_EXHAUSTED_UNRECORDED = "ATTEMPTS_EXHAUSTED_UNRECORDED";

  private static final String ATTEMPT_COLUMNS =
      "id, delivery_id, attempt_no, lease_id, signed_with, started_at, finished_at, http_status,"
          + " latency_ms, error_class, response_excerpt";

  /** A delivery claimed for one attempt, and whether its previous lease had expired. */
  public record Claimed(WebhookDelivery delivery, boolean leaseExpired) {}

  /** The status and amount of deliveries due now, for metrics. */
  public record Backlog(long due, Optional<Duration> oldestDueAge) {}

  private final JdbcClient jdbc;

  WebhookDeliveryRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** A delivery failed at claim time, without a request, because its cycle had no attempt left. */
  public record Exhausted(UUID id, UUID endpointId, int attemptCount) {}

  /**
   * Creates a PENDING delivery due now with an attempt cycle of at most {@code maxAttempts}, unless
   * the endpoint already has one for the event.
   */
  public boolean insertIfAbsent(
      UUID id,
      UUID endpointId,
      UUID eventId,
      WebhookEventType type,
      String payload,
      int maxAttempts) {
    return jdbc.sql(
                "INSERT INTO ledger.webhook_deliveries (id, endpoint_id, event_id, event_type,"
                    + " payload, status, next_attempt_at, max_attempts)"
                    + " VALUES (:id, :endpointId, :eventId, :type, :payload, 'PENDING', now(),"
                    + " :maxAttempts)"
                    + " ON CONFLICT (endpoint_id, event_id) DO NOTHING")
            .param("maxAttempts", maxAttempts)
            .param("id", id)
            .param("endpointId", endpointId)
            .param("eventId", eventId)
            .param("type", type.wireName())
            .param("payload", payload)
            .update()
        == 1;
  }

  /**
   * Claims up to {@code limit} deliveries of enabled endpoints for an attempt: PENDING ones that
   * are due, and DELIVERING ones whose lease has expired. Rows locked by another worker are
   * skipped, and so are deliveries whose cycle has no attempt left. Each claimed delivery gets a
   * new lease and its attempt counters advance.
   */
  public List<Claimed> claim(int limit, Duration lease) {
    return jdbc.sql(
            "WITH due AS ("
                + " SELECT d.id, d.status AS previous FROM ledger.webhook_deliveries d"
                + " JOIN ledger.webhook_endpoints e ON e.id = d.endpoint_id"
                + " WHERE e.status = 'ENABLED' AND d.cycle_attempts < d.max_attempts"
                + "   AND ((d.status = 'PENDING' AND d.next_attempt_at <= now())"
                + "     OR (d.status = 'DELIVERING' AND d.lease_until < now()))"
                + " ORDER BY coalesce(d.next_attempt_at, d.lease_until), d.id"
                + " LIMIT :limit FOR UPDATE OF d SKIP LOCKED)"
                + " UPDATE ledger.webhook_deliveries d SET status = 'DELIVERING',"
                + " attempt_count = d.attempt_count + 1, cycle_attempts = d.cycle_attempts + 1,"
                + " next_attempt_at = NULL, lease_id = gen_random_uuid(),"
                + " lease_until = now() + make_interval(secs => :leaseSeconds)"
                + " FROM due WHERE d.id = due.id RETURNING "
                + COLUMNS
                + ", due.previous")
        .param("limit", limit)
        .param("leaseSeconds", lease.toMillis() / 1000.0)
        .query((rs, n) ->
            new Claimed(
                delivery(rs, n), DeliveryStatus.DELIVERING.name().equals(rs.getString("previous"))))
        .list();
  }

  /**
   * Fails up to {@code limit} DELIVERING deliveries whose lease expired after the last attempt of
   * their cycle: that attempt was sent but its outcome was never recorded, and no attempt is left.
   * No request is made for them. Rows locked by another worker are skipped.
   */
  public List<Exhausted> failExhausted(int limit) {
    return jdbc.sql(
            "WITH exhausted AS ("
                + " SELECT d.id FROM ledger.webhook_deliveries d"
                + " WHERE d.status = 'DELIVERING' AND d.lease_until < now()"
                + "   AND d.cycle_attempts >= d.max_attempts"
                + " ORDER BY d.lease_until, d.id LIMIT :limit FOR UPDATE OF d SKIP LOCKED)"
                + " UPDATE ledger.webhook_deliveries d SET status = 'FAILED', lease_id = NULL,"
                + " lease_until = NULL, completed_at = now(), last_http_status = NULL,"
                + " last_error_class = :errorClass"
                + " FROM exhausted WHERE d.id = exhausted.id"
                + " RETURNING d.id, d.endpoint_id, d.attempt_count")
        .param("limit", limit)
        .param("errorClass", ATTEMPTS_EXHAUSTED_UNRECORDED)
        .query((rs, n) ->
            new Exhausted(
                rs.getObject("id", UUID.class),
                rs.getObject("endpoint_id", UUID.class),
                rs.getInt("attempt_count")))
        .list();
  }

  /** The number of deliveries failed with an unrecorded last attempt and not redelivered. */
  public long countUnrecorded() {
    return jdbc.sql(
            "SELECT count(*) FROM ledger.webhook_deliveries"
                + " WHERE status = 'FAILED' AND last_error_class = :errorClass")
        .param("errorClass", ATTEMPTS_EXHAUSTED_UNRECORDED)
        .query(Long.class)
        .single();
  }

  /** The ledger's deliveries failed with an unrecorded last attempt and not redelivered. */
  public List<UnrecordedDelivery> unrecorded(UUID ledgerId, int limit) {
    return jdbc.sql(
            "SELECT d.id, d.endpoint_id, d.completed_at FROM ledger.webhook_deliveries d"
                + " JOIN ledger.webhook_endpoints e ON e.id = d.endpoint_id"
                + " WHERE e.ledger_id = :ledgerId AND d.status = 'FAILED'"
                + "   AND d.last_error_class = :errorClass"
                + " ORDER BY d.completed_at, d.id LIMIT :limit")
        .param("ledgerId", ledgerId)
        .param("errorClass", ATTEMPTS_EXHAUSTED_UNRECORDED)
        .param("limit", limit)
        .query((rs, n) ->
            new UnrecordedDelivery(
                rs.getObject("id", UUID.class),
                rs.getObject("endpoint_id", UUID.class),
                rs.getObject("completed_at", OffsetDateTime.class).toInstant()))
        .list();
  }

  public void insertAttempt(UUID id, WebhookDelivery claimed, List<UUID> signedWith) {
    jdbc.sql(
            "INSERT INTO ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id,"
                + " signed_with) VALUES (:id, :deliveryId, :attemptNo, :leaseId,"
                + " CAST(string_to_array(:signedWith, ',') AS uuid[]))")
        .param("id", id)
        .param("deliveryId", claimed.id())
        .param("attemptNo", claimed.attemptCount())
        .param("leaseId", claimed.leaseId().orElseThrow())
        .param(
            "signedWith", signedWith.stream().map(UUID::toString).collect(Collectors.joining(",")))
        .update();
  }

  public void finishAttempt(UUID attemptId, SendResult result) {
    jdbc.sql(
            "UPDATE ledger.webhook_delivery_attempts SET finished_at = now(),"
                + " http_status = :status, latency_ms = :latency, error_class = :errorClass,"
                + " response_excerpt = :excerpt WHERE id = :id")
        .param("id", attemptId)
        .param("status", result.httpStatus().orElse(null))
        .param("latency", (int) Math.min(Integer.MAX_VALUE, Math.max(0, result.latencyMs())))
        .param("errorClass", result.errorClass().orElse(null))
        .param("excerpt", result.excerpt().orElse(null))
        .update();
  }

  /** The delivery with its row locked until the transaction ends. */
  public Optional<WebhookDelivery> lock(UUID id) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.webhook_deliveries d WHERE d.id = :id FOR UPDATE")
        .param("id", id)
        .query(WebhookDeliveryRepository::delivery)
        .optional();
  }

  public Optional<WebhookDelivery> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.webhook_deliveries d WHERE d.id = :id")
        .param("id", id)
        .query(WebhookDeliveryRepository::delivery)
        .optional();
  }

  /**
   * Records the outcome of an attempt made under {@code leaseId}: the delivery succeeds, fails, is
   * canceled, or waits {@code retryAfter} for its next attempt.
   */
  public void complete(
      UUID id,
      DeliveryStatus status,
      Optional<Duration> retryAfter,
      Optional<Integer> httpStatus,
      Optional<String> errorClass) {
    jdbc.sql(
            "UPDATE ledger.webhook_deliveries SET status = :status, lease_id = NULL,"
                + " lease_until = NULL,"
                + " next_attempt_at = CASE WHEN :status = 'PENDING'"
                + "   THEN now() + make_interval(secs => :retrySeconds) END,"
                + " completed_at = CASE WHEN :status = 'PENDING' THEN NULL ELSE now() END,"
                + " last_http_status = :httpStatus, last_error_class = :errorClass"
                + " WHERE id = :id")
        .param("id", id)
        .param("status", status.name())
        .param("retrySeconds", retryAfter.map(d -> d.toMillis() / 1000.0).orElse(0.0))
        .param("httpStatus", httpStatus.orElse(null))
        .param("errorClass", errorClass.orElse(null))
        .update();
  }

  /** Cancels the endpoint's PENDING deliveries; returns how many. */
  public int cancelPending(UUID endpointId) {
    return jdbc.sql(
            "UPDATE ledger.webhook_deliveries SET status = 'CANCELED', next_attempt_at = NULL,"
                + " completed_at = now() WHERE endpoint_id = :endpointId AND status = 'PENDING'")
        .param("endpointId", endpointId)
        .update();
  }

  /**
   * Cancels deliveries of disabled endpoints whose attempt was abandoned (the worker stopped before
   * recording it and the lease expired); returns how many.
   */
  public int cancelAbandoned() {
    return jdbc.sql(
            "UPDATE ledger.webhook_deliveries d SET status = 'CANCELED', lease_id = NULL,"
                + " lease_until = NULL, completed_at = now()"
                + " FROM ledger.webhook_endpoints e WHERE e.id = d.endpoint_id"
                + " AND e.status = 'DISABLED' AND d.status = 'DELIVERING' AND d.lease_until < now()")
        .update();
  }

  /**
   * Restarts a FAILED or CANCELED delivery with a new attempt cycle of at most {@code maxAttempts};
   * false if it was neither.
   */
  public boolean redeliver(UUID id, int maxAttempts) {
    return jdbc.sql(
                "UPDATE ledger.webhook_deliveries SET status = 'PENDING', cycle_attempts = 0,"
                    + " max_attempts = :maxAttempts, redeliveries = redeliveries + 1,"
                    + " next_attempt_at = now(), completed_at = NULL"
                    + " WHERE id = :id AND status IN ('FAILED', 'CANCELED')")
            .param("id", id)
            .param("maxAttempts", maxAttempts)
            .update()
        == 1;
  }

  public List<DeliveryAttempt> attempts(UUID deliveryId) {
    return jdbc.sql(
            "SELECT "
                + ATTEMPT_COLUMNS
                + " FROM ledger.webhook_delivery_attempts WHERE delivery_id = :id"
                + " ORDER BY attempt_no")
        .param("id", deliveryId)
        .query(WebhookDeliveryRepository::attempt)
        .list();
  }

  /** The statuses of the endpoint's {@code n} most recently completed deliveries, newest first. */
  public List<DeliveryStatus> recentCompleted(UUID endpointId, int n) {
    return jdbc.sql(
            "SELECT status FROM ledger.webhook_deliveries WHERE endpoint_id = :endpointId"
                + " AND completed_at IS NOT NULL AND status IN ('SUCCEEDED', 'FAILED')"
                + " ORDER BY completed_at DESC, id DESC LIMIT :n")
        .param("endpointId", endpointId)
        .param("n", n)
        .query((rs, i) -> DeliveryStatus.valueOf(rs.getString("status")))
        .list();
  }

  /** Whether the endpoint has a delivery that succeeded within the last {@code period}. */
  public boolean succeededWithin(UUID endpointId, Duration period) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.webhook_deliveries WHERE endpoint_id = :endpointId"
                + " AND status = 'SUCCEEDED'"
                + " AND completed_at > now() - make_interval(secs => :seconds))")
        .param("endpointId", endpointId)
        .param("seconds", period.toMillis() / 1000.0)
        .query(Boolean.class)
        .single();
  }

  public Backlog backlog() {
    return jdbc.sql(
            "SELECT count(*) AS due, extract(epoch FROM now() - min(next_attempt_at)) AS age"
                + " FROM ledger.webhook_deliveries d JOIN ledger.webhook_endpoints e"
                + " ON e.id = d.endpoint_id WHERE e.status = 'ENABLED' AND d.status = 'PENDING'"
                + " AND d.next_attempt_at <= now()")
        .query((rs, n) -> {
          double age = rs.getDouble("age");
          Optional<Duration> oldest =
              rs.wasNull()
                  ? Optional.empty()
                  : Optional.of(Duration.ofMillis(Math.round(age * 1000)));
          return new Backlog(rs.getLong("due"), oldest);
        })
        .single();
  }

  /** A page of the merchant's deliveries, newest first, optionally filtered. */
  public List<WebhookDelivery> page(
      UUID merchantId,
      Optional<DeliveryStatus> status,
      Optional<WebhookEventType> type,
      Optional<DeliveryCursor> after,
      int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.webhook_deliveries d"
                + " JOIN ledger.webhook_endpoints e ON e.id = d.endpoint_id"
                + " WHERE e.merchant_id = :merchantId"
                + " AND (CAST(:status AS text) IS NULL OR d.status = :status)"
                + " AND (CAST(:type AS text) IS NULL OR d.event_type = :type)"
                + " AND (CAST(:afterAt AS timestamptz) IS NULL"
                + "   OR (d.created_at, d.id) < (CAST(:afterAt AS timestamptz), CAST(:afterId AS uuid)))"
                + " ORDER BY d.created_at DESC, d.id DESC LIMIT :limit")
        .param("merchantId", merchantId)
        .param("status", status.map(Enum::name).orElse(null))
        .param("type", type.map(WebhookEventType::wireName).orElse(null))
        .param(
            "afterAt",
            after.map(c -> OffsetDateTime.ofInstant(c.createdAt(), ZoneOffset.UTC)).orElse(null))
        .param("afterId", after.map(DeliveryCursor::id).orElse(null))
        .param("limit", limit)
        .query(WebhookDeliveryRepository::delivery)
        .list();
  }

  static WebhookDelivery delivery(ResultSet rs, int row) throws SQLException {
    String type = rs.getString("event_type");
    return new WebhookDelivery(
        rs.getObject("id", UUID.class),
        rs.getObject("endpoint_id", UUID.class),
        rs.getObject("event_id", UUID.class),
        WebhookEventType.fromWireName(type)
            .orElseThrow(() -> new IllegalStateException("unknown event type " + type)),
        rs.getString("payload"),
        DeliveryStatus.valueOf(rs.getString("status")),
        rs.getInt("attempt_count"),
        rs.getInt("cycle_attempts"),
        rs.getInt("redeliveries"),
        rs.getInt("max_attempts"),
        instant(rs, "next_attempt_at"),
        Optional.ofNullable(rs.getObject("lease_id", UUID.class)),
        instant(rs, "lease_until"),
        Optional.ofNullable((Integer) rs.getObject("last_http_status")),
        Optional.ofNullable(rs.getString("last_error_class")),
        rs.getObject("created_at", OffsetDateTime.class).toInstant(),
        instant(rs, "completed_at"));
  }

  static DeliveryAttempt attempt(ResultSet rs, int row) throws SQLException {
    UUID[] signed = (UUID[]) rs.getArray("signed_with").getArray();
    return new DeliveryAttempt(
        rs.getObject("id", UUID.class),
        rs.getObject("delivery_id", UUID.class),
        rs.getInt("attempt_no"),
        rs.getObject("lease_id", UUID.class),
        Arrays.asList(signed),
        rs.getObject("started_at", OffsetDateTime.class).toInstant(),
        instant(rs, "finished_at"),
        Optional.ofNullable((Integer) rs.getObject("http_status")),
        Optional.ofNullable((Integer) rs.getObject("latency_ms")),
        Optional.ofNullable(rs.getString("error_class")),
        Optional.ofNullable(rs.getString("response_excerpt")));
  }

  private static Optional<Instant> instant(ResultSet rs, String column) throws SQLException {
    return Optional.ofNullable(rs.getObject(column, OffsetDateTime.class))
        .map(OffsetDateTime::toInstant);
  }
}
