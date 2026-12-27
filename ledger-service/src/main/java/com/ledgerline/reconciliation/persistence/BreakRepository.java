package com.ledgerline.reconciliation.persistence;

import com.ledgerline.reconciliation.domain.BreakFilter;
import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.domain.Resolution;
import com.ledgerline.reconciliation.domain.RuleSet;
import com.ledgerline.reconciliation.domain.SubjectType;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** The reconciliation break register. A break's dedupe key makes reopening it a no-op. */
@Repository
public class BreakRepository {

  private static final String COLUMNS =
      "id, ledger_id, currency, file_kind, kind, file_id, line_id, subject_type, subject_id,"
          + " expected_minor, actual_minor, detail, status, resolution, resolution_note,"
          + " adjustment_transaction_id, opened_at, resolved_at, resolved_by_api_key_id,"
          + " rule_set_version, approval_request_id";

  private final JdbcClient jdbc;

  BreakRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** A break to open. */
  public record NewBreak(
      UUID ledgerId,
      String currency,
      FileKind fileKind,
      BreakKind kind,
      Optional<UUID> fileId,
      Optional<UUID> lineId,
      SubjectType subjectType,
      Optional<UUID> subjectId,
      OptionalLong expectedMinor,
      OptionalLong actualMinor,
      Optional<String> detail,
      String dedupeKey) {}

  /** Opens a break unless one with its dedupe key exists; the new break's id, or empty. */
  public Optional<UUID> insert(UUID id, NewBreak b, Instant at) {
    int rows =
        jdbc.sql(
                "INSERT INTO ledger.reconciliation_breaks (id, ledger_id, currency, file_kind,"
                    + " kind, file_id, line_id, subject_type, subject_id, expected_minor,"
                    + " actual_minor, detail, dedupe_key, opened_at, rule_set_version) VALUES (:id,"
                    + " :ledger, :currency, :fileKind, :kind, :file, :line, :subjectType,"
                    + " :subject, :expected, :actual, :detail, :dedupe, :at, :rules)"
                    + " ON CONFLICT (dedupe_key) DO NOTHING")
            .param("id", id)
            .param("ledger", b.ledgerId())
            .param("currency", b.currency())
            .param("fileKind", b.fileKind().name())
            .param("kind", b.kind().name())
            .param("file", b.fileId().orElse(null))
            .param("line", b.lineId().orElse(null))
            .param("subjectType", b.subjectType().name())
            .param("subject", b.subjectId().orElse(null))
            .param("expected", Sql.boxed(b.expectedMinor()))
            .param("actual", Sql.boxed(b.actualMinor()))
            .param("detail", b.detail().orElse(null))
            .param("dedupe", b.dedupeKey())
            .param("rules", RuleSet.VERSION)
            .param("at", Sql.ts(at))
            .update();
    return rows == 1 ? Optional.of(id) : Optional.empty();
  }

  public Optional<ReconciliationBreak> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.reconciliation_breaks WHERE id = :id")
        .param("id", id)
        .query(BreakRepository::map)
        .optional();
  }

  public Optional<ReconciliationBreak> lock(UUID id) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.reconciliation_breaks WHERE id = :id FOR UPDATE")
        .param("id", id)
        .query(BreakRepository::map)
        .optional();
  }

  /** The open break of a kind about a subject, locked. */
  public Optional<ReconciliationBreak> lockOpen(BreakKind kind, UUID subjectId) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.reconciliation_breaks WHERE kind = :kind AND subject_id = :subject"
                + " AND status = 'OPEN' ORDER BY opened_at, id LIMIT 1 FOR UPDATE")
        .param("kind", kind.name())
        .param("subject", subjectId)
        .query(BreakRepository::map)
        .optional();
  }

  public void resolve(
      UUID id,
      Resolution resolution,
      String note,
      Optional<UUID> adjustmentTransactionId,
      Optional<UUID> approvalRequestId,
      UUID principal,
      Instant at) {
    jdbc.sql(
            "UPDATE ledger.reconciliation_breaks SET status = 'RESOLVED', resolution = :resolution,"
                + " resolution_note = :note, adjustment_transaction_id = :adjustment,"
                + " approval_request_id = :approval,"
                + " resolved_at = :at, resolved_by_api_key_id = :principal"
                + " WHERE id = :id AND status = 'OPEN'")
        .param("approval", approvalRequestId.orElse(null))
        .param("id", id)
        .param("resolution", resolution.name())
        .param("note", note)
        .param("adjustment", adjustmentTransactionId.orElse(null))
        .param("principal", principal)
        .param("at", Sql.ts(at))
        .update();
  }

  public List<ReconciliationBreak> list(
      UUID ledgerId,
      BreakFilter filter,
      Optional<Instant> afterOpenedAt,
      Optional<UUID> afterId,
      int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.reconciliation_breaks WHERE ledger_id = :ledger"
                + " AND (CAST(:open AS boolean) IS NULL OR (status = 'OPEN') = :open)"
                + " AND (CAST(:fileKind AS text) IS NULL OR file_kind = :fileKind)"
                + " AND (CAST(:kind AS text) IS NULL OR kind = :kind)"
                + " AND (CAST(:currency AS text) IS NULL OR currency = :currency)"
                + " AND (CAST(:file AS uuid) IS NULL OR file_id = :file)"
                + " AND (CAST(:after AS timestamptz) IS NULL OR (opened_at, id) > (:after, :afterId))"
                + " ORDER BY opened_at, id LIMIT :limit")
        .param("ledger", ledgerId)
        .param("open", filter.open().orElse(null))
        .param("fileKind", filter.fileKind().map(Enum::name).orElse(null))
        .param("kind", filter.kind().map(Enum::name).orElse(null))
        .param("currency", filter.currency().orElse(null))
        .param("file", filter.fileId().orElse(null))
        .param("after", afterOpenedAt.map(Sql::ts).orElse(null))
        .param("afterId", afterId.orElse(null))
        .param("limit", limit)
        .query(BreakRepository::map)
        .list();
  }

  /** Breaks opened by a file. */
  public long openedByFile(UUID fileId) {
    return jdbc.sql("SELECT count(*) FROM ledger.reconciliation_breaks WHERE file_id = :file")
        .param("file", fileId)
        .query(Long.class)
        .single();
  }

  /**
   * The signed amount of the open breaks about statement lines of a ledger and currency: bank
   * movements the ledger has not recognized yet.
   */
  public long openStatementLineAmount(UUID ledgerId, String currency) {
    return jdbc.sql(
            "SELECT coalesce(sum(l.amount_minor), 0) FROM ledger.reconciliation_breaks b"
                + " JOIN ledger.bank_statement_lines l ON l.id = b.line_id"
                + " WHERE b.ledger_id = :ledger AND b.currency = :currency AND b.status = 'OPEN'"
                + " AND b.subject_type = 'STATEMENT_LINE'")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .query(Long.class)
        .single();
  }

  /** Open breaks by kind and age bucket, for the metrics gauge. */
  public record OpenCount(String kind, String ageBucket, long count) {}

  public List<OpenCount> openByKindAndAge(Instant now) {
    return jdbc.sql(
            "SELECT kind, CASE WHEN opened_at > CAST(:now AS timestamptz) - interval '1 day'"
                + " THEN 'lt_1d' WHEN opened_at > CAST(:now AS timestamptz) - interval '7 days'"
                + " THEN '1d_7d' ELSE 'gt_7d' END AS bucket, count(*)"
                + " FROM ledger.reconciliation_breaks WHERE status = 'OPEN' GROUP BY 1, 2")
        .param("now", Sql.ts(now))
        .query((rs, row) -> new OpenCount(rs.getString(1), rs.getString(2), rs.getLong(3)))
        .list();
  }

  /** Open breaks older than a cutoff, of a ledger or of all. */
  public List<ReconciliationBreak> openBefore(Optional<UUID> ledgerId, Instant cutoff, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.reconciliation_breaks WHERE status = 'OPEN' AND opened_at < :cutoff"
                + " AND (CAST(:ledger AS uuid) IS NULL OR ledger_id = :ledger)"
                + " ORDER BY opened_at, id LIMIT :limit")
        .param("cutoff", Sql.ts(cutoff))
        .param("ledger", ledgerId.orElse(null))
        .param("limit", limit)
        .query(BreakRepository::map)
        .list();
  }

  /** Open breaks of {@code kind} opened in [{@code from}, {@code to}), oldest first. */
  public List<ReconciliationBreak> openOfKindBetween(
      Optional<UUID> ledgerId, String kind, Instant from, Instant to, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.reconciliation_breaks WHERE status = 'OPEN' AND kind = :kind"
                + " AND opened_at >= :from AND opened_at < :to"
                + " AND (CAST(:ledger AS uuid) IS NULL OR ledger_id = :ledger)"
                + " ORDER BY opened_at, id LIMIT :limit")
        .param("kind", kind)
        .param("from", Sql.ts(from))
        .param("to", Sql.ts(to))
        .param("ledger", ledgerId.orElse(null))
        .param("limit", limit)
        .query(BreakRepository::map)
        .list();
  }

  /** A day's summary row: breaks opened and resolved per kind for a ledger and currency. */
  public record DayCount(String fileKind, String kind, long opened, long resolved, long open) {}

  public List<DayCount> day(UUID ledgerId, String currency, LocalDate day) {
    return jdbc
        .sql(
            "SELECT file_kind, kind,"
                + " count(*) FILTER (WHERE (opened_at AT TIME ZONE 'UTC')::date = :day),"
                + " count(*) FILTER (WHERE (resolved_at AT TIME ZONE 'UTC')::date = :day),"
                + " count(*) FILTER (WHERE status = 'OPEN'"
                + "                  AND (opened_at AT TIME ZONE 'UTC')::date <= :day)"
                + " FROM ledger.reconciliation_breaks WHERE ledger_id = :ledger"
                + " AND currency = :currency GROUP BY file_kind, kind ORDER BY file_kind, kind")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .param("day", day)
        .query((rs, row) ->
            new DayCount(
                rs.getString(1), rs.getString(2), rs.getLong(3), rs.getLong(4), rs.getLong(5)))
        .list()
        .stream()
        .filter(d -> d.opened() + d.resolved() + d.open() > 0)
        .toList();
  }

  static ReconciliationBreak map(ResultSet rs, int row) throws SQLException {
    return new ReconciliationBreak(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        rs.getString("currency"),
        FileKind.valueOf(rs.getString("file_kind")),
        BreakKind.valueOf(rs.getString("kind")),
        Sql.uuid(rs, "file_id"),
        Sql.uuid(rs, "line_id"),
        SubjectType.valueOf(rs.getString("subject_type")),
        Sql.uuid(rs, "subject_id"),
        Sql.optionalLong(rs, "expected_minor"),
        Sql.optionalLong(rs, "actual_minor"),
        Sql.text(rs, "detail"),
        "OPEN".equals(rs.getString("status")),
        Sql.text(rs, "resolution").map(Resolution::valueOf),
        Sql.text(rs, "resolution_note"),
        Sql.uuid(rs, "adjustment_transaction_id"),
        Sql.instant(rs, "opened_at"),
        Sql.optionalInstant(rs, "resolved_at"),
        Sql.uuid(rs, "resolved_by_api_key_id"),
        rs.getString("rule_set_version"),
        Sql.uuid(rs, "approval_request_id"));
  }
}
