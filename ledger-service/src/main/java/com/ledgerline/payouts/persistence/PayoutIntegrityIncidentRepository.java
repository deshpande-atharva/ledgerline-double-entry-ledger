package com.ledgerline.payouts.persistence;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.PayoutIntegrityIncident;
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

/** Recorded payout integrity incidents. */
@Repository
public class PayoutIntegrityIncidentRepository {

  private static final String COLUMNS =
      "id, ledger_id, payout_id, operation, sql_state, detail, occurred_at, resolved_at,"
          + " resolution_note";

  private final JdbcClient jdbc;

  PayoutIntegrityIncidentRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public void insert(
      UUID id, UUID ledgerId, UUID payoutId, String operation, String sqlState, String detail) {
    jdbc.sql(
            "INSERT INTO ledger.payout_integrity_incidents"
                + " (id, ledger_id, payout_id, operation, sql_state, detail)"
                + " VALUES (:id, :ledger, :payout, :operation, :state, :detail)")
        .param("id", id)
        .param("ledger", ledgerId)
        .param("payout", payoutId)
        .param("operation", operation)
        .param("state", sqlState)
        .param("detail", detail)
        .update();
  }

  public Optional<PayoutIntegrityIncident> lock(UUID id) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.payout_integrity_incidents WHERE id = :id FOR UPDATE")
        .param("id", id)
        .query(PayoutIntegrityIncidentRepository::map)
        .optional();
  }

  public Optional<PayoutIntegrityIncident> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.payout_integrity_incidents WHERE id = :id")
        .param("id", id)
        .query(PayoutIntegrityIncidentRepository::map)
        .optional();
  }

  public void resolve(UUID id, PrincipalId principal, String note, Instant at) {
    jdbc.sql(
            "UPDATE ledger.payout_integrity_incidents SET resolved_at = :at,"
                + " resolved_by_api_key_id = :principal, resolution_note = :note WHERE id = :id")
        .param("id", id)
        .param("at", OffsetDateTime.ofInstant(at, ZoneOffset.UTC))
        .param("principal", principal.value())
        .param("note", note)
        .update();
  }

  /** The ledger's incidents, open first and newest first within each group. */
  public List<PayoutIntegrityIncident> ofLedger(UUID ledgerId, boolean openOnly, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.payout_integrity_incidents WHERE ledger_id = :ledger"
                + (openOnly ? " AND resolved_at IS NULL" : "")
                + " ORDER BY resolved_at IS NOT NULL, occurred_at DESC, id LIMIT :limit")
        .param("ledger", ledgerId)
        .param("limit", limit)
        .query(PayoutIntegrityIncidentRepository::map)
        .list();
  }

  public long countOpen() {
    return jdbc.sql(
            "SELECT count(*) FROM ledger.payout_integrity_incidents WHERE resolved_at IS NULL")
        .query(Long.class)
        .single();
  }

  private static PayoutIntegrityIncident map(ResultSet rs, int row) throws SQLException {
    String payout = rs.getString("payout_id");
    OffsetDateTime resolved = rs.getObject("resolved_at", OffsetDateTime.class);
    return new PayoutIntegrityIncident(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        Optional.ofNullable(payout).map(UUID::fromString),
        rs.getString("operation"),
        rs.getString("sql_state"),
        rs.getString("detail"),
        rs.getObject("occurred_at", OffsetDateTime.class).toInstant(),
        Optional.ofNullable(resolved).map(OffsetDateTime::toInstant),
        Optional.ofNullable(rs.getString("resolution_note")));
  }
}
