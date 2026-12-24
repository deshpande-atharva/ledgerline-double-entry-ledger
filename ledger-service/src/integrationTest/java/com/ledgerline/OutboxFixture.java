package com.ledgerline;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.util.Map;
import java.util.UUID;

/**
 * Writes the outbox row that a fact inserted by raw SQL needs to commit. The payload carries only
 * the envelope, which is all the database checks. On a schema older than the outbox it writes
 * nothing and returns null.
 */
public final class OutboxFixture {

  private static final Map<String, String[]> KINDS =
      Map.of(
          "ledger_transactions",
          new String[] {
            "LEDGER_TRANSACTION", "ledgerline.ledger.transactions", "LedgerTransactionPosted"
          },
          "payment_events",
          new String[] {"PAYMENT", "ledgerline.payments", "PaymentStatusChanged"},
          "fx_conversions",
          new String[] {"FX_CONVERSION", "ledgerline.fx", "FxConversionExecuted"},
          "accounting_periods",
          new String[] {"ACCOUNTING_PERIOD", "ledgerline.periods", "AccountingPeriodClosed"});

  private OutboxFixture() {}

  public static UUID insert(
      Connection connection, String sourceTable, UUID sourceId, UUID aggregateId, UUID ledgerId)
      throws SQLException {
    String[] kind = KINDS.get(sourceTable);
    UUID id = UUID.randomUUID();
    try (PreparedStatement exists =
            connection.prepareStatement("SELECT to_regclass('ledger.outbox_events') IS NOT NULL");
        var rs = exists.executeQuery()) {
      rs.next();
      if (!rs.getBoolean(1)) {
        return null;
      }
    }
    try (PreparedStatement s =
        connection.prepareStatement(
            "WITH v AS (SELECT coalesce(max(aggregate_version), 0) + 1 AS version"
                + "   FROM ledger.outbox_events WHERE aggregate_type = ? AND aggregate_id = ?)"
                + " INSERT INTO ledger.outbox_events (id, aggregate_type, aggregate_id,"
                + " aggregate_version, ledger_id, source_table, source_id, topic, partition_key,"
                + " event_type, schema_subject, payload_json)"
                + " SELECT ?, ?, ?, v.version, ?, ?, ?, ?, ?, ?, ?, jsonb_build_object('envelope',"
                + "   jsonb_build_object('event_id', ?::text, 'event_type', ?::text,"
                + "   'aggregate_type', ?::text, 'aggregate_id', ?::text,"
                + "   'aggregate_version', v.version, 'ledger_id', ?::text)) FROM v")) {
      int i = 1;
      s.setString(i++, kind[0]);
      s.setObject(i++, aggregateId);
      s.setObject(i++, id);
      s.setString(i++, kind[0]);
      s.setObject(i++, aggregateId);
      s.setObject(i++, ledgerId);
      s.setString(i++, sourceTable);
      s.setObject(i++, sourceId);
      s.setString(i++, kind[1]);
      s.setString(i++, aggregateId.toString());
      s.setString(i++, kind[2]);
      s.setString(i++, "com.ledgerline.events.v1." + kind[2]);
      s.setString(i++, id.toString());
      s.setString(i++, kind[2]);
      s.setString(i++, kind[0]);
      s.setString(i++, aggregateId.toString());
      s.setString(i++, ledgerId.toString());
      s.executeUpdate();
    }
    return id;
  }
}
