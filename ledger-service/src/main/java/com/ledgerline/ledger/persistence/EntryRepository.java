package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.BalanceDrift;
import com.ledgerline.ledger.domain.BalanceSums;
import com.ledgerline.ledger.domain.EntryStatus;
import com.ledgerline.ledger.domain.LedgerEntry;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingPlan;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.UUID;
import java.util.stream.IntStream;
import org.springframework.jdbc.core.namedparam.MapSqlParameterSource;
import org.springframework.jdbc.core.namedparam.NamedParameterJdbcTemplate;
import org.springframework.jdbc.core.namedparam.SqlParameterSource;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class EntryRepository {

  private final JdbcClient jdbc;
  private final NamedParameterJdbcTemplate batch;

  EntryRepository(JdbcClient jdbc, NamedParameterJdbcTemplate batch) {
    this.jdbc = jdbc;
    this.batch = batch;
  }

  /** Inserts the entries in order and returns their ids in the same order. */
  public List<UUID> insertAll(
      TransactionId transactionId,
      LedgerId ledgerId,
      Instant effectiveAt,
      EntryStatus status,
      List<PostingPlan.PlannedEntry> entries) {
    List<UUID> ids = entries.stream().map(e -> UUID.randomUUID()).toList();
    SqlParameterSource[] params =
        IntStream.range(0, entries.size())
            .mapToObj(i -> {
              PostingPlan.PlannedEntry e = entries.get(i);
              return new MapSqlParameterSource()
                  .addValue("id", ids.get(i))
                  .addValue("transactionId", transactionId.value())
                  .addValue("ledgerId", ledgerId.value())
                  .addValue("accountId", e.line().accountId().value())
                  .addValue("currency", e.line().amount().currency().value())
                  .addValue("direction", e.line().direction().name())
                  .addValue("amount", e.line().amount().amountMinor())
                  .addValue("status", status.name())
                  .addValue("effectiveAt", SqlTime.toSql(effectiveAt))
                  .addValue("accountVersion", e.accountVersion());
            })
            .toArray(SqlParameterSource[]::new);
    batch.batchUpdate(
        "INSERT INTO ledger.entries (id, transaction_id, ledger_id, account_id, currency,"
            + " direction, amount_minor, status, effective_at, account_version)"
            + " VALUES (:id, :transactionId, :ledgerId, :accountId, :currency, :direction,"
            + " :amount, :status, :effectiveAt, :accountVersion)",
        params);
    return ids;
  }

  /**
   * Up to {@code limit} entries of an account with a version greater than {@code afterVersion}, in
   * version order. Versions of one account are assigned under its balance row lock, so a version
   * never commits after a higher one: paging by version cannot skip entries that commit later.
   */
  public List<LedgerEntry> pageByAccount(AccountId accountId, long afterVersion, int limit) {
    return jdbc.sql(
            "SELECT transaction_id, account_id, direction, amount_minor, currency, status,"
                + " account_version, effective_at"
                + " FROM ledger.entries"
                + " WHERE account_id = :accountId AND account_version > :afterVersion"
                + " ORDER BY account_version"
                + " LIMIT :limit")
        .param("accountId", accountId.value())
        .param("afterVersion", afterVersion)
        .param("limit", limit)
        .query(TransactionRepository::mapEntry)
        .list();
  }

  /** Posted debit and credit sums of an account up to and including a balance version. */
  public long[] postedSumsUpToVersion(AccountId accountId, long version) {
    return jdbc.sql(
            "SELECT coalesce(sum(amount_minor) FILTER (WHERE direction = 'DEBIT'), 0) AS debits,"
                + " coalesce(sum(amount_minor) FILTER (WHERE direction = 'CREDIT'), 0) AS credits"
                + " FROM ledger.entries"
                + " WHERE account_id = :accountId AND status = 'POSTED'"
                + " AND account_version <= :version")
        .param("accountId", accountId.value())
        .param("version", version)
        .query((rs, n) -> new long[] {rs.getLong("debits"), rs.getLong("credits")})
        .single();
  }

  /** Posted debit and credit sums of an account effective at or before an instant. */
  public long[] postedSumsEffectiveAt(AccountId accountId, Instant instant) {
    return jdbc.sql(
            "SELECT coalesce(sum(amount_minor) FILTER (WHERE direction = 'DEBIT'), 0) AS debits,"
                + " coalesce(sum(amount_minor) FILTER (WHERE direction = 'CREDIT'), 0) AS credits"
                + " FROM ledger.entries"
                + " WHERE account_id = :accountId AND status = 'POSTED'"
                + " AND effective_at <= :instant")
        .param("accountId", accountId.value())
        .param("instant", SqlTime.toSql(instant))
        .query((rs, n) -> new long[] {rs.getLong("debits"), rs.getLong("credits")})
        .single();
  }

  /** Net posted debits minus credits per currency for a ledger. Every value must be zero. */
  public Map<CurrencyCode, Long> trialBalance(LedgerId ledgerId) {
    Map<CurrencyCode, Long> result = new TreeMap<>();
    jdbc.sql(
            "SELECT currency,"
                + " sum(CASE direction WHEN 'DEBIT' THEN amount_minor ELSE -amount_minor END)"
                + " AS net"
                + " FROM ledger.entries WHERE ledger_id = :ledgerId AND status = 'POSTED'"
                + " GROUP BY currency")
        .param("ledgerId", ledgerId.value())
        .query(rs -> {
          result.put(CurrencyCode.of(rs.getString("currency")), rs.getLong("net"));
        });
    return result;
  }

  /** Accounts of a ledger whose balance row differs from the sums of their entries. */
  public List<BalanceDrift> drift(LedgerId ledgerId) {
    return jdbc.sql(
            "SELECT b.account_id, b.posted_debits, b.posted_credits, b.pending_debits,"
                + " b.pending_credits, b.version,"
                + " coalesce(e.posted_debits, 0) AS e_posted_debits,"
                + " coalesce(e.posted_credits, 0) AS e_posted_credits,"
                + " coalesce(e.pending_debits, 0) AS e_pending_debits,"
                + " coalesce(e.pending_credits, 0) AS e_pending_credits,"
                + " coalesce(e.max_version, 0) AS e_max_version"
                + " FROM ledger.account_balances b"
                + " JOIN ledger.accounts a ON a.id = b.account_id"
                + " LEFT JOIN ("
                + "   SELECT account_id,"
                + "     sum(amount_minor) FILTER (WHERE status = 'POSTED' AND direction = 'DEBIT')"
                + "       AS posted_debits,"
                + "     sum(amount_minor) FILTER (WHERE status = 'POSTED' AND direction = 'CREDIT')"
                + "       AS posted_credits,"
                + "     sum(amount_minor) FILTER (WHERE status = 'PENDING' AND direction = 'DEBIT')"
                + "       AS pending_debits,"
                + "     sum(amount_minor) FILTER (WHERE status = 'PENDING' AND direction = 'CREDIT')"
                + "       AS pending_credits,"
                + "     max(account_version) AS max_version"
                + "   FROM ledger.entries WHERE ledger_id = :ledgerId GROUP BY account_id"
                + " ) e ON e.account_id = b.account_id"
                + " WHERE a.ledger_id = :ledgerId"
                + " AND (b.posted_debits <> coalesce(e.posted_debits, 0)"
                + "   OR b.posted_credits <> coalesce(e.posted_credits, 0)"
                + "   OR b.pending_debits <> coalesce(e.pending_debits, 0)"
                + "   OR b.pending_credits <> coalesce(e.pending_credits, 0)"
                + "   OR b.version < coalesce(e.max_version, 0))"
                + " ORDER BY b.account_id")
        .param("ledgerId", ledgerId.value())
        .query((rs, n) ->
            new BalanceDrift(
                AccountId.of(rs.getObject("account_id", UUID.class)),
                new BalanceSums(
                    rs.getLong("posted_debits"),
                    rs.getLong("posted_credits"),
                    rs.getLong("pending_debits"),
                    rs.getLong("pending_credits")),
                rs.getLong("version"),
                new BalanceSums(
                    rs.getLong("e_posted_debits"),
                    rs.getLong("e_posted_credits"),
                    rs.getLong("e_pending_debits"),
                    rs.getLong("e_pending_credits")),
                rs.getLong("e_max_version")))
        .list();
  }
}
