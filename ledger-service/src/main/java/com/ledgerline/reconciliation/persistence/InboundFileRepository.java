package com.ledgerline.reconciliation.persistence;

import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.FileStatus;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.domain.ParsedFile;
import com.ledgerline.reconciliation.domain.RejectReason;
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

/** Registered inbound files. The same bytes are registered once: sha256 is unique. */
@Repository
public class InboundFileRepository {

  private static final String COLUMNS =
      "id, kind, source, ledger_id, currency, business_date, format_version, sha256, file_name,"
          + " size_bytes, line_count, total_minor, reference, payout_file_id,"
          + " opening_balance_minor, closing_balance_minor, status, reject_reason, reject_detail,"
          + " received_at, received_by_api_key_id, parsed_at, reconciled_at, rejected_at";

  private final JdbcClient jdbc;

  InboundFileRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Registers a file unless the same bytes are already registered; true when it was new. */
  public boolean insertIfAbsent(
      UUID id,
      FileKind kind,
      String source,
      UUID ledgerId,
      String sha256,
      String fileName,
      byte[] content,
      UUID principal) {
    return jdbc.sql(
                "INSERT INTO ledger.inbound_files (id, kind, source, ledger_id, sha256, file_name,"
                    + " size_bytes, content, received_by_api_key_id)"
                    + " VALUES (:id, :kind, :source, :ledger, :sha, :name, :size, :content,"
                    + " :principal) ON CONFLICT (sha256) DO NOTHING")
            .param("id", id)
            .param("kind", kind.name())
            .param("source", source)
            .param("ledger", ledgerId)
            .param("sha", sha256)
            .param("name", fileName)
            .param("size", content.length)
            .param("content", content)
            .param("principal", principal)
            .update()
        == 1;
  }

  public Optional<InboundFile> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.inbound_files WHERE id = :id")
        .param("id", id)
        .query(InboundFileRepository::map)
        .optional();
  }

  public Optional<InboundFile> findBySha256(String sha256) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.inbound_files WHERE sha256 = :sha")
        .param("sha", sha256)
        .query(InboundFileRepository::map)
        .optional();
  }

  /** Locks the file row: the first lock of every parse and reconciliation transaction. */
  public Optional<InboundFile> lock(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.inbound_files WHERE id = :id FOR UPDATE")
        .param("id", id)
        .query(InboundFileRepository::map)
        .optional();
  }

  public byte[] content(UUID id) {
    return jdbc.sql("SELECT content FROM ledger.inbound_files WHERE id = :id")
        .param("id", id)
        .query(byte[].class)
        .single();
  }

  public void markParsed(UUID id, ParsedFile parsed, Instant at) {
    jdbc.sql(
            "UPDATE ledger.inbound_files SET status = 'PARSED', currency = :currency,"
                + " business_date = :date, format_version = :version, line_count = :lines,"
                + " total_minor = :total, reference = :reference, payout_file_id = :payoutFile,"
                + " opening_balance_minor = :opening, closing_balance_minor = :closing,"
                + " parsed_at = :at WHERE id = :id AND status = 'RECEIVED'")
        .param("id", id)
        .param("currency", parsed.currency())
        .param("date", parsed.businessDate())
        .param("version", parsed.formatVersion())
        .param("lines", parsed.lines().size())
        .param("total", parsed.totalMinor())
        .param("reference", parsed.reference())
        .param("payoutFile", parsed.payoutFileId().orElse(null))
        .param("opening", Sql.boxed(parsed.openingBalanceMinor()))
        .param("closing", Sql.boxed(parsed.closingBalanceMinor()))
        .param("at", Sql.ts(at))
        .update();
  }

  public void markRejected(UUID id, RejectReason reason, String detail, Instant at) {
    jdbc.sql(
            "UPDATE ledger.inbound_files SET status = 'REJECTED', reject_reason = :reason,"
                + " reject_detail = :detail, rejected_at = :at WHERE id = :id"
                + " AND status = 'RECEIVED'")
        .param("id", id)
        .param("reason", reason.name())
        .param("detail", detail)
        .param("at", Sql.ts(at))
        .update();
  }

  public void markReconciled(UUID id, Instant at) {
    jdbc.sql(
            "UPDATE ledger.inbound_files SET status = 'RECONCILED', reconciled_at = :at"
                + " WHERE id = :id AND status = 'PARSED'")
        .param("id", id)
        .param("at", Sql.ts(at))
        .update();
  }

  /**
   * The ledger's files in (received, id) order after the cursor, optionally of one kind and status.
   */
  public List<InboundFile> list(
      UUID ledgerId,
      Optional<FileKind> kind,
      Optional<FileStatus> status,
      Optional<Instant> afterReceivedAt,
      Optional<UUID> afterId,
      int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.inbound_files WHERE ledger_id = :ledger"
                + " AND (CAST(:kind AS text) IS NULL OR kind = :kind)"
                + " AND (CAST(:status AS text) IS NULL OR status = :status)"
                + " AND (CAST(:after AS timestamptz) IS NULL OR (received_at, id) > (:after, :afterId))"
                + " ORDER BY received_at, id LIMIT :limit")
        .param("ledger", ledgerId)
        .param("kind", kind.map(Enum::name).orElse(null))
        .param("status", status.map(Enum::name).orElse(null))
        .param("after", afterReceivedAt.map(Sql::ts).orElse(null))
        .param("afterId", afterId.orElse(null))
        .param("limit", limit)
        .query(InboundFileRepository::map)
        .list();
  }

  /** The files a crash left unfinished: RECEIVED, or PARSED and not yet reconciled. */
  public List<UUID> unfinished(int limit) {
    return jdbc.sql(
            "SELECT id FROM ledger.inbound_files WHERE status IN ('RECEIVED', 'PARSED')"
                + " ORDER BY received_at, id LIMIT :limit")
        .param("limit", limit)
        .query(UUID.class)
        .list();
  }

  /** The opening balance of the earliest statement of a ledger and currency that was parsed. */
  public OptionalLong earliestOpening(UUID ledgerId, String currency) {
    return jdbc.sql(
            "SELECT opening_balance_minor FROM ledger.inbound_files"
                + " WHERE ledger_id = :ledger AND currency = :currency AND kind = 'BANK_STATEMENT'"
                + " AND status IN ('PARSED', 'RECONCILED')"
                + " ORDER BY business_date, received_at, id LIMIT 1")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .query((rs, row) -> rs.getLong(1))
        .optional()
        .map(OptionalLong::of)
        .orElse(OptionalLong.empty());
  }

  /** How many files of a kind are in a status. */
  public record KindStatusCount(String kind, String status, long count) {}

  public List<KindStatusCount> countsByKindAndStatus() {
    return jdbc.sql("SELECT kind, status, count(*) FROM ledger.inbound_files GROUP BY kind, status")
        .query((rs, row) -> new KindStatusCount(rs.getString(1), rs.getString(2), rs.getLong(3)))
        .list();
  }

  /** The ledger's files of a currency and business date, by kind and status. */
  public List<KindStatusCount> countsOfDay(UUID ledgerId, String currency, LocalDate day) {
    return jdbc.sql(
            "SELECT kind, status, count(*) FROM ledger.inbound_files WHERE ledger_id = :ledger"
                + " AND currency = :currency AND business_date = :day GROUP BY kind, status"
                + " ORDER BY kind, status")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .param("day", day)
        .query((rs, row) -> new KindStatusCount(rs.getString(1), rs.getString(2), rs.getLong(3)))
        .list();
  }

  static InboundFile map(ResultSet rs, int row) throws SQLException {
    return new InboundFile(
        rs.getObject("id", UUID.class),
        FileKind.valueOf(rs.getString("kind")),
        rs.getString("source"),
        rs.getObject("ledger_id", UUID.class),
        Sql.text(rs, "currency"),
        Optional.ofNullable(rs.getObject("business_date", LocalDate.class)),
        Sql.text(rs, "format_version"),
        rs.getString("sha256"),
        Sql.text(rs, "file_name"),
        rs.getInt("size_bytes"),
        Sql.optionalInt(rs, "line_count"),
        Sql.optionalLong(rs, "total_minor"),
        Sql.text(rs, "reference"),
        Sql.uuid(rs, "payout_file_id"),
        Sql.optionalLong(rs, "opening_balance_minor"),
        Sql.optionalLong(rs, "closing_balance_minor"),
        FileStatus.valueOf(rs.getString("status")),
        Sql.text(rs, "reject_reason").map(RejectReason::valueOf),
        Sql.text(rs, "reject_detail"),
        Sql.instant(rs, "received_at"),
        rs.getObject("received_by_api_key_id", UUID.class),
        Sql.optionalInstant(rs, "parsed_at"),
        Sql.optionalInstant(rs, "reconciled_at"),
        Sql.optionalInstant(rs, "rejected_at"));
  }
}
