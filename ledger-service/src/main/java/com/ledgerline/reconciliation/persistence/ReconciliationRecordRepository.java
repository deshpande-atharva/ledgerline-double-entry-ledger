package com.ledgerline.reconciliation.persistence;

import java.time.Instant;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Reconciliation events (one per published fact) and per-ledger reconciliation settings. */
@Repository
public class ReconciliationRecordRepository {

  private final JdbcClient jdbc;

  ReconciliationRecordRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Records an event; its id is the outbox event's source id. */
  public UUID insertEvent(
      UUID ledgerId, String kind, Optional<UUID> fileId, Optional<UUID> breakId, Instant at) {
    UUID id = UUID.randomUUID();
    jdbc.sql(
            "INSERT INTO ledger.reconciliation_events (id, ledger_id, kind, file_id, break_id,"
                + " occurred_at) VALUES (:id, :ledger, :kind, :file, :break, :at)")
        .param("id", id)
        .param("ledger", ledgerId)
        .param("kind", kind)
        .param("file", fileId.orElse(null))
        .param("break", breakId.orElse(null))
        .param("at", Sql.ts(at))
        .update();
    return id;
  }

  public boolean requireReconciledSettlement(UUID ledgerId) {
    return jdbc.sql(
            "SELECT coalesce((SELECT require_reconciled_settlement"
                + " FROM ledger.reconciliation_settings WHERE ledger_id = :ledger), false)")
        .param("ledger", ledgerId)
        .query(Boolean.class)
        .single();
  }

  public void upsertSettings(UUID ledgerId, boolean requireReconciled, UUID principal, Instant at) {
    jdbc.sql(
            "INSERT INTO ledger.reconciliation_settings (ledger_id, require_reconciled_settlement,"
                + " updated_at, updated_by_api_key_id) VALUES (:ledger, :require, :at, :principal)"
                + " ON CONFLICT (ledger_id) DO UPDATE SET require_reconciled_settlement ="
                + " EXCLUDED.require_reconciled_settlement, updated_at = EXCLUDED.updated_at,"
                + " updated_by_api_key_id = EXCLUDED.updated_by_api_key_id")
        .param("ledger", ledgerId)
        .param("require", requireReconciled)
        .param("at", Sql.ts(at))
        .param("principal", principal)
        .update();
  }
}
