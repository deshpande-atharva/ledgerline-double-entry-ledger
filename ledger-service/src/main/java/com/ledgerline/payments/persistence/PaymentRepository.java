package com.ledgerline.payments.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.payments.domain.Attempt;
import com.ledgerline.payments.domain.AttemptId;
import com.ledgerline.payments.domain.AttemptKind;
import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.CaptureMode;
import com.ledgerline.payments.domain.FenceState;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.PaymentEvent;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.PaymentMethod;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.ProcessorId;
import com.ledgerline.payments.domain.ProcessorResult;
import com.ledgerline.payments.domain.RefundId;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.function.Function;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Payment intents, their attempts and their event timeline. */
@Repository
public class PaymentRepository {

  private static final String PAYMENT_COLUMNS =
      "id, ledger_id, merchant_id, method, amount_minor, currency, capture_mode, card_token,"
          + " wallet_account_id, hold_id, processor_id, processor_reference, status, failure_code,"
          + " fee_bps, fee_fixed_minor, captured_amount_minor, fee_minor, fee_account_id,"
          + " capture_transaction_id, fee_transaction_id, description, external_reference,"
          + " next_resolution_at, fence_state, authorization_expires_at, created_by_api_key_id,"
          + " created_at, updated_at, version";

  private static final String ATTEMPT_COLUMNS =
      "id, payment_id, processor_id, operation, request_kind, processor_idempotency_key,"
          + " attempt_no, amount_minor, sent_at, completed_at, outcome, http_status, error_class,"
          + " latency_ms, refund_id";

  private final JdbcClient jdbc;

  PaymentRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Inserts a new payment in status CREATED. */
  public void insert(Payment p) {
    jdbc.sql(
            "INSERT INTO ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor,"
                + " currency, capture_mode, card_token, wallet_account_id, status, fee_bps,"
                + " fee_fixed_minor, description, external_reference, created_by_api_key_id)"
                + " VALUES (:id, :ledgerId, :merchantId, :method, :amount, :currency, :captureMode,"
                + " :cardToken, :walletAccountId, 'CREATED', :feeBps, :feeFixed, :description,"
                + " :externalReference, :createdBy)")
        .param("id", p.id().value())
        .param("ledgerId", p.ledgerId().value())
        .param("merchantId", p.merchantId().value())
        .param("method", p.method().name())
        .param("amount", p.amountMinor())
        .param("currency", p.currency().value())
        .param("captureMode", p.captureMode().name())
        .param("cardToken", p.cardToken().orElse(null))
        .param("walletAccountId", p.walletAccountId().map(AccountId::value).orElse(null))
        .param("feeBps", p.feeBps())
        .param("feeFixed", p.feeFixedMinor())
        .param("description", p.description().orElse(null))
        .param("externalReference", p.externalReference().orElse(null))
        .param("createdBy", p.createdBy().value())
        .update();
  }

  public Optional<Payment> find(PaymentId id) {
    return jdbc.sql("SELECT " + PAYMENT_COLUMNS + " FROM ledger.payment_intents WHERE id = :id")
        .param("id", id.value())
        .query(PaymentRepository::mapPayment)
        .optional();
  }

  public Optional<Payment> lockForUpdate(PaymentId id) {
    return jdbc.sql(
            "SELECT " + PAYMENT_COLUMNS + " FROM ledger.payment_intents WHERE id = :id FOR UPDATE")
        .param("id", id.value())
        .query(PaymentRepository::mapPayment)
        .optional();
  }

  /**
   * Writes the mutable columns of {@code p}, which must be the locked row's current version; the
   * version is incremented.
   */
  public Payment update(Payment p) {
    int updated =
        jdbc.sql(
                "UPDATE ledger.payment_intents SET status = :status, failure_code = :failureCode,"
                    + " processor_id = :processorId, processor_reference = :processorReference,"
                    + " hold_id = :holdId, captured_amount_minor = :captured, fee_minor = :fee,"
                    + " fee_account_id = :feeAccountId,"
                    + " capture_transaction_id = :captureTransactionId,"
                    + " fee_transaction_id = :feeTransactionId,"
                    + " next_resolution_at = :nextResolutionAt, fence_state = :fenceState,"
                    + " authorization_expires_at = :authorizationExpiresAt,"
                    + " updated_at = now(),"
                    + " version = version + 1"
                    + " WHERE id = :id AND version = :version")
            .param("status", p.status().name())
            .param("failureCode", p.failureCode().orElse(null))
            .param("processorId", p.processorId().map(ProcessorId::value).orElse(null))
            .param("processorReference", p.processorReference().orElse(null))
            .param("holdId", p.holdId().map(HoldId::value).orElse(null))
            .param("captured", p.capturedAmountMinor().orElse(null))
            .param("fee", p.feeMinor().orElse(null))
            .param("feeAccountId", p.feeAccountId().map(AccountId::value).orElse(null))
            .param(
                "captureTransactionId",
                p.captureTransactionId().map(TransactionId::value).orElse(null))
            .param("feeTransactionId", p.feeTransactionId().map(TransactionId::value).orElse(null))
            .param(
                "nextResolutionAt", p.nextResolutionAt().map(PaymentRepository::sql).orElse(null))
            .param("fenceState", p.fenceState().map(FenceState::name).orElse(null))
            .param(
                "authorizationExpiresAt",
                p.authorizationExpiresAt().map(PaymentRepository::sql).orElse(null))
            .param("id", p.id().value())
            .param("version", p.version())
            .update();
    if (updated != 1) {
      throw new IllegalStateException(
          "Payment " + p.id() + " is not at version " + p.version() + " or does not exist");
    }
    return find(p.id()).orElseThrow();
  }

  public void insertAttempt(Attempt a) {
    jdbc.sql(
            "INSERT INTO ledger.payment_attempts (id, payment_id, processor_id, operation,"
                + " request_kind, processor_idempotency_key, attempt_no, amount_minor, sent_at,"
                + " completed_at, outcome, http_status, error_class, latency_ms, refund_id)"
                + " VALUES (:id, :paymentId, :processorId, :operation, :kind, :key, :attemptNo,"
                + " :amount, :sentAt, :completedAt, :outcome, :httpStatus, :errorClass, :latency,"
                + " :refundId)")
        .param("id", a.id().value())
        .param("paymentId", a.paymentId().value())
        .param("processorId", a.processorId().value())
        .param("operation", a.operation().name())
        .param("kind", a.kind().name())
        .param("key", a.processorKey())
        .param("attemptNo", a.attemptNo())
        .param("amount", a.amountMinor().orElse(null))
        .param("sentAt", sql(a.sentAt()))
        .param("completedAt", a.completedAt().map(PaymentRepository::sql).orElse(null))
        .param("outcome", a.outcome().name())
        .param("httpStatus", a.httpStatus().orElse(null))
        .param("errorClass", a.errorClass().orElse(null))
        .param("latency", a.latencyMillis().orElse(null))
        .param("refundId", a.refundId().map(RefundId::value).orElse(null))
        .update();
  }

  /** Completes a PENDING attempt; returns false if it was already completed. */
  public boolean completeAttempt(AttemptId id, ProcessorResult result, Instant completedAt) {
    return jdbc.sql(
                "UPDATE ledger.payment_attempts SET outcome = :outcome, completed_at = :completedAt,"
                    + " http_status = :httpStatus, error_class = :errorClass, latency_ms = :latency"
                    + " WHERE id = :id AND outcome = 'PENDING'")
            .param("outcome", result.outcome().name())
            .param("completedAt", sql(completedAt))
            .param("httpStatus", result.httpStatus().orElse(null))
            .param("errorClass", result.errorClass().orElse(null))
            .param("latency", result.latencyMillis())
            .param("id", id.value())
            .update()
        == 1;
  }

  public Optional<Attempt> findAttempt(AttemptId id) {
    return jdbc.sql("SELECT " + ATTEMPT_COLUMNS + " FROM ledger.payment_attempts WHERE id = :id")
        .param("id", id.value())
        .query(PaymentRepository::mapAttempt)
        .optional();
  }

  /**
   * The first request of {@code operation} sent under {@code key} to a processor with code {@code
   * processorCode}; keys embed the payment id, so at most one payment matches.
   */
  public Optional<Attempt> findSent(String processorCode, String key, PaymentOperation operation) {
    return jdbc.sql(
            "SELECT "
                + ATTEMPT_COLUMNS
                + " FROM ledger.payment_attempts WHERE id = (SELECT a.id"
                + "   FROM ledger.payment_attempts a"
                + "   JOIN ledger.processors p ON p.id = a.processor_id"
                + "   JOIN ledger.processor_integrations i ON i.id = p.integration_id"
                + "   WHERE a.processor_idempotency_key = :key AND a.operation = :operation"
                + "   AND a.request_kind = 'SEND' AND i.code = :code"
                + "   ORDER BY a.attempt_no LIMIT 1)")
        .param("key", key)
        .param("operation", operation.name())
        .param("code", processorCode)
        .query(PaymentRepository::mapAttempt)
        .optional();
  }

  public List<Attempt> attempts(PaymentId paymentId) {
    return jdbc.sql(
            "SELECT "
                + ATTEMPT_COLUMNS
                + " FROM ledger.payment_attempts WHERE payment_id = :id ORDER BY attempt_no")
        .param("id", paymentId.value())
        .query(PaymentRepository::mapAttempt)
        .list();
  }

  public int nextAttemptNo(PaymentId paymentId) {
    return jdbc.sql(
            "SELECT coalesce(max(attempt_no), 0) + 1 FROM ledger.payment_attempts"
                + " WHERE payment_id = :id")
        .param("id", paymentId.value())
        .query(Integer.class)
        .single();
  }

  public record RecordedEvent(UUID id, int seq, Instant recordedAt) {}

  /** Appends the next event of a payment's timeline; call with the payment row locked. */
  public RecordedEvent appendEvent(
      Payment payment,
      PaymentStatus from,
      PaymentStatus to,
      String cause,
      AttemptId attempt,
      PrincipalId principal) {
    UUID id = UUID.randomUUID();
    return jdbc.sql(
            "INSERT INTO ledger.payment_events (id, payment_id, ledger_id, seq, from_status,"
                + " to_status, cause, attempt_id, principal_api_key_id)"
                + " SELECT :id, :paymentId, :ledgerId, coalesce(max(seq), 0) + 1, :from, :to, :cause,"
                + " :attemptId, :principal FROM ledger.payment_events WHERE payment_id = :paymentId"
                + " RETURNING seq, recorded_at")
        .param("id", id)
        .param("paymentId", payment.id().value())
        .param("ledgerId", payment.ledgerId().value())
        .param("from", from == null ? null : from.name())
        .param("to", to.name())
        .param("cause", cause)
        .param("attemptId", attempt == null ? null : attempt.value())
        .param("principal", principal.value())
        .query((rs, n) -> new RecordedEvent(id, rs.getInt("seq"), instant(rs, "recorded_at")))
        .single();
  }

  public List<PaymentEvent> events(PaymentId paymentId) {
    return jdbc.sql(
            "SELECT id, payment_id, seq, from_status, to_status, cause, attempt_id,"
                + " principal_api_key_id, recorded_at FROM ledger.payment_events"
                + " WHERE payment_id = :id ORDER BY seq")
        .param("id", paymentId.value())
        .query((rs, n) ->
            new PaymentEvent(
                rs.getObject("id", UUID.class),
                PaymentId.of(rs.getObject("payment_id", UUID.class)),
                rs.getInt("seq"),
                Optional.ofNullable(rs.getString("from_status")).map(PaymentStatus::valueOf),
                PaymentStatus.valueOf(rs.getString("to_status")),
                rs.getString("cause"),
                Optional.ofNullable(rs.getObject("attempt_id", UUID.class)).map(AttemptId::of),
                PrincipalId.of(rs.getObject("principal_api_key_id", UUID.class)),
                instant(rs, "recorded_at")))
        .list();
  }

  /**
   * Leases up to {@code limit} payments whose outcome is unknown or whose fence is unconfirmed, and
   * whose next resolution time has come: their next resolution time moves to {@code leaseUntil}, so
   * concurrent resolvers skip them.
   */
  public List<PaymentId> leaseUnknown(Instant now, Instant leaseUntil, int limit) {
    return jdbc.sql(
            "UPDATE ledger.payment_intents SET next_resolution_at = :leaseUntil,"
                + " updated_at = now(), version = version + 1"
                + " WHERE id IN (SELECT id FROM ledger.payment_intents"
                + "   WHERE (status IN ('AUTH_UNKNOWN', 'CAPTURE_UNKNOWN', 'CANCEL_UNKNOWN')"
                + "          OR fence_state = 'PENDING')"
                + "   AND next_resolution_at <= :now ORDER BY next_resolution_at LIMIT :limit"
                + "   FOR UPDATE SKIP LOCKED)"
                + " RETURNING id")
        .param("leaseUntil", sql(leaseUntil))
        .param("now", sql(now))
        .param("limit", limit)
        .query((rs, n) -> PaymentId.of(rs.getObject("id", UUID.class)))
        .list();
  }

  /**
   * A payment with a pending attempt sent before the cutoff, locked; concurrent callers skip it.
   */
  public record Interrupted(Payment payment, Attempt attempt) {}

  /**
   * Locks the payments of PENDING attempts sent before {@code sentBefore}, skipping payments locked
   * by a live request, and returns each such attempt with its payment. A payment can have several
   * (one per refund).
   */
  public List<Interrupted> lockInterrupted(Instant sentBefore, int limit) {
    List<AttemptId> ids =
        jdbc.sql(
                "SELECT a.id FROM ledger.payment_intents p"
                    + " JOIN ledger.payment_attempts a ON a.payment_id = p.id"
                    + " AND a.outcome = 'PENDING'"
                    + " WHERE a.sent_at < :cutoff ORDER BY a.sent_at LIMIT :limit"
                    + " FOR UPDATE OF p SKIP LOCKED")
            .param("cutoff", sql(sentBefore))
            .param("limit", limit)
            .query((rs, n) -> AttemptId.of(rs.getObject("id", UUID.class)))
            .list();
    return ids.stream()
        .map(id -> {
          Attempt pending = findAttempt(id).orElseThrow();
          return new Interrupted(find(pending.paymentId()).orElseThrow(), pending);
        })
        .toList();
  }

  /**
   * AUTOMATIC card payments authorized before {@code before} whose capture was never started: the
   * request that authorized them ended before it could capture.
   */
  public List<PaymentId> automaticCapturesNotStarted(Instant before, int limit) {
    return jdbc.sql(
            "SELECT p.id FROM ledger.payment_intents p"
                + " WHERE p.method = 'CARD' AND p.status = 'AUTHORIZED'"
                + " AND p.capture_mode = 'AUTOMATIC' AND p.updated_at < :before"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.payment_attempts a"
                + "   WHERE a.payment_id = p.id AND a.operation IN ('CAPTURE', 'CANCEL'))"
                + " ORDER BY p.updated_at LIMIT :limit")
        .param("before", sql(before))
        .param("limit", limit)
        .query((rs, n) -> PaymentId.of(rs.getObject("id", UUID.class)))
        .list();
  }

  /**
   * Locks the authorized payment whose authorization expired longest ago, at or before {@code
   * asOf}. A payment locked by a concurrent capture or cancel is skipped: once that commits the
   * payment is no longer authorized, and if it rolls back a later run takes it.
   */
  public Optional<Payment> lockNextExpired(Instant asOf) {
    return jdbc.sql(
            "SELECT "
                + PAYMENT_COLUMNS
                + " FROM ledger.payment_intents"
                + " WHERE status = 'AUTHORIZED' AND authorization_expires_at <= :asOf"
                + " ORDER BY authorization_expires_at, id LIMIT 1"
                + " FOR UPDATE SKIP LOCKED")
        .param("asOf", sql(asOf))
        .query(PaymentRepository::mapPayment)
        .optional();
  }

  /** Count and oldest last update of payments whose outcome is unknown. */
  public record UnknownSummary(long count, Optional<Instant> oldestSince) {}

  public UnknownSummary unknownSummary() {
    return jdbc.sql(
            "SELECT count(*) AS n, min(updated_at) AS oldest FROM ledger.payment_intents"
                + " WHERE status IN ('AUTH_UNKNOWN', 'CAPTURE_UNKNOWN', 'CANCEL_UNKNOWN')")
        .query((rs, n) -> {
          Timestamp oldest = rs.getTimestamp("oldest");
          return new UnknownSummary(
              rs.getLong("n"), Optional.ofNullable(oldest).map(Timestamp::toInstant));
        })
        .single();
  }

  /**
   * Runs the deferred payment consistency triggers now, so a violation surfaces inside the calling
   * method. Call once the payment row and its ledger effects are written.
   */
  public void checkConstraints() {
    jdbc.sql(
            "SET CONSTRAINTS ledger.payment_intents_consistent_with_ledger,"
                + " ledger.ledger_transactions_payment_recorded,"
                + " ledger.entries_payment_transaction_consistent,"
                + " ledger.payment_refunds_consistent_with_payment IMMEDIATE")
        .update();
  }

  /**
   * Checks the payment's refunds against it now, then defers the check again, so that the refund
   * limit is enforced as soon as a refund is recorded while later writes of the same transaction
   * are still checked together at the end.
   */
  public void checkRefundsNow() {
    jdbc.sql("SET CONSTRAINTS ledger.payment_refunds_consistent_with_payment IMMEDIATE").update();
    jdbc.sql("SET CONSTRAINTS ledger.payment_refunds_consistent_with_payment DEFERRED").update();
  }

  static OffsetDateTime sql(Instant instant) {
    return OffsetDateTime.ofInstant(instant, ZoneOffset.UTC);
  }

  static Instant instant(ResultSet rs, String column) throws SQLException {
    OffsetDateTime value = rs.getObject(column, OffsetDateTime.class);
    return value == null ? null : value.toInstant();
  }

  private static <T> Optional<T> optional(ResultSet rs, String column, Function<UUID, T> wrap)
      throws SQLException {
    UUID value = rs.getObject(column, UUID.class);
    return value == null ? Optional.empty() : Optional.of(wrap.apply(value));
  }

  private static Optional<Long> optionalLong(ResultSet rs, String column) throws SQLException {
    long value = rs.getLong(column);
    return rs.wasNull() ? Optional.empty() : Optional.of(value);
  }

  static Payment mapPayment(ResultSet rs, int rowNum) throws SQLException {
    return Payment.builder()
        .id(PaymentId.of(rs.getObject("id", UUID.class)))
        .ledgerId(LedgerId.of(rs.getObject("ledger_id", UUID.class)))
        .merchantId(MerchantId.of(rs.getObject("merchant_id", UUID.class)))
        .method(PaymentMethod.valueOf(rs.getString("method")))
        .amountMinor(rs.getLong("amount_minor"))
        .currency(CurrencyCode.of(rs.getString("currency")))
        .captureMode(CaptureMode.valueOf(rs.getString("capture_mode")))
        .cardToken(Optional.ofNullable(rs.getString("card_token")))
        .walletAccountId(optional(rs, "wallet_account_id", AccountId::of))
        .holdId(optional(rs, "hold_id", HoldId::of))
        .processorId(optional(rs, "processor_id", ProcessorId::of))
        .processorReference(Optional.ofNullable(rs.getString("processor_reference")))
        .status(PaymentStatus.valueOf(rs.getString("status")))
        .failureCode(Optional.ofNullable(rs.getString("failure_code")))
        .feeBps(rs.getInt("fee_bps"))
        .feeFixedMinor(rs.getLong("fee_fixed_minor"))
        .capturedAmountMinor(optionalLong(rs, "captured_amount_minor"))
        .feeMinor(optionalLong(rs, "fee_minor"))
        .feeAccountId(optional(rs, "fee_account_id", AccountId::of))
        .captureTransactionId(optional(rs, "capture_transaction_id", TransactionId::of))
        .feeTransactionId(optional(rs, "fee_transaction_id", TransactionId::of))
        .description(Optional.ofNullable(rs.getString("description")))
        .externalReference(Optional.ofNullable(rs.getString("external_reference")))
        .nextResolutionAt(Optional.ofNullable(instant(rs, "next_resolution_at")))
        .fenceState(Optional.ofNullable(rs.getString("fence_state")).map(FenceState::valueOf))
        .authorizationExpiresAt(Optional.ofNullable(instant(rs, "authorization_expires_at")))
        .createdBy(PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)))
        .createdAt(instant(rs, "created_at"))
        .updatedAt(instant(rs, "updated_at"))
        .version(rs.getLong("version"))
        .build();
  }

  static Attempt mapAttempt(ResultSet rs, int rowNum) throws SQLException {
    int httpStatus = rs.getInt("http_status");
    Optional<Integer> status = rs.wasNull() ? Optional.empty() : Optional.of(httpStatus);
    return new Attempt(
        AttemptId.of(rs.getObject("id", UUID.class)),
        PaymentId.of(rs.getObject("payment_id", UUID.class)),
        ProcessorId.of(rs.getObject("processor_id", UUID.class)),
        PaymentOperation.valueOf(rs.getString("operation")),
        AttemptKind.valueOf(rs.getString("request_kind")),
        rs.getString("processor_idempotency_key"),
        rs.getInt("attempt_no"),
        optionalLong(rs, "amount_minor"),
        instant(rs, "sent_at"),
        Optional.ofNullable(instant(rs, "completed_at")),
        AttemptOutcome.valueOf(rs.getString("outcome")),
        status,
        Optional.ofNullable(rs.getString("error_class")),
        optionalLong(rs, "latency_ms"),
        optional(rs, "refund_id", RefundId::of));
  }
}
