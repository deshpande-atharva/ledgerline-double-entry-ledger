package com.ledgerline.reconciliation.persistence;

import com.ledgerline.reconciliation.domain.ParsedFile;
import com.ledgerline.reconciliation.domain.ReportLineClass;
import com.ledgerline.reconciliation.domain.RuleSet;
import com.ledgerline.reconciliation.domain.StatementLineClass;
import com.ledgerline.reconciliation.domain.StatusLineClass;
import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * The staged lines of inbound files, one table per file kind. Lines are inserted unclassified while
 * their file is RECEIVED and classified once while it is PARSED; the database refuses any other
 * change and every delete.
 */
@Repository
public class StagedLineRepository {

  private final JdbcClient jdbc;

  StagedLineRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** A staged line with its id. */
  public record Staged<L extends ParsedFile.Line>(UUID id, L line) {}

  public void insert(UUID fileId, List<? extends ParsedFile.Line> lines) {
    for (ParsedFile.Line line : lines) {
      switch (line) {
        case ParsedFile.ReportLine r ->
            jdbc.sql(
                    "INSERT INTO ledger.settlement_report_lines (id, file_id, line_no,"
                        + " settlement_date, batch_reference, processor_reference,"
                        + " merchant_reference, authorization_reference, operation, gross_minor,"
                        + " fee_minor, net_minor, currency, captured_at) VALUES (:id, :file,"
                        + " :no, :date, :batch, :processor, :merchant, :auth, :op, :gross, :fee,"
                        + " :net, :currency, :captured)")
                .param("id", UUID.randomUUID())
                .param("file", fileId)
                .param("no", r.lineNo())
                .param("date", r.settlementDate())
                .param("batch", r.batchReference())
                .param("processor", r.processorReference())
                .param("merchant", r.merchantReference())
                .param("auth", r.authorizationReference())
                .param("op", r.operation())
                .param("gross", r.grossMinor())
                .param("fee", r.feeMinor())
                .param("net", r.netMinor())
                .param("currency", r.currency())
                .param("captured", Sql.ts(r.capturedAt()))
                .update();
        case ParsedFile.StatusLine s ->
            jdbc.sql(
                    "INSERT INTO ledger.payout_status_lines (id, file_id, line_no, payout_id,"
                        + " status, amount_minor, return_reason) VALUES (:id, :file, :no,"
                        + " :payout, :status, :amount, :reason)")
                .param("id", UUID.randomUUID())
                .param("file", fileId)
                .param("no", s.lineNo())
                .param("payout", s.payoutId())
                .param("status", s.status())
                .param("amount", s.amountMinor())
                .param("reason", s.returnReason().orElse(null))
                .update();
        case ParsedFile.StatementLine b ->
            jdbc.sql(
                    "INSERT INTO ledger.bank_statement_lines (id, file_id, line_no, value_date,"
                        + " bank_reference, description, amount_minor, counterparty_reference)"
                        + " VALUES (:id, :file, :no, :date, :ref, :description, :amount,"
                        + " :counterparty)")
                .param("id", UUID.randomUUID())
                .param("file", fileId)
                .param("no", b.lineNo())
                .param("date", b.valueDate())
                .param("ref", b.bankReference())
                .param("description", b.description())
                .param("amount", b.amountMinor())
                .param("counterparty", b.counterpartyReference())
                .update();
      }
    }
  }

  public List<Staged<ParsedFile.ReportLine>> reportLines(UUID fileId) {
    return jdbc.sql(
            "SELECT id, line_no, settlement_date, batch_reference, processor_reference,"
                + " merchant_reference, authorization_reference, operation, gross_minor,"
                + " fee_minor, net_minor, currency, captured_at"
                + " FROM ledger.settlement_report_lines WHERE file_id = :file ORDER BY line_no")
        .param("file", fileId)
        .query((rs, row) ->
            new Staged<>(
                rs.getObject("id", UUID.class),
                new ParsedFile.ReportLine(
                    rs.getInt("line_no"),
                    rs.getObject("settlement_date", LocalDate.class),
                    rs.getString("batch_reference"),
                    rs.getString("processor_reference"),
                    rs.getString("merchant_reference"),
                    rs.getString("authorization_reference"),
                    rs.getString("operation"),
                    rs.getLong("gross_minor"),
                    rs.getLong("fee_minor"),
                    rs.getLong("net_minor"),
                    rs.getString("currency"),
                    Sql.instant(rs, "captured_at"))))
        .list();
  }

  public List<Staged<ParsedFile.StatusLine>> statusLines(UUID fileId) {
    return jdbc.sql(
            "SELECT id, line_no, payout_id, status, amount_minor, return_reason"
                + " FROM ledger.payout_status_lines WHERE file_id = :file ORDER BY line_no")
        .param("file", fileId)
        .query((rs, row) ->
            new Staged<>(
                rs.getObject("id", UUID.class),
                new ParsedFile.StatusLine(
                    rs.getInt("line_no"),
                    rs.getObject("payout_id", UUID.class),
                    rs.getString("status"),
                    rs.getLong("amount_minor"),
                    Sql.text(rs, "return_reason"))))
        .list();
  }

  public List<Staged<ParsedFile.StatementLine>> statementLines(UUID fileId) {
    return jdbc.sql(
            "SELECT id, line_no, value_date, bank_reference, description, amount_minor,"
                + " counterparty_reference FROM ledger.bank_statement_lines WHERE file_id = :file"
                + " ORDER BY line_no")
        .param("file", fileId)
        .query((rs, row) ->
            new Staged<>(
                rs.getObject("id", UUID.class),
                new ParsedFile.StatementLine(
                    rs.getInt("line_no"),
                    rs.getObject("value_date", LocalDate.class),
                    rs.getString("bank_reference"),
                    rs.getString("description"),
                    rs.getLong("amount_minor"),
                    rs.getString("counterparty_reference"))))
        .list();
  }

  public void classifyReportLine(
      UUID lineId, ReportLineClass classification, Optional<UUID> itemId, Instant at) {
    jdbc.sql(
            "UPDATE ledger.settlement_report_lines SET classification = :class,"
                + " matched_item_id = :item, classified_at = :at, rule_set_version = :rules"
                + " WHERE id = :id")
        .param("rules", RuleSet.VERSION)
        .param("id", lineId)
        .param("class", classification.name())
        .param("item", itemId.orElse(null))
        .param("at", Sql.ts(at))
        .update();
  }

  public void classifyStatusLine(UUID lineId, StatusLineClass classification, Instant at) {
    jdbc.sql(
            "UPDATE ledger.payout_status_lines SET classification = :class, classified_at = :at,"
                + " rule_set_version = :rules WHERE id = :id")
        .param("rules", RuleSet.VERSION)
        .param("id", lineId)
        .param("class", classification.name())
        .param("at", Sql.ts(at))
        .update();
  }

  public void classifyStatementLine(
      UUID lineId,
      StatementLineClass classification,
      Optional<UUID> batchId,
      Optional<UUID> payoutId,
      Optional<UUID> transactionId,
      boolean late,
      Instant at) {
    jdbc.sql(
            "UPDATE ledger.bank_statement_lines SET classification = :class,"
                + " matched_batch_id = :batch, matched_payout_id = :payout,"
                + " transaction_id = :txn, late = :late, classified_at = :at,"
                + " rule_set_version = :rules WHERE id = :id")
        .param("rules", RuleSet.VERSION)
        .param("id", lineId)
        .param("class", classification.name())
        .param("batch", batchId.orElse(null))
        .param("payout", payoutId.orElse(null))
        .param("txn", transactionId.orElse(null))
        .param("late", late)
        .param("at", Sql.ts(at))
        .update();
  }

  /**
   * Matches an AMBIGUOUS_MATCH statement line manually, as the effect of the approval request
   * {@code approvalId}. Keeps the rule set version that classified the line.
   */
  public void matchStatementLineManually(
      UUID lineId,
      StatementLineClass classification,
      Optional<UUID> batchId,
      Optional<UUID> payoutId,
      UUID transactionId,
      boolean late,
      UUID approvalId,
      Instant at) {
    jdbc.sql(
            "UPDATE ledger.bank_statement_lines SET classification = :class,"
                + " matched_batch_id = :batch, matched_payout_id = :payout,"
                + " transaction_id = :txn, late = :late, classified_at = :at,"
                + " manual_approval_id = :approval"
                + " WHERE id = :id AND classification = 'AMBIGUOUS_MATCH'")
        .param("id", lineId)
        .param("class", classification.name())
        .param("batch", batchId.orElse(null))
        .param("payout", payoutId.orElse(null))
        .param("txn", transactionId)
        .param("late", late)
        .param("approval", approvalId)
        .param("at", Sql.ts(at))
        .update();
  }

  /** Whether a report line already claims this settlement item. */
  public boolean itemClaimed(UUID itemId) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.settlement_report_lines"
                + " WHERE matched_item_id = :item)")
        .param("item", itemId)
        .query(Boolean.class)
        .single();
  }

  /** The ids of the items of these batches that no report line claims. */
  public List<UUID> unclaimedItems(List<UUID> itemIds) {
    if (itemIds.isEmpty()) {
      return List.of();
    }
    return jdbc.sql(
            "SELECT i FROM unnest(CAST(:items AS uuid[])) AS i WHERE NOT EXISTS"
                + " (SELECT 1 FROM ledger.settlement_report_lines l WHERE l.matched_item_id = i)"
                + " ORDER BY i")
        .param("items", itemIds.toArray(UUID[]::new))
        .query(UUID.class)
        .list();
  }

  /** Whether a line of another classified statement of the ledger has this bank reference. */
  public boolean bankReferenceSeen(UUID ledgerId, String bankReference, UUID exceptFile) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.bank_statement_lines l"
                + " JOIN ledger.inbound_files f ON f.id = l.file_id"
                + " WHERE f.ledger_id = :ledger AND l.bank_reference = :ref"
                + " AND l.file_id <> :file AND l.classification IS NOT NULL)")
        .param("ledger", ledgerId)
        .param("ref", bankReference)
        .param("file", exceptFile)
        .query(Boolean.class)
        .single();
  }

  /** A statement line with its file and current classification. */
  public record StoredStatementLine(
      UUID id, UUID fileId, Optional<String> classification, ParsedFile.StatementLine line) {}

  public Optional<StoredStatementLine> statementLine(UUID lineId) {
    return jdbc.sql(
            "SELECT id, file_id, classification, line_no, value_date, bank_reference, description,"
                + " amount_minor, counterparty_reference FROM ledger.bank_statement_lines"
                + " WHERE id = :id")
        .param("id", lineId)
        .query((rs, row) ->
            new StoredStatementLine(
                rs.getObject("id", UUID.class),
                rs.getObject("file_id", UUID.class),
                Sql.text(rs, "classification"),
                new ParsedFile.StatementLine(
                    rs.getInt("line_no"),
                    rs.getObject("value_date", LocalDate.class),
                    rs.getString("bank_reference"),
                    rs.getString("description"),
                    rs.getLong("amount_minor"),
                    rs.getString("counterparty_reference"))))
        .optional();
  }

  /** Records one subject of a statement line matched to several subjects. */
  public void recordLineSubject(UUID lineId, String subjectType, UUID subjectId, long amountMinor) {
    jdbc.sql(
            "INSERT INTO ledger.bank_statement_line_subjects"
                + " (line_id, subject_type, subject_id, amount_minor)"
                + " VALUES (:line, :type, :subject, :amount)")
        .param("line", lineId)
        .param("type", subjectType)
        .param("subject", subjectId)
        .param("amount", amountMinor)
        .update();
  }

  public boolean batchDeposited(UUID batchId) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects"
                + " WHERE subject_type = 'SETTLEMENT_BATCH' AND subject_id = :batch)")
        .param("batch", batchId)
        .query(Boolean.class)
        .single();
  }

  public boolean payoutCleared(UUID payoutId) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects"
                + " WHERE subject_type = 'PAYOUT' AND subject_id = :payout)")
        .param("payout", payoutId)
        .query(Boolean.class)
        .single();
  }

  /** Lines matched or posted per kind, for the metrics counter after a file. */
  public long matchedLines(UUID fileId) {
    return jdbc.sql(
            "SELECT (SELECT count(*) FROM ledger.settlement_report_lines"
                + "         WHERE file_id = :file AND classification = 'MATCHED')"
                + " + (SELECT count(*) FROM ledger.payout_status_lines"
                + "    WHERE file_id = :file AND classification IN ('APPLIED', 'ALREADY_RECORDED'))"
                + " + (SELECT count(*) FROM ledger.bank_statement_lines"
                + "    WHERE file_id = :file AND classification IN"
                + "    ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED', 'FEE_MATCHED'))")
        .param("file", fileId)
        .query(Long.class)
        .single();
  }
}
