package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionStatus;
import java.time.Instant;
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
      Instant effectiveAt) {
    return jdbc.sql(
            "INSERT INTO ledger.ledger_transactions (id, ledger_id, status, description,"
                + " effective_at) VALUES (:id, :ledgerId, :status, :description, :effectiveAt)"
                + " RETURNING booking_seq")
        .param("id", id.value())
        .param("ledgerId", ledgerId.value())
        .param("status", status.name())
        .param("description", description)
        .param("effectiveAt", SqlTime.toSql(effectiveAt))
        .query(Long.class)
        .single();
  }

  /**
   * Runs deferred constraint triggers now instead of at commit, so a violation surfaces inside the
   * transactional method where it can be translated, rather than from the commit call.
   */
  public void checkDeferredConstraints() {
    jdbc.sql("SET CONSTRAINTS ALL IMMEDIATE").update();
  }
}
