package com.ledgerline.approvals.persistence;

import com.ledgerline.approvals.domain.ApprovalAction;
import com.ledgerline.approvals.domain.ApprovalRequest;
import com.ledgerline.approvals.domain.ApprovalStatus;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Approval requests, their events and the approval policy. */
@Repository
public class ApprovalRepository {

  private static final String COLUMNS =
      """
      id, ledger_id, action, payload::text AS payload, reason, break_id, candidate_id,
      rule_set_version, requested_by_api_key_id, status, expires_at, decided_by_api_key_id,
      decided_at, decision_note, executed_transaction_id, executed_match_id, executed_at,
      created_at
      """;

  private final JdbcClient jdbc;

  ApprovalRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** A request to record. */
  public record NewRequest(
      UUID id,
      UUID ledgerId,
      ApprovalAction action,
      String payloadJson,
      String reason,
      Optional<UUID> breakId,
      Optional<UUID> candidateId,
      Optional<String> ruleSetVersion,
      UUID requestedBy,
      Instant expiresAt,
      Instant createdAt) {}

  public void insert(NewRequest r) {
    jdbc.sql(
            """
            INSERT INTO ledger.approval_requests (id, ledger_id, action, payload, reason, break_id,
                candidate_id, rule_set_version, requested_by_api_key_id, expires_at, created_at)
            VALUES (:id, :ledger, :action, CAST(:payload AS jsonb), :reason, :break, :candidate,
                :rules, :requestedBy, :expiresAt, :createdAt)
            """)
        .param("id", r.id())
        .param("ledger", r.ledgerId())
        .param("action", r.action().name())
        .param("payload", r.payloadJson())
        .param("reason", r.reason())
        .param("break", r.breakId().orElse(null))
        .param("candidate", r.candidateId().orElse(null))
        .param("rules", r.ruleSetVersion().orElse(null))
        .param("requestedBy", r.requestedBy())
        .param("expiresAt", ts(r.expiresAt()))
        .param("createdAt", ts(r.createdAt()))
        .update();
  }

  public Optional<ApprovalRequest> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.approval_requests WHERE id = :id")
        .param("id", id)
        .query(ApprovalRepository::map)
        .optional();
  }

  /** The request, locked for its decision. */
  public Optional<ApprovalRequest> lock(UUID id) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.approval_requests WHERE id = :id FOR UPDATE")
        .param("id", id)
        .query(ApprovalRepository::map)
        .optional();
  }

  /** Whether a live (proposed or executed) request already names the break. */
  public boolean liveRequestForBreak(UUID breakId) {
    return jdbc.sql(
            """
            SELECT EXISTS (SELECT 1 FROM ledger.approval_requests
                           WHERE break_id = :break
                             AND status IN ('PROPOSED', 'APPROVED', 'EXECUTED'))
            """)
        .param("break", breakId)
        .query(Boolean.class)
        .single();
  }

  /** Requests of a ledger, oldest first, after a keyset position. */
  public List<ApprovalRequest> list(
      UUID ledgerId,
      Optional<ApprovalStatus> status,
      Optional<Instant> afterCreatedAt,
      Optional<UUID> afterId,
      int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + """
                FROM ledger.approval_requests
                WHERE ledger_id = :ledger
                  AND (CAST(:status AS text) IS NULL OR status = :status)
                  AND (CAST(:after AS timestamptz) IS NULL OR (created_at, id) > (:after, :afterId))
                ORDER BY created_at, id
                LIMIT :limit
                """)
        .param("ledger", ledgerId)
        .param("status", status.map(Enum::name).orElse(null))
        .param("after", afterCreatedAt.map(ApprovalRepository::ts).orElse(null))
        .param("afterId", afterId.orElse(null))
        .param("limit", limit)
        .query(ApprovalRepository::map)
        .list();
  }

  public void markDecided(UUID id, ApprovalStatus status, UUID decidedBy, String note, Instant at) {
    jdbc.sql(
            """
            UPDATE ledger.approval_requests
            SET status = :status, decided_by_api_key_id = :by, decided_at = :at,
                decision_note = :note
            WHERE id = :id AND status = 'PROPOSED'
            """)
        .param("id", id)
        .param("status", status.name())
        .param("by", decidedBy)
        .param("note", note)
        .param("at", ts(at))
        .update();
  }

  public void markExecuted(UUID id, UUID transactionId, Optional<UUID> matchId, Instant at) {
    jdbc.sql(
            """
            UPDATE ledger.approval_requests
            SET status = 'EXECUTED', executed_transaction_id = :txn, executed_match_id = :match,
                executed_at = :at
            WHERE id = :id AND status = 'APPROVED'
            """)
        .param("id", id)
        .param("txn", transactionId)
        .param("match", matchId.orElse(null))
        .param("at", ts(at))
        .update();
  }

  /** Locks proposed requests past their expiry, skipping those being decided. */
  public List<ApprovalRequest> lockExpired(Instant now, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + """
                FROM ledger.approval_requests
                WHERE status = 'PROPOSED' AND expires_at <= :now
                ORDER BY expires_at, id
                LIMIT :limit
                FOR UPDATE SKIP LOCKED
                """)
        .param("now", ts(now))
        .param("limit", limit)
        .query(ApprovalRepository::map)
        .list();
  }

  /** INV-51: requests of a ledger decided by the key that requested them. */
  public List<UUID> selfDecided(UUID ledgerId, int limit) {
    return jdbc.sql(
            """
            SELECT id FROM ledger.approval_requests
            WHERE ledger_id = :ledger AND decided_by_api_key_id = requested_by_api_key_id
            ORDER BY created_at, id
            LIMIT :limit
            """)
        .param("ledger", ledgerId)
        .param("limit", limit)
        .query((rs, n) -> rs.getObject(1, UUID.class))
        .list();
  }

  /** Proposed requests (of one ledger, or all when null) expiring in [now, before). */
  public List<ApprovalRequest> expiringBefore(
      UUID ledgerId, Instant now, Instant before, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + """
                FROM ledger.approval_requests
                WHERE status = 'PROPOSED' AND expires_at > :now AND expires_at <= :before
                  AND (CAST(:ledger AS uuid) IS NULL OR ledger_id = :ledger)
                ORDER BY expires_at, id
                LIMIT :limit
                """)
        .param("now", ts(now))
        .param("before", ts(before))
        .param("ledger", ledgerId)
        .param("limit", limit)
        .query(ApprovalRepository::map)
        .list();
  }

  public void markExpired(UUID id, Instant at) {
    jdbc.sql(
            """
            UPDATE ledger.approval_requests SET status = 'EXPIRED', decided_at = :at
            WHERE id = :id AND status = 'PROPOSED'
            """)
        .param("id", id)
        .param("at", ts(at))
        .update();
  }

  public UUID insertEvent(
      UUID ledgerId, UUID requestId, String kind, ApprovalStatus status, Instant at) {
    UUID id = UUID.randomUUID();
    jdbc.sql(
            """
            INSERT INTO ledger.approval_events (id, ledger_id, approval_request_id, kind, status,
                occurred_at)
            VALUES (:id, :ledger, :request, :kind, :status, :at)
            """)
        .param("id", id)
        .param("ledger", ledgerId)
        .param("request", requestId)
        .param("kind", kind)
        .param("status", status.name())
        .param("at", ts(at))
        .update();
    return id;
  }

  static ApprovalRequest map(ResultSet rs, int row) throws SQLException {
    return new ApprovalRequest(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        ApprovalAction.valueOf(rs.getString("action")),
        rs.getString("payload"),
        rs.getString("reason"),
        Optional.ofNullable(rs.getObject("break_id", UUID.class)),
        Optional.ofNullable(rs.getObject("candidate_id", UUID.class)),
        Optional.ofNullable(rs.getString("rule_set_version")),
        rs.getObject("requested_by_api_key_id", UUID.class),
        ApprovalStatus.valueOf(rs.getString("status")),
        instant(rs, "expires_at").orElseThrow(),
        Optional.ofNullable(rs.getObject("decided_by_api_key_id", UUID.class)),
        instant(rs, "decided_at"),
        Optional.ofNullable(rs.getString("decision_note")),
        Optional.ofNullable(rs.getObject("executed_transaction_id", UUID.class)),
        Optional.ofNullable(rs.getObject("executed_match_id", UUID.class)),
        instant(rs, "executed_at"),
        instant(rs, "created_at").orElseThrow());
  }

  private static OffsetDateTime ts(Instant at) {
    return OffsetDateTime.ofInstant(at, ZoneOffset.UTC);
  }

  private static Optional<Instant> instant(ResultSet rs, String column) throws SQLException {
    return Optional.ofNullable(rs.getObject(column, OffsetDateTime.class))
        .map(OffsetDateTime::toInstant);
  }
}
