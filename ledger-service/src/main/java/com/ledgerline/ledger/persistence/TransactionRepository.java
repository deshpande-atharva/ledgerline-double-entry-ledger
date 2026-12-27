package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryStatus;
import com.ledgerline.ledger.domain.LedgerEntry;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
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

  /** The fields of a new transaction header. */
  public record NewTransaction(
      TransactionId id,
      LedgerId ledgerId,
      TransactionStatus status,
      TransactionKind kind,
      String description,
      Instant effectiveAt,
      PrincipalId createdBy,
      String externalReference,
      String metadataJson,
      TransactionId reversesTransactionId,
      TransactionId adjustsTransactionId,
      String reason,
      UUID approvalRequestId) {}

  /** Inserts a transaction header and returns its booking sequence number. */
  public long insert(NewTransaction t) {
    return jdbc.sql(
            "INSERT INTO ledger.ledger_transactions (id, ledger_id, status, kind, description,"
                + " effective_at, created_by_api_key_id, external_reference, metadata,"
                + " reverses_transaction_id, adjusts_transaction_id, reason, approval_request_id)"
                + " VALUES (:id, :ledgerId, :status, :kind, :description, :effectiveAt, :createdBy,"
                + " :externalReference, CAST(:metadata AS jsonb), :reverses, :adjusts, :reason,"
                + " :approvalRequestId)"
                + " RETURNING booking_seq")
        .param("id", t.id().value())
        .param("ledgerId", t.ledgerId().value())
        .param("status", t.status().name())
        .param("kind", t.kind().name())
        .param("description", t.description())
        .param("effectiveAt", SqlTime.toSql(t.effectiveAt()))
        .param("createdBy", t.createdBy().value())
        .param("externalReference", t.externalReference())
        .param("metadata", t.metadataJson())
        .param("reverses", uuid(t.reversesTransactionId()))
        .param("adjusts", uuid(t.adjustsTransactionId()))
        .param("reason", t.reason())
        .param("approvalRequestId", t.approvalRequestId())
        .query(Long.class)
        .single();
  }

  /** The reversal of a transaction, if it has been reversed. */
  /**
   * Serializes reversals of one target for the rest of the transaction. A concurrent reverser waits
   * here, before it locks any period or balance, and then sees the committed reversal.
   */
  public void lockReversalsOf(TransactionId target) {
    jdbc.sql("SELECT pg_advisory_xact_lock(hashtextextended(:key, 0))")
        .param("key", "ledgerline.reversal:" + target.value())
        .query((rs, n) -> 1)
        .single();
  }

  public Optional<TransactionId> findReversalOf(TransactionId target) {
    return jdbc.sql(
            "SELECT id FROM ledger.ledger_transactions WHERE reverses_transaction_id = :target")
        .param("target", target.value())
        .query((rs, n) -> TransactionId.of(rs.getObject("id", UUID.class)))
        .optional();
  }

  public Optional<LedgerId> ledgerOf(TransactionId id) {
    return jdbc.sql("SELECT ledger_id FROM ledger.ledger_transactions WHERE id = :id")
        .param("id", id.value())
        .query((rs, n) -> LedgerId.of(rs.getObject("ledger_id", UUID.class)))
        .optional();
  }

  private static UUID uuid(TransactionId id) {
    return id == null ? null : id.value();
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
            "SELECT id, ledger_id, status, kind, description, external_reference,"
                + " metadata::text AS metadata, effective_at, created_at, booking_seq,"
                + " created_by_api_key_id, reverses_transaction_id, adjusts_transaction_id, reason"
                + " FROM ledger.ledger_transactions WHERE id = :id")
        .param("id", id.value())
        .query((rs, n) ->
            new LedgerTransaction(
                TransactionId.of(rs.getObject("id", UUID.class)),
                LedgerId.of(rs.getObject("ledger_id", UUID.class)),
                TransactionStatus.valueOf(rs.getString("status")),
                TransactionKind.valueOf(rs.getString("kind")),
                rs.getString("description"),
                rs.getString("external_reference"),
                rs.getString("metadata"),
                SqlTime.instant(rs, "effective_at"),
                SqlTime.instant(rs, "created_at"),
                rs.getLong("booking_seq"),
                PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
                optionalId(rs, "reverses_transaction_id"),
                optionalId(rs, "adjusts_transaction_id"),
                Optional.ofNullable(rs.getString("reason")),
                entries))
        .optional();
  }

  private static Optional<TransactionId> optionalId(ResultSet rs, String column)
      throws SQLException {
    UUID value = rs.getObject(column, UUID.class);
    return value == null ? Optional.empty() : Optional.of(TransactionId.of(value));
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
   * Returns the balancing triggers to deferred mode, so that a further transaction written in the
   * same database transaction is checked once all its entries exist rather than entry by entry.
   */
  public void deferBalancingConstraints() {
    jdbc.sql(
            "SET CONSTRAINTS ledger.entries_transaction_balanced,"
                + " ledger.ledger_transactions_has_entries DEFERRED")
        .update();
  }

  /**
   * Runs the deferred balancing triggers now instead of at commit, so a violation surfaces inside
   * the transactional method where it can be translated. Other deferred checks, such as idempotency
   * key completion and the hold and reversal links, stay deferred.
   */
  public void checkDeferredConstraints() {
    jdbc.sql(
            "SET CONSTRAINTS ledger.entries_transaction_balanced,"
                + " ledger.ledger_transactions_has_entries IMMEDIATE")
        .update();
  }

  /**
   * Runs the deferred protected-adjustment trigger now for an adjustment written without an
   * approval, so its rejection surfaces where it can be translated, then defers it again for any
   * later write in the same transaction (an approved adjustment is checked at commit, once its
   * approval records the execution).
   */
  public void checkUnapprovedAdjustment() {
    jdbc.sql("SET CONSTRAINTS ledger.ledger_transactions_protected_adjustment IMMEDIATE").update();
    jdbc.sql("SET CONSTRAINTS ledger.ledger_transactions_protected_adjustment DEFERRED").update();
  }

  /**
   * Runs the deferred hold and reversal consistency triggers now. Call once the hold row and every
   * transaction of the operation have been written; checks queued earlier in the transaction run
   * immediately, and later statements are checked as they execute.
   */
  public void checkLinkConstraints() {
    jdbc.sql(
            "SET CONSTRAINTS ledger.ledger_transactions_reversal_mirrors_target,"
                + " ledger.holds_consistent_with_transactions,"
                + " ledger.ledger_transactions_hold_linked,"
                + " ledger.entries_linked_transaction_consistent IMMEDIATE")
        .update();
  }

  /**
   * Runs the deferred FX conversion triggers now. Call once the conversion transaction, its entries
   * and its conversion record have been written.
   */
  public void checkFxConstraints() {
    jdbc.sql(
            "SET CONSTRAINTS ledger.fx_conversions_consistent_with_transaction,"
                + " ledger.ledger_transactions_fx_conversion_recorded,"
                + " ledger.entries_linked_transaction_consistent IMMEDIATE")
        .update();
  }
}
