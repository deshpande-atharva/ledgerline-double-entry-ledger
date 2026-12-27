package com.ledgerline.reconciliation.persistence;

import com.ledgerline.reconciliation.domain.RuleSet;
import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Expected items a reconciled file did not contain: a settlement item, a batch deposit or a payout
 * debit. Each is PENDING until it is accounted for (CLEARED) or the grace period ends (BREAK).
 */
@Repository
public class ExpectationRepository {

  private final JdbcClient jdbc;

  ExpectationRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** The kinds of expectation. */
  public enum Type {
    SETTLEMENT_ITEM,
    BATCH_DEPOSIT,
    PAYOUT_DEBIT
  }

  /** A pending expectation. */
  public record Pending(
      Type type,
      UUID subjectId,
      String currency,
      String source,
      UUID fileId,
      LocalDate expectedOn,
      long expectedMinor) {}

  public void insertIfAbsent(
      Type type,
      UUID subjectId,
      UUID ledgerId,
      String currency,
      String source,
      UUID fileId,
      LocalDate expectedOn,
      long expectedMinor,
      Instant at) {
    jdbc.sql(
            "INSERT INTO ledger.reconciliation_expectations (subject_type, subject_id, ledger_id,"
                + " currency, source, file_id, expected_on, expected_minor, created_at,"
                + " updated_at, rule_set_version) VALUES (:type, :subject, :ledger, :currency,"
                + " :source, :file, :on, :minor, :at, :at, :rules) ON CONFLICT DO NOTHING")
        .param("rules", RuleSet.VERSION)
        .param("type", type.name())
        .param("subject", subjectId)
        .param("ledger", ledgerId)
        .param("currency", currency)
        .param("source", source)
        .param("file", fileId)
        .param("on", expectedOn)
        .param("minor", expectedMinor)
        .param("at", Sql.ts(at))
        .update();
  }

  /** Clears a pending expectation; true when there was one. */
  public boolean clear(Type type, UUID subjectId, Instant at) {
    return jdbc.sql(
                "UPDATE ledger.reconciliation_expectations SET status = 'CLEARED',"
                    + " updated_at = :at WHERE subject_type = :type AND subject_id = :subject"
                    + " AND status = 'PENDING'")
            .param("type", type.name())
            .param("subject", subjectId)
            .param("at", Sql.ts(at))
            .update()
        == 1;
  }

  public void markBreak(Type type, UUID subjectId, UUID breakId, Instant at) {
    jdbc.sql(
            "UPDATE ledger.reconciliation_expectations SET status = 'BREAK', break_id = :break,"
                + " updated_at = :at WHERE subject_type = :type AND subject_id = :subject"
                + " AND status = 'PENDING'")
        .param("type", type.name())
        .param("subject", subjectId)
        .param("break", breakId)
        .param("at", Sql.ts(at))
        .update();
  }

  /**
   * The pending expectations of a ledger, type and currency (and source, when given) expected on or
   * before a date, locked in order.
   */
  public List<Pending> lockDue(
      UUID ledgerId, Type type, String currency, Optional<String> source, LocalDate onOrBefore) {
    return jdbc.sql(
            "SELECT subject_type, subject_id, currency, source, file_id, expected_on,"
                + " expected_minor FROM ledger.reconciliation_expectations"
                + " WHERE ledger_id = :ledger AND subject_type = :type AND currency = :currency"
                + " AND (CAST(:source AS text) IS NULL OR source = :source)"
                + " AND status = 'PENDING' AND expected_on <= :date"
                + " ORDER BY expected_on, subject_id FOR UPDATE")
        .param("ledger", ledgerId)
        .param("type", type.name())
        .param("currency", currency)
        .param("source", source.orElse(null))
        .param("date", onOrBefore)
        .query((rs, row) ->
            new Pending(
                Type.valueOf(rs.getString(1)),
                rs.getObject(2, UUID.class),
                rs.getString(3),
                rs.getString(4),
                rs.getObject(5, UUID.class),
                rs.getObject(6, LocalDate.class),
                rs.getLong(7)))
        .list();
  }

  public boolean pending(Type type, UUID subjectId) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.reconciliation_expectations"
                + " WHERE subject_type = :type AND subject_id = :subject AND status = 'PENDING')")
        .param("type", type.name())
        .param("subject", subjectId)
        .query(Boolean.class)
        .single();
  }
}
