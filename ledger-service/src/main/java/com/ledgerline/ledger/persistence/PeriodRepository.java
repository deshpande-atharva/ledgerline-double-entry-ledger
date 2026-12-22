package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.ClosingBalance;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PeriodId;
import com.ledgerline.ledger.domain.PeriodStatus;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class PeriodRepository {

  private static final String COLUMNS =
      "id, ledger_id, starts_at, ends_at, status, closed_at, closed_by_api_key_id";

  /**
   * The covering period of an effective time, locked FOR SHARE: the same lock the posting trigger
   * takes, taken first so that the period comes before balance rows in the lock order.
   */
  static final String FIND_COVERING =
      "SELECT id FROM ledger.accounting_periods"
          + " WHERE ledger_id = :ledgerId"
          + " AND tstzrange(starts_at, ends_at, '[)') @> CAST(:instant AS timestamptz)";

  static final String LOCK_FOR_SHARE =
      "SELECT " + COLUMNS + " FROM ledger.accounting_periods WHERE id = :id FOR SHARE";

  private final JdbcClient jdbc;

  PeriodRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Serialises opening and closing periods of one ledger until the transaction ends. */
  public void lockAdministration(LedgerId ledgerId) {
    jdbc.sql("SELECT ledger.lock_period_administration(:ledgerId)")
        .param("ledgerId", ledgerId.value())
        .query((rs, n) -> 1)
        .single();
  }

  public void insert(PeriodId id, LedgerId ledgerId, Instant startsAt, Instant endsAt) {
    jdbc.sql(
            "INSERT INTO ledger.accounting_periods (id, ledger_id, starts_at, ends_at)"
                + " VALUES (:id, :ledgerId, :startsAt, :endsAt)")
        .param("id", id.value())
        .param("ledgerId", ledgerId.value())
        .param("startsAt", SqlTime.toSql(startsAt))
        .param("endsAt", SqlTime.toSql(endsAt))
        .update();
  }

  /**
   * Takes the shared gate and a FOR SHARE lock on the period covering {@code instant}, in the same
   * order as the insert trigger. Periods are never deleted and their ranges never change, so the
   * covering period found before locking is the one locked.
   */
  public Optional<AccountingPeriod> lockCoveringForShare(LedgerId ledgerId, Instant instant) {
    Optional<UUID> covering =
        jdbc.sql(FIND_COVERING)
            .param("ledgerId", ledgerId.value())
            .param("instant", SqlTime.toSql(instant))
            .query(UUID.class)
            .optional();
    if (covering.isEmpty()) {
      return Optional.empty();
    }
    gate(covering.get(), false);
    return jdbc.sql(LOCK_FOR_SHARE)
        .param("id", covering.get())
        .query(PeriodRepository::map)
        .optional();
  }

  /** Takes the exclusive gate, which queues later postings behind the close, then the row lock. */
  public Optional<AccountingPeriod> lockForUpdate(PeriodId id) {
    gate(id.value(), true);
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.accounting_periods WHERE id = :id FOR UPDATE")
        .param("id", id.value())
        .query(PeriodRepository::map)
        .optional();
  }

  private void gate(UUID periodId, boolean exclusive) {
    jdbc.sql("SELECT ledger.lock_period_gate(:id, :exclusive)")
        .param("id", periodId)
        .param("exclusive", exclusive)
        .query((rs, n) -> 1)
        .single();
  }

  public Optional<AccountingPeriod> find(PeriodId id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.accounting_periods WHERE id = :id")
        .param("id", id.value())
        .query(PeriodRepository::map)
        .optional();
  }

  public List<AccountingPeriod> findByLedger(LedgerId ledgerId) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.accounting_periods WHERE ledger_id = :ledgerId"
                + " ORDER BY starts_at")
        .param("ledgerId", ledgerId.value())
        .query(PeriodRepository::map)
        .list();
  }

  public boolean existsOpenEndingBy(LedgerId ledgerId, Instant instant) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.accounting_periods WHERE ledger_id = :ledgerId"
                + " AND status = 'OPEN' AND ends_at <= :instant)")
        .param("ledgerId", ledgerId.value())
        .param("instant", SqlTime.toSql(instant))
        .query(Boolean.class)
        .single();
  }

  public boolean existsClosedStartingFrom(LedgerId ledgerId, Instant instant) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.accounting_periods WHERE ledger_id = :ledgerId"
                + " AND status = 'CLOSED' AND starts_at >= :instant)")
        .param("ledgerId", ledgerId.value())
        .param("instant", SqlTime.toSql(instant))
        .query(Boolean.class)
        .single();
  }

  /**
   * Marks a locked period closed. The close time is read from the database clock after the row lock
   * was acquired, so every posting into the period committed before it: a transaction's created_at
   * is never later than its own lock on the period.
   */
  public Instant close(PeriodId id, PrincipalId closedBy) {
    return jdbc.sql(
            "UPDATE ledger.accounting_periods SET status = 'CLOSED',"
                + " closed_at = clock_timestamp(), closed_by_api_key_id = :closedBy"
                + " WHERE id = :id AND status = 'OPEN' RETURNING closed_at")
        .param("id", id.value())
        .param("closedBy", closedBy.value())
        .query((rs, n) -> SqlTime.instant(rs, "closed_at"))
        .single();
  }

  /**
   * Records, for every account of the ledger, the cumulative posted sums of entries effective
   * before the period end.
   */
  public int insertClosingBalances(PeriodId id, LedgerId ledgerId, Instant endsAt) {
    return jdbc.sql(
            "INSERT INTO ledger.period_closing_balances"
                + " (period_id, account_id, currency, posted_debits, posted_credits)"
                + " SELECT :periodId, a.id, a.currency,"
                + "   coalesce(sum(e.amount_minor) FILTER (WHERE e.direction = 'DEBIT'), 0),"
                + "   coalesce(sum(e.amount_minor) FILTER (WHERE e.direction = 'CREDIT'), 0)"
                + " FROM ledger.accounts a"
                + " LEFT JOIN ledger.entries e ON e.account_id = a.id AND e.status = 'POSTED'"
                + "   AND e.effective_at < :endsAt"
                + " WHERE a.ledger_id = :ledgerId"
                + " GROUP BY a.id, a.currency")
        .param("periodId", id.value())
        .param("ledgerId", ledgerId.value())
        .param("endsAt", SqlTime.toSql(endsAt))
        .update();
  }

  public List<ClosingBalance> closingBalances(PeriodId id) {
    return jdbc.sql(
            "SELECT account_id, currency, posted_debits, posted_credits"
                + " FROM ledger.period_closing_balances WHERE period_id = :id ORDER BY account_id")
        .param("id", id.value())
        .query((rs, n) ->
            new ClosingBalance(
                AccountId.of(rs.getObject("account_id", UUID.class)),
                CurrencyCode.of(rs.getString("currency")),
                rs.getLong("posted_debits"),
                rs.getLong("posted_credits")))
        .list();
  }

  private static AccountingPeriod map(ResultSet rs, int rowNum) throws SQLException {
    UUID closedBy = rs.getObject("closed_by_api_key_id", UUID.class);
    return new AccountingPeriod(
        PeriodId.of(rs.getObject("id", UUID.class)),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        SqlTime.instant(rs, "starts_at"),
        SqlTime.instant(rs, "ends_at"),
        PeriodStatus.valueOf(rs.getString("status")),
        SqlTime.optionalInstant(rs, "closed_at"),
        Optional.ofNullable(closedBy).map(PrincipalId::of));
  }
}
