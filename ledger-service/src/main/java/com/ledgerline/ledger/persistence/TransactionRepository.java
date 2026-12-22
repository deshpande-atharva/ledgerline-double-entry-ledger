package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryStatus;
import com.ledgerline.ledger.domain.LedgerEntry;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class TransactionRepository {

  private final JdbcClient jdbc;

  TransactionRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Inserts a transaction header and returns its booking sequence number. */
  public long insert(
      TransactionId id,
      LedgerId ledgerId,
      TransactionStatus status,
      String description,
      Instant effectiveAt,
      PrincipalId createdBy,
      String externalReference,
      String metadataJson) {
    return jdbc.sql(
            "INSERT INTO ledger.ledger_transactions (id, ledger_id, status, description,"
                + " effective_at, created_by_api_key_id, external_reference, metadata)"
                + " VALUES (:id, :ledgerId, :status, :description, :effectiveAt, :createdBy,"
                + " :externalReference, CAST(:metadata AS jsonb))"
                + " RETURNING booking_seq")
        .param("id", id.value())
        .param("ledgerId", ledgerId.value())
        .param("status", status.name())
        .param("description", description)
        .param("effectiveAt", SqlTime.toSql(effectiveAt))
        .param("createdBy", createdBy.value())
        .param("externalReference", externalReference)
        .param("metadata", metadataJson)
        .query(Long.class)
        .single();
  }

  public Optional<LedgerTransaction> find(TransactionId id) {
    List<LedgerEntry> entries =
        jdbc.sql(
                "SELECT transaction_id, account_id, direction, amount_minor, currency, status,"
                    + " account_version, effective_at"
                    + " FROM ledger.entries WHERE transaction_id = :id"
                    + " ORDER BY account_id, account_version")
            .param("id", id.value())
            .query(TransactionRepository::mapEntry)
            .list();
    return jdbc.sql(
            "SELECT id, ledger_id, status, description, external_reference, metadata::text AS"
                + " metadata, effective_at, created_at, booking_seq, created_by_api_key_id"
                + " FROM ledger.ledger_transactions WHERE id = :id")
        .param("id", id.value())
        .query((rs, n) ->
            new LedgerTransaction(
                TransactionId.of(rs.getObject("id", UUID.class)),
                LedgerId.of(rs.getObject("ledger_id", UUID.class)),
                TransactionStatus.valueOf(rs.getString("status")),
                rs.getString("description"),
                rs.getString("external_reference"),
                rs.getString("metadata"),
                SqlTime.instant(rs, "effective_at"),
                SqlTime.instant(rs, "created_at"),
                rs.getLong("booking_seq"),
                PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
                entries))
        .optional();
  }

  static LedgerEntry mapEntry(ResultSet rs, int rowNum) throws SQLException {
    return new LedgerEntry(
        TransactionId.of(rs.getObject("transaction_id", UUID.class)),
        AccountId.of(rs.getObject("account_id", UUID.class)),
        Direction.valueOf(rs.getString("direction")),
        Money.of(rs.getLong("amount_minor"), CurrencyCode.of(rs.getString("currency"))),
        EntryStatus.valueOf(rs.getString("status")),
        rs.getLong("account_version"),
        SqlTime.instant(rs, "effective_at"));
  }

  /**
   * Runs the deferred balancing triggers now instead of at commit, so a violation surfaces inside
   * the transactional method where it can be translated. Other deferred checks, such as idempotency
   * key completion, stay deferred to commit.
   */
  public void checkDeferredConstraints() {
    jdbc.sql(
            "SET CONSTRAINTS ledger.entries_transaction_balanced,"
                + " ledger.ledger_transactions_has_entries IMMEDIATE")
        .update();
  }
}
