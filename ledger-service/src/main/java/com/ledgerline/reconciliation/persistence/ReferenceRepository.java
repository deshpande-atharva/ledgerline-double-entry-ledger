package com.ledgerline.reconciliation.persistence;

import com.ledgerline.reconciliation.domain.CandidateMatching;
import com.ledgerline.reconciliation.domain.ExpectedItem;
import com.ledgerline.reconciliation.domain.SubjectType;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * What the reconciliation module reads of other modules, all through their published read-only
 * views: processor integrations and the processor keys of confirmed captures and refunds
 * (payments), settlement batches and items (settlement), payouts and payout files (payouts), and
 * the bank cash balance (ledger).
 */
@Repository
public class ReferenceRepository {

  private static final String ITEM =
      "SELECT i.id, i.batch_id, b.currency, b.settlement_date, i.gross_minor,"
          + " i.processor_fee_minor, i.net_minor FROM ledger.settlement_items_view i"
          + " JOIN ledger.settlement_batches_view b ON b.id = i.batch_id AND b.status = 'CLOSED'";

  private final JdbcClient jdbc;

  ReferenceRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** A settlement batch of a ledger. */
  public record Batch(
      UUID id,
      UUID integrationId,
      String integrationCode,
      String currency,
      LocalDate settlementDate,
      String status,
      long netMinor) {}

  /** A payout as reconciliation sees it. */
  public record PayoutRef(
      UUID id,
      UUID ledgerId,
      String currency,
      String status,
      long amountMinor,
      LocalDate payoutDate,
      Optional<UUID> payoutFileId,
      Optional<String> returnReason) {}

  /** A payout instruction file. */
  public record PayoutFileRef(UUID id, UUID ledgerId, String currency, LocalDate payoutDate) {}

  public boolean integrationExists(String code) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.processor_integrations_view WHERE code = :code)")
        .param("code", code)
        .query(Boolean.class)
        .single();
  }

  /**
   * The settlement item in a closed batch of the ledger that the confirmed capture or refund with
   * this processor key, through a processor of this integration, settled in.
   */
  public Optional<ExpectedItem> itemForKey(UUID ledgerId, String integrationCode, String key) {
    return jdbc.sql(
            ITEM
                + " JOIN ledger.processor_operation_keys_view k"
                + "   ON (k.operation = 'CAPTURE' AND i.kind = 'CAPTURE'"
                + "       AND i.payment_id = k.payment_id)"
                + "   OR (k.operation = 'REFUND' AND i.kind = 'REFUND'"
                + "       AND i.refund_id = k.refund_id)"
                + " JOIN ledger.processors_view p ON p.id = k.processor_id"
                + " JOIN ledger.processor_integrations_view g ON g.id = p.integration_id"
                + " WHERE k.processor_idempotency_key = :key AND g.code = :code"
                + " AND b.ledger_id = :ledger AND b.integration_id = g.id")
        .param("key", key)
        .param("code", integrationCode)
        .param("ledger", ledgerId)
        .query(ReferenceRepository::item)
        .optional();
  }

  /** The items of the ledger's closed batches of an integration, currency and settlement date. */
  public List<ExpectedItem> closedItems(
      UUID ledgerId, String integrationCode, String currency, LocalDate date) {
    return jdbc.sql(
            ITEM
                + " JOIN ledger.processor_integrations_view g ON g.id = b.integration_id"
                + " WHERE b.ledger_id = :ledger AND g.code = :code AND b.currency = :currency"
                + " AND b.settlement_date = :date ORDER BY i.id")
        .param("ledger", ledgerId)
        .param("code", integrationCode)
        .param("currency", currency)
        .param("date", date)
        .query(ReferenceRepository::item)
        .list();
  }

  /** The ledger's batches of an integration, currency and settlement date, in any status. */
  public List<Batch> batches(
      UUID ledgerId, String integrationCode, String currency, LocalDate date) {
    return jdbc.sql(
            "SELECT b.id, b.integration_id, g.code, b.currency, b.settlement_date, b.status,"
                + " b.net_minor FROM ledger.settlement_batches_view b"
                + " JOIN ledger.processor_integrations_view g ON g.id = b.integration_id"
                + " WHERE b.ledger_id = :ledger AND g.code = :code AND b.currency = :currency"
                + " AND b.settlement_date = :date ORDER BY b.id")
        .param("ledger", ledgerId)
        .param("code", integrationCode)
        .param("currency", currency)
        .param("date", date)
        .query(ReferenceRepository::batch)
        .list();
  }

  public Optional<Batch> batch(UUID batchId) {
    return jdbc.sql(
            "SELECT b.id, b.integration_id, g.code, b.currency, b.settlement_date, b.status,"
                + " b.net_minor FROM ledger.settlement_batches_view b"
                + " JOIN ledger.processor_integrations_view g ON g.id = b.integration_id"
                + " WHERE b.id = :id")
        .param("id", batchId)
        .query(ReferenceRepository::batch)
        .optional();
  }

  /**
   * The ledger's closed batches in a currency that moved money, settled on or before a date, whose
   * deposit no statement line matched and that no expectation records yet.
   */
  public List<Batch> undepositedBatches(UUID ledgerId, String currency, LocalDate onOrBefore) {
    return jdbc.sql(
            "SELECT b.id, b.integration_id, g.code, b.currency, b.settlement_date, b.status,"
                + " b.net_minor FROM ledger.settlement_batches_view b"
                + " JOIN ledger.processor_integrations_view g ON g.id = b.integration_id"
                + " WHERE b.ledger_id = :ledger AND b.currency = :currency"
                + " AND b.status = 'CLOSED' AND b.net_minor <> 0"
                + " AND b.settlement_date <= :date"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects s"
                + "                 WHERE s.subject_type = 'SETTLEMENT_BATCH'"
                + "                   AND s.subject_id = b.id)"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.reconciliation_expectations x"
                + "                 WHERE x.subject_type = 'BATCH_DEPOSIT' AND x.subject_id = b.id)"
                + " ORDER BY b.settlement_date, b.id")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .param("date", onOrBefore)
        .query(ReferenceRepository::batch)
        .list();
  }

  public Optional<PayoutRef> payout(UUID payoutId) {
    return jdbc.sql(
            "SELECT id, ledger_id, currency, status, amount_minor, payout_date, payout_file_id,"
                + " return_reason FROM ledger.payouts_view WHERE id = :id")
        .param("id", payoutId)
        .query(ReferenceRepository::payout)
        .optional();
  }

  public List<PayoutRef> payoutsOfFile(UUID payoutFileId) {
    return jdbc.sql(
            "SELECT id, ledger_id, currency, status, amount_minor, payout_date, payout_file_id,"
                + " return_reason FROM ledger.payouts_view WHERE payout_file_id = :file"
                + " ORDER BY id")
        .param("file", payoutFileId)
        .query(ReferenceRepository::payout)
        .list();
  }

  /**
   * The ledger's PAID payouts in a currency dated on or before a date whose debit no statement line
   * matched and that no expectation records yet.
   */
  public List<PayoutRef> unclearedPayouts(UUID ledgerId, String currency, LocalDate onOrBefore) {
    return jdbc.sql(
            "SELECT p.id, p.ledger_id, p.currency, p.status, p.amount_minor, p.payout_date,"
                + " p.payout_file_id, p.return_reason FROM ledger.payouts_view p"
                + " WHERE p.ledger_id = :ledger AND p.currency = :currency AND p.status = 'PAID'"
                + " AND p.payout_date <= :date"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects s"
                + "                 WHERE s.subject_type = 'PAYOUT'"
                + "                   AND s.subject_id = p.id)"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.reconciliation_expectations x"
                + "                 WHERE x.subject_type = 'PAYOUT_DEBIT' AND x.subject_id = p.id)"
                + " ORDER BY p.payout_date, p.id")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .param("date", onOrBefore)
        .query(ReferenceRepository::payout)
        .list();
  }

  public Optional<PayoutFileRef> payoutFile(UUID payoutFileId) {
    return jdbc.sql(
            "SELECT id, ledger_id, currency, payout_date FROM ledger.payout_files_view"
                + " WHERE id = :id")
        .param("id", payoutFileId)
        .query((rs, row) ->
            new PayoutFileRef(
                rs.getObject("id", UUID.class),
                rs.getObject("ledger_id", UUID.class),
                rs.getString("currency"),
                rs.getObject("payout_date", LocalDate.class)))
        .optional();
  }

  /**
   * What an unmatched bank statement line may stand for: the ledger's closed batches in the
   * currency that moved money and the PAID payouts, expected between {@code from} and {@code to},
   * whose deposit or debit no line matched and that no line booked with another amount or in parts.
   * A batch's amount is its net; a payout's is its debit.
   */
  public List<CandidateMatching.Subject> statementSubjects(
      UUID ledgerId, String currency, LocalDate from, LocalDate to) {
    return jdbc.sql(
            "SELECT 'SETTLEMENT_BATCH' AS kind, b.id, g.code, b.net_minor AS amount,"
                + " b.settlement_date AS expected_on FROM ledger.settlement_batches_view b"
                + " JOIN ledger.processor_integrations_view g ON g.id = b.integration_id"
                + " WHERE b.ledger_id = :ledger AND b.currency = :currency"
                + " AND b.status = 'CLOSED' AND b.net_minor <> 0"
                + " AND b.settlement_date BETWEEN :from AND :to"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects s"
                + "                 WHERE s.subject_type = 'SETTLEMENT_BATCH'"
                + "                   AND s.subject_id = b.id)"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.reconciliation_expectations x"
                + "   JOIN ledger.reconciliation_breaks k ON k.id = x.break_id"
                + "   WHERE x.subject_type = 'BATCH_DEPOSIT' AND x.subject_id = b.id"
                + "   AND k.kind IN ('DEPOSIT_AMOUNT_MISMATCH', 'DEPOSIT_SPLIT'))"
                + " UNION ALL"
                + " SELECT 'PAYOUT', p.id, NULL, -p.amount_minor, p.payout_date"
                + " FROM ledger.payouts_view p"
                + " WHERE p.ledger_id = :ledger AND p.currency = :currency AND p.status = 'PAID'"
                + " AND p.payout_date BETWEEN :from AND :to"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects s"
                + "                 WHERE s.subject_type = 'PAYOUT'"
                + "                   AND s.subject_id = p.id)"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.reconciliation_expectations x"
                + "   JOIN ledger.reconciliation_breaks k ON k.id = x.break_id"
                + "   WHERE x.subject_type = 'PAYOUT_DEBIT' AND x.subject_id = p.id"
                + "   AND k.kind = 'PAYOUT_AMOUNT_MISMATCH')"
                + " ORDER BY 1, 5, 2")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .param("from", from)
        .param("to", to)
        .query((rs, row) ->
            new CandidateMatching.Subject(
                SubjectType.valueOf(rs.getString("kind")),
                rs.getObject("id", UUID.class),
                Sql.text(rs, "code"),
                rs.getLong("amount"),
                0,
                rs.getObject("expected_on", LocalDate.class)))
        .list();
  }

  /**
   * The items of the ledger's closed batches of an integration and currency, settled between {@code
   * from} and {@code to}, that no report line claims.
   */
  public List<ExpectedItem> unclaimedItems(
      UUID ledgerId, String integrationCode, String currency, LocalDate from, LocalDate to) {
    return jdbc.sql(
            ITEM
                + " JOIN ledger.processor_integrations_view g ON g.id = b.integration_id"
                + " WHERE b.ledger_id = :ledger AND g.code = :code AND b.currency = :currency"
                + " AND b.settlement_date BETWEEN :from AND :to"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.settlement_report_lines l"
                + "                 WHERE l.matched_item_id = i.id)"
                + " ORDER BY b.settlement_date, i.id")
        .param("ledger", ledgerId)
        .param("code", integrationCode)
        .param("currency", currency)
        .param("from", from)
        .param("to", to)
        .query(ReferenceRepository::item)
        .list();
  }

  /** The posted balance of the ledger's bank cash account in a currency, debit-positive. */
  public OptionalLong bankCash(UUID ledgerId, String currency) {
    return jdbc.sql(
            "SELECT posted_minor FROM ledger.account_balances_view WHERE ledger_id = :ledger"
                + " AND currency = :currency AND system_role = 'BANK_CASH'")
        .param("ledger", ledgerId)
        .param("currency", currency)
        .query((rs, row) -> rs.getLong(1))
        .optional()
        .map(OptionalLong::of)
        .orElse(OptionalLong.empty());
  }

  private static ExpectedItem item(ResultSet rs, int row) throws SQLException {
    return new ExpectedItem(
        rs.getObject("id", UUID.class),
        rs.getObject("batch_id", UUID.class),
        rs.getString("currency"),
        rs.getObject("settlement_date", LocalDate.class),
        rs.getLong("gross_minor"),
        rs.getLong("processor_fee_minor"),
        rs.getLong("net_minor"));
  }

  private static Batch batch(ResultSet rs, int row) throws SQLException {
    return new Batch(
        rs.getObject(1, UUID.class),
        rs.getObject(2, UUID.class),
        rs.getString(3),
        rs.getString(4),
        rs.getObject(5, LocalDate.class),
        rs.getString(6),
        rs.getLong(7));
  }

  private static PayoutRef payout(ResultSet rs, int row) throws SQLException {
    return new PayoutRef(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        rs.getString("currency"),
        rs.getString("status"),
        rs.getLong("amount_minor"),
        rs.getObject("payout_date", LocalDate.class),
        Sql.uuid(rs, "payout_file_id"),
        Sql.text(rs, "return_reason"));
  }
}
