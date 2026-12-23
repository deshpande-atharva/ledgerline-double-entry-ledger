package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountBalance;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.BalanceDifference;
import com.ledgerline.ledger.domain.BalanceSums;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.core.namedparam.SqlParameterSource;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class AccountBalanceRepository {

  private static final String COLUMNS =
      "account_id, posted_debits, posted_credits, pending_debits, pending_credits, version";

  /**
   * Locks the balance rows in ascending account id order, which every posting uses, so two postings
   * over overlapping accounts cannot each hold a lock the other is waiting for. The ordering must
   * come from the query: PostgreSQL locks rows as the sorted result is produced.
   */
  static final String LOCK_FOR_UPDATE =
      "SELECT "
          + COLUMNS
          + " FROM ledger.account_balances"
          + " WHERE account_id IN (:accountIds)"
          + " ORDER BY account_id"
          + " FOR UPDATE";

  private final JdbcClient jdbc;
  private final NamedParameterJdbcTemplate batch;

  AccountBalanceRepository(JdbcClient jdbc, NamedParameterJdbcTemplate batch) {
    this.jdbc = jdbc;
    this.batch = batch;
  }

  public void insertInitial(Account account) {
    jdbc.sql(
            "INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)"
                + " VALUES (:accountId, :normalBalance, :allowNegative)")
        .param("accountId", account.id().value())
        .param("normalBalance", account.normalBalance().name())
        .param("allowNegative", account.allowNegative())
        .update();
  }

  public Optional<AccountBalance> find(AccountId accountId) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.account_balances WHERE account_id = :accountId")
        .param("accountId", accountId.value())
        .query(AccountBalanceRepository::map)
        .optional();
  }

  /** Locks and returns the balance rows of the given accounts, keyed in lock order. */
  public Map<AccountId, AccountBalance> lockForUpdate(Collection<AccountId> accountIds) {
    Map<AccountId, AccountBalance> locked = new LinkedHashMap<>();
    jdbc.sql(LOCK_FOR_UPDATE)
        .param("accountIds", accountIds.stream().map(AccountId::value).toList())
        .query(AccountBalanceRepository::map)
        .list()
        .forEach(b -> locked.put(b.accountId(), b));
    if (locked.size() != accountIds.size()) {
      throw new IllegalStateException(
          "Expected " + accountIds.size() + " balance rows but locked " + locked.size());
    }
    return locked;
  }

  /**
   * Writes new balances for rows previously locked by {@link #lockForUpdate}. Each update is
   * conditional on the version that was locked, as a guard against a caller that did not lock.
   */
  public void updateAll(
      Collection<AccountBalance> updated, Map<AccountId, AccountBalance> previouslyLocked) {
    List<SqlParameterSource> params =
        updated.stream()
            .map(b ->
                (SqlParameterSource)
                    new MapSqlParameterSource()
                        .addValue("accountId", b.accountId().value())
                        .addValue("postedDebits", b.sums().postedDebits())
                        .addValue("postedCredits", b.sums().postedCredits())
                        .addValue("pendingDebits", b.sums().pendingDebits())
                        .addValue("pendingCredits", b.sums().pendingCredits())
                        .addValue("version", b.version())
                        .addValue("lockedVersion", previouslyLocked.get(b.accountId()).version()))
            .toList();
    int[] counts =
        batch.batchUpdate(
            "UPDATE ledger.account_balances SET posted_debits = :postedDebits,"
                + " posted_credits = :postedCredits, pending_debits = :pendingDebits,"
                + " pending_credits = :pendingCredits, version = :version, updated_at = now()"
                + " WHERE account_id = :accountId AND version = :lockedVersion",
            params.toArray(SqlParameterSource[]::new));
    for (int i = 0; i < counts.length; i++) {
      if (counts[i] != 1) {
        throw new IllegalStateException(
            "Balance row changed while locked: " + params.get(i).getValue("accountId"));
      }
    }
  }

  /**
   * Rewrites a locked balance row to the balance rebuilt from its entries, conditional on the row
   * still holding the materialized values the difference was computed from.
   */
  public void rewrite(BalanceDifference difference) {
    int updated =
        jdbc.sql(
                "UPDATE ledger.account_balances SET posted_debits = :postedDebits,"
                    + " posted_credits = :postedCredits, pending_debits = :pendingDebits,"
                    + " pending_credits = :pendingCredits, version = :version, updated_at = now()"
                    + " WHERE account_id = :accountId AND version = :materializedVersion"
                    + " AND posted_debits = :oldPostedDebits AND posted_credits = :oldPostedCredits"
                    + " AND pending_debits = :oldPendingDebits"
                    + " AND pending_credits = :oldPendingCredits")
            .param("accountId", difference.accountId().value())
            .param("postedDebits", difference.rebuilt().postedDebits())
            .param("postedCredits", difference.rebuilt().postedCredits())
            .param("pendingDebits", difference.rebuilt().pendingDebits())
            .param("pendingCredits", difference.rebuilt().pendingCredits())
            .param("version", difference.rebuiltVersion())
            .param("materializedVersion", difference.materializedVersion())
            .param("oldPostedDebits", difference.materialized().postedDebits())
            .param("oldPostedCredits", difference.materialized().postedCredits())
            .param("oldPendingDebits", difference.materialized().pendingDebits())
            .param("oldPendingCredits", difference.materialized().pendingCredits())
            .update();
    if (updated != 1) {
      throw new IllegalStateException(
          "Balance row changed while locked: " + difference.accountId().value());
    }
  }

  private static AccountBalance map(ResultSet rs, int rowNum) throws SQLException {
    return new AccountBalance(
        AccountId.of(rs.getObject("account_id", UUID.class)),
        new BalanceSums(
            rs.getLong("posted_debits"),
            rs.getLong("posted_credits"),
            rs.getLong("pending_debits"),
            rs.getLong("pending_credits")),
        rs.getLong("version"));
  }
}
