package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.DiscardedEntry;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.HoldState;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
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
public class HoldRepository {

  private static final String COLUMNS =
      "id, ledger_id, authorization_transaction_id, source_account_id, destination_account_id,"
          + " currency, authorized_amount_minor, state, captured_amount_minor,"
          + " capture_transaction_id, expires_at, created_by_api_key_id, closed_by_api_key_id,"
          + " created_at, closed_at, managed_by";

  /**
   * Authorized holds past their expiry time that no payment manages, oldest first, locked for
   * update. A payment's hold expires with its payment, never on its own. Holds locked by a
   * concurrent capture, release or expiry are skipped rather than waited for; once that transaction
   * commits they are no longer authorized, and if it rolls back the next run picks them up.
   */
  static final String LOCK_EXPIRABLE =
      "SELECT "
          + COLUMNS
          + " FROM ledger.holds"
          + " WHERE state = 'AUTHORIZED' AND expires_at <= :asOf AND managed_by IS NULL"
          + " ORDER BY expires_at, id"
          + " LIMIT :limit"
          + " FOR UPDATE SKIP LOCKED";

  private final JdbcClient jdbc;

  HoldRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public void insert(
      HoldId id,
      LedgerId ledgerId,
      TransactionId authorizationTransactionId,
      AccountId source,
      AccountId destination,
      Money amount,
      Instant expiresAt,
      PrincipalId createdBy,
      boolean managedByPayments) {
    jdbc.sql(
            "INSERT INTO ledger.holds (id, ledger_id, authorization_transaction_id,"
                + " source_account_id, destination_account_id, currency, authorized_amount_minor,"
                + " state, expires_at, created_by_api_key_id, managed_by)"
                + " VALUES (:id, :ledgerId, :authorization, :source, :destination, :currency,"
                + " :amount, 'AUTHORIZED', :expiresAt, :createdBy, :managedBy)")
        .param("id", id.value())
        .param("ledgerId", ledgerId.value())
        .param("authorization", authorizationTransactionId.value())
        .param("source", source.value())
        .param("destination", destination.value())
        .param("currency", amount.currency().value())
        .param("amount", amount.amountMinor())
        .param("expiresAt", SqlTime.toSql(expiresAt))
        .param("createdBy", createdBy.value())
        .param("managedBy", managedByPayments ? "PAYMENTS" : null)
        .update();
  }

  public Optional<Hold> find(HoldId id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.holds WHERE id = :id")
        .param("id", id.value())
        .query(HoldRepository::map)
        .optional();
  }

  public Optional<Hold> lockForUpdate(HoldId id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.holds WHERE id = :id FOR UPDATE")
        .param("id", id.value())
        .query(HoldRepository::map)
        .optional();
  }

  public List<Hold> lockExpirable(Instant asOf, int limit) {
    return jdbc.sql(LOCK_EXPIRABLE)
        .param("asOf", SqlTime.toSql(asOf))
        .param("limit", limit)
        .query(HoldRepository::map)
        .list();
  }

  /** Moves a locked, authorized hold to a terminal state. */
  public void close(
      HoldId id,
      HoldState state,
      Long capturedAmountMinor,
      TransactionId captureTransactionId,
      PrincipalId closedBy) {
    int updated =
        jdbc.sql(
                "UPDATE ledger.holds SET state = :state, captured_amount_minor = :captured,"
                    + " capture_transaction_id = :capture, closed_by_api_key_id = :closedBy,"
                    + " closed_at = now()"
                    + " WHERE id = :id AND state = 'AUTHORIZED'")
            .param("id", id.value())
            .param("state", state.name())
            .param("captured", capturedAmountMinor)
            .param("capture", captureTransactionId == null ? null : captureTransactionId.value())
            .param("closedBy", closedBy.value())
            .update();
    if (updated != 1) {
      throw new IllegalStateException("Hold " + id + " was not authorized and locked");
    }
  }

  /**
   * Archives a pending hold authorization and discards its entries, through the database function
   * that holds the only right to change those statuses. Returns the discarded entries.
   */
  public List<DiscardedEntry> archiveAuthorization(TransactionId authorizationTransactionId) {
    return jdbc.sql(
            "SELECT discarded_account_id, discarded_direction, discarded_amount_minor"
                + " FROM ledger.archive_hold_authorization(:id)")
        .param("id", authorizationTransactionId.value())
        .query((rs, n) ->
            new DiscardedEntry(
                AccountId.of(rs.getObject("discarded_account_id", UUID.class)),
                Direction.valueOf(rs.getString("discarded_direction")),
                rs.getLong("discarded_amount_minor")))
        .list();
  }

  private static Hold map(ResultSet rs, int rowNum) throws SQLException {
    CurrencyCode currency = CurrencyCode.of(rs.getString("currency"));
    long captured = rs.getLong("captured_amount_minor");
    boolean hasCapture = !rs.wasNull();
    UUID captureTransaction = rs.getObject("capture_transaction_id", UUID.class);
    UUID closedBy = rs.getObject("closed_by_api_key_id", UUID.class);
    return new Hold(
        HoldId.of(rs.getObject("id", UUID.class)),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        TransactionId.of(rs.getObject("authorization_transaction_id", UUID.class)),
        AccountId.of(rs.getObject("source_account_id", UUID.class)),
        AccountId.of(rs.getObject("destination_account_id", UUID.class)),
        Money.of(rs.getLong("authorized_amount_minor"), currency),
        HoldState.valueOf(rs.getString("state")),
        hasCapture ? Optional.of(Money.of(captured, currency)) : Optional.empty(),
        Optional.ofNullable(captureTransaction).map(TransactionId::of),
        SqlTime.instant(rs, "expires_at"),
        PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
        Optional.ofNullable(closedBy).map(PrincipalId::of),
        SqlTime.instant(rs, "created_at"),
        SqlTime.optionalInstant(rs, "closed_at"),
        "PAYMENTS".equals(rs.getString("managed_by")));
  }
}
