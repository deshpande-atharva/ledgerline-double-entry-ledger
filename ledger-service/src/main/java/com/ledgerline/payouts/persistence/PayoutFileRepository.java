package com.ledgerline.payouts.persistence;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.PayoutFile;
import com.ledgerline.payouts.domain.PayoutFileFormat;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Payout instruction files and the lines they are rendered from. */
@Repository
public class PayoutFileRepository {

  private static final String COLUMNS =
      "id, ledger_id, currency, payout_date, file_sequence, format_version, payout_count,"
          + " total_minor, sha256, created_at";

  private final JdbcClient jdbc;

  PayoutFileRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public void insert(PayoutFile f, PrincipalId principal) {
    jdbc.sql(
            "INSERT INTO ledger.payout_files (id, ledger_id, currency, payout_date, file_sequence,"
                + " format_version, payout_count, total_minor, sha256, created_by_api_key_id,"
                + " created_at) VALUES (:id, :ledger, :currency, :date, :seq, :format, :count,"
                + " :total, :sha, :principal, :at)")
        .param("id", f.id())
        .param("ledger", f.ledgerId())
        .param("currency", f.currency().value())
        .param("date", f.payoutDate())
        .param("seq", f.fileSequence())
        .param("format", f.formatVersion())
        .param("count", f.payoutCount())
        .param("total", f.totalMinor())
        .param("sha", f.sha256())
        .param("principal", principal.value())
        .param("at", PayoutRepository.utc(f.createdAt()))
        .update();
  }

  public Optional<PayoutFile> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.payout_files WHERE id = :id")
        .param("id", id)
        .query(PayoutFileRepository::map)
        .optional();
  }

  /** The files of a ledger, currency and date, in sequence order. */
  public List<PayoutFile> ofDate(UUID ledgerId, CurrencyCode currency, LocalDate payoutDate) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.payout_files WHERE ledger_id = :ledger AND currency = :currency"
                + " AND payout_date = :date ORDER BY file_sequence")
        .param("ledger", ledgerId)
        .param("currency", currency.value())
        .param("date", payoutDate)
        .query(PayoutFileRepository::map)
        .list();
  }

  /** The lines of the payouts of a file, as the file renders them. */
  public List<PayoutFileFormat.Line> lines(UUID fileId) {
    return jdbc.sql(
            "SELECT p.id, m.code, p.destination_token, p.destination_last4, p.amount_minor"
                + " FROM ledger.payouts p JOIN ledger.merchants_view m ON m.merchant_id ="
                + " p.merchant_id WHERE p.payout_file_id = :file")
        .param("file", fileId)
        .query((rs, row) ->
            new PayoutFileFormat.Line(
                rs.getObject("id", UUID.class),
                rs.getString("code"),
                rs.getString("destination_token"),
                rs.getString("destination_last4"),
                rs.getLong("amount_minor")))
        .list();
  }

  /** The lines of the given payouts, before they are recorded in a file. */
  public List<PayoutFileFormat.Line> linesOf(List<UUID> payoutIds) {
    return jdbc.sql(
            "SELECT p.id, m.code, p.destination_token, p.destination_last4, p.amount_minor"
                + " FROM ledger.payouts p JOIN ledger.merchants_view m ON m.merchant_id ="
                + " p.merchant_id WHERE p.id = ANY (:ids)")
        .param("ids", payoutIds.toArray(UUID[]::new))
        .query((rs, row) ->
            new PayoutFileFormat.Line(
                rs.getObject("id", UUID.class),
                rs.getString("code"),
                rs.getString("destination_token"),
                rs.getString("destination_last4"),
                rs.getLong("amount_minor")))
        .list();
  }

  static PayoutFile map(ResultSet rs, int row) throws SQLException {
    return new PayoutFile(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        CurrencyCode.of(rs.getString("currency")),
        rs.getObject("payout_date", LocalDate.class),
        rs.getInt("file_sequence"),
        rs.getString("format_version"),
        rs.getInt("payout_count"),
        rs.getLong("total_minor"),
        rs.getString("sha256"),
        rs.getObject("created_at", OffsetDateTime.class).toInstant());
  }
}
