package com.ledgerline.verification;

import com.ledgerline.payments.domain.ReviewSeverity;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;
import tools.jackson.core.type.TypeReference;
import tools.jackson.databind.json.JsonMapper;

@Repository
class VerificationRunRepository {

  private static final TypeReference<List<Map<String, Object>>> VIOLATIONS =
      new TypeReference<>() {};

  private final JdbcClient jdbc;
  private final JsonMapper json;

  VerificationRunRepository(JdbcClient jdbc, JsonMapper json) {
    this.jdbc = jdbc;
    this.json = json;
  }

  void insert(VerificationRun run) {
    jdbc.sql(
            "INSERT INTO ledger.verification_runs (id, ledger_id, trigger_kind,"
                + " requested_by_api_key_id, started_at, finished_at, status, snapshot_isolation,"
                + " transactions_checked, entries_checked, accounts_checked, violation_count,"
                + " violations, warnings)"
                + " VALUES (:id, :ledgerId, :trigger, :requestedBy, :startedAt, :finishedAt,"
                + " :status, :isolation, :transactions, :entries, :accounts, :violationCount,"
                + " CAST(:violations AS jsonb), CAST(:warnings AS jsonb))")
        .param("id", run.id())
        .param("ledgerId", run.ledgerId())
        .param("trigger", run.trigger().name())
        .param("requestedBy", run.requestedBy().orElse(null))
        .param("startedAt", run.startedAt().atOffset(ZoneOffset.UTC))
        .param("finishedAt", run.finishedAt().atOffset(ZoneOffset.UTC))
        .param("status", run.status().name())
        .param("isolation", run.snapshotIsolation())
        .param("transactions", run.transactionsChecked())
        .param("entries", run.entriesChecked())
        .param("accounts", run.accountsChecked())
        .param("violationCount", run.violations().size())
        .param("violations", json.writeValueAsString(run.violations()))
        .param("warnings", json.writeValueAsString(run.warnings()))
        .update();
  }

  /** The finish time of each ledger's latest recorded run, whatever its outcome. */
  Map<UUID, Instant> lastFinishedByLedger() {
    Map<UUID, Instant> last = new HashMap<>();
    jdbc.sql(
            "SELECT ledger_id, max(finished_at) AS finished_at FROM ledger.verification_runs"
                + " GROUP BY ledger_id")
        .query(rs -> {
          last.put(
              rs.getObject("ledger_id", UUID.class),
              rs.getObject("finished_at", OffsetDateTime.class).toInstant());
        });
    return last;
  }

  Optional<VerificationRun> find(UUID id) {
    return jdbc.sql(
            "SELECT id, ledger_id, trigger_kind, requested_by_api_key_id, started_at,"
                + " finished_at, status, snapshot_isolation, transactions_checked,"
                + " entries_checked, accounts_checked, violations::text AS violations,"
                + " warnings::text AS warnings"
                + " FROM ledger.verification_runs WHERE id = :id")
        .param("id", id)
        .query(this::map)
        .optional();
  }

  private VerificationRun map(ResultSet rs, int rowNum) throws SQLException {
    List<Violation> violations =
        json.readValue(rs.getString("violations"), VIOLATIONS).stream()
            .map(v -> {
              @SuppressWarnings("unchecked")
              Map<String, String> detail = (Map<String, String>) v.get("detail");
              return new Violation((String) v.get("invariant"), (String) v.get("check"), detail);
            })
            .toList();
    List<Warning> warnings =
        json.readValue(rs.getString("warnings"), VIOLATIONS).stream()
            .map(w -> {
              @SuppressWarnings("unchecked")
              Map<String, String> detail = (Map<String, String>) w.get("detail");
              Object severity = w.get("severity");
              return severity == null
                  ? Warning.of((String) w.get("check"), detail)
                  : new Warning(
                      (String) w.get("check"), ReviewSeverity.valueOf((String) severity), detail);
            })
            .toList();
    return new VerificationRun(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        VerificationRun.Trigger.valueOf(rs.getString("trigger_kind")),
        Optional.ofNullable(rs.getObject("requested_by_api_key_id", UUID.class)),
        instant(rs, "started_at"),
        instant(rs, "finished_at"),
        VerificationRun.Status.valueOf(rs.getString("status")),
        rs.getString("snapshot_isolation"),
        rs.getLong("transactions_checked"),
        rs.getLong("entries_checked"),
        rs.getLong("accounts_checked"),
        violations,
        warnings);
  }

  private static Instant instant(ResultSet rs, String column) throws SQLException {
    return rs.getObject(column, OffsetDateTime.class).toInstant();
  }
}
