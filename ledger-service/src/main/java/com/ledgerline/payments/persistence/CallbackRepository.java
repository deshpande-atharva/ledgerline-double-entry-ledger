package com.ledgerline.payments.persistence;

import com.ledgerline.payments.domain.AttemptId;
import com.ledgerline.payments.domain.CallbackStatus;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.ProcessorId;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** The durable inbox of signed processor callbacks. */
@Repository
public class CallbackRepository {

  /** A received callback still to be processed. */
  public record Received(
      UUID id,
      String processorCode,
      String eventId,
      String rawBody,
      CallbackStatus status,
      int processingAttempts,
      Instant receivedAt) {}

  private static final String COLUMNS =
      "id, processor_code, processor_event_id, raw_body, status, processing_attempts, received_at";

  private final JdbcClient jdbc;

  CallbackRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * Stores the first delivery of an event as PENDING. Returns false, storing nothing, if the event
   * already has an effective row; a concurrent first delivery waits on the unique index until the
   * other commits or rolls back.
   */
  public boolean insertPending(UUID id, String processorCode, String eventId, String rawBody) {
    return jdbc.sql(
                "INSERT INTO ledger.processor_callbacks (id, processor_code, integration_id,"
                    + " processor_event_id, signature_verified, raw_body, status)"
                    + " VALUES (:id, :code, (SELECT id FROM ledger.processor_integrations"
                    + " WHERE code = :code), :event, true, :body, 'PENDING')"
                    + " ON CONFLICT (processor_code, processor_event_id)"
                    + " WHERE status <> 'DUPLICATE' DO NOTHING")
            .param("id", id)
            .param("code", processorCode)
            .param("event", eventId)
            .param("body", rawBody)
            .update()
        == 1;
  }

  /** Stores a repeated delivery of an event already received, settled as DUPLICATE. */
  public void insertDuplicate(UUID id, String processorCode, String eventId, String rawBody) {
    jdbc.sql(
            "INSERT INTO ledger.processor_callbacks (id, processor_code, integration_id,"
                + " processor_event_id, signature_verified, raw_body, status, processed_at, note)"
                + " VALUES (:id, :code, (SELECT id FROM ledger.processor_integrations"
                + " WHERE code = :code), :event, true, :body, 'DUPLICATE', now(),"
                + " 'repeated delivery of an event already received')")
        .param("id", id)
        .param("code", processorCode)
        .param("event", eventId)
        .param("body", rawBody)
        .update();
  }

  public Optional<Received> lock(UUID id) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.processor_callbacks WHERE id = :id FOR UPDATE")
        .param("id", id)
        .query(CallbackRepository::map)
        .optional();
  }

  /**
   * Locks up to {@code limit} callbacks due for another processing attempt: PENDING ones whose
   * processing failed, and UNMATCHED ones still within their retry window. Rows locked by another
   * processor of the inbox are skipped.
   */
  public List<Received> lockDue(Instant now, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.processor_callbacks"
                + " WHERE status IN ('PENDING', 'UNMATCHED') AND next_retry_at <= :now"
                + " ORDER BY next_retry_at LIMIT :limit FOR UPDATE SKIP LOCKED")
        .param("now", sql(now))
        .param("limit", limit)
        .query(CallbackRepository::map)
        .list();
  }

  /** Records a failed processing attempt; the callback stays as it was and is retried later. */
  public void retryLater(UUID id, Instant retryAt, String note) {
    jdbc.sql(
            "UPDATE ledger.processor_callbacks SET processing_attempts = processing_attempts + 1,"
                + " next_retry_at = :retryAt, note = :note WHERE id = :id")
        .param("retryAt", sql(retryAt))
        .param("note", note)
        .param("id", id)
        .update();
  }

  /** Records that the callback names no attempt yet; {@code retryAt} null ends the retries. */
  public void unmatched(UUID id, Instant retryAt, String note) {
    jdbc.sql(
            "UPDATE ledger.processor_callbacks SET status = 'UNMATCHED',"
                + " processing_attempts = processing_attempts + 1, next_retry_at = :retryAt,"
                + " processed_at = coalesce(processed_at, now()), note = :note WHERE id = :id")
        .param("retryAt", retryAt == null ? null : sql(retryAt))
        .param("note", note)
        .param("id", id)
        .update();
  }

  /** Settles the callback as APPLIED, NO_OP or CONFLICT against the attempt it names. */
  public void settle(
      UUID id,
      CallbackStatus status,
      ProcessorId processor,
      PaymentId payment,
      AttemptId attempt,
      String note) {
    jdbc.sql(
            "UPDATE ledger.processor_callbacks SET status = :status, processor_id = :processor,"
                + " payment_id = :payment, attempt_id = :attempt,"
                + " processing_attempts = processing_attempts + 1, next_retry_at = NULL,"
                + " processed_at = now(), note = :note WHERE id = :id")
        .param("status", status.name())
        .param("processor", processor.value())
        .param("payment", payment.value())
        .param("attempt", attempt.value())
        .param("note", note)
        .param("id", id)
        .update();
  }

  /** The number of callbacks per status, for metrics and review. */
  public long count(CallbackStatus status) {
    return jdbc.sql("SELECT count(*) FROM ledger.processor_callbacks WHERE status = :status")
        .param("status", status.name())
        .query(Long.class)
        .single();
  }

  private static Received map(java.sql.ResultSet rs, int row) throws java.sql.SQLException {
    return new Received(
        rs.getObject("id", UUID.class),
        rs.getString("processor_code"),
        rs.getString("processor_event_id"),
        rs.getString("raw_body"),
        CallbackStatus.valueOf(rs.getString("status")),
        rs.getInt("processing_attempts"),
        rs.getObject("received_at", OffsetDateTime.class).toInstant());
  }

  private static OffsetDateTime sql(Instant instant) {
    return instant.atOffset(ZoneOffset.UTC);
  }
}
