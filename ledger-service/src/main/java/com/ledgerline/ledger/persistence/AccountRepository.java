package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.SystemRole;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.Collection;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import java.util.function.Function;
import java.util.stream.Collectors;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class AccountRepository {

  private static final String COLUMNS =
      "id, ledger_id, code, name, type, normal_balance, currency, allow_negative, system_role";

  private final JdbcClient jdbc;

  AccountRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public void insert(Account account) {
    jdbc.sql(
            "INSERT INTO ledger.accounts ("
                + COLUMNS
                + ")"
                + " VALUES (:id, :ledgerId, :code, :name, :type, :normalBalance, :currency,"
                + " :allowNegative, :systemRole)")
        .param("id", account.id().value())
        .param("ledgerId", account.ledgerId().value())
        .param("code", account.code())
        .param("name", account.name())
        .param("type", account.type().name())
        .param("normalBalance", account.normalBalance().name())
        .param("currency", account.currency().value())
        .param("allowNegative", account.allowNegative())
        .param("systemRole", account.role().map(SystemRole::name).orElse(null))
        .update();
  }

  public Optional<Account> find(AccountId id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.accounts WHERE id = :id")
        .param("id", id.value())
        .query(AccountRepository::map)
        .optional();
  }

  public Map<AccountId, Account> findAll(Collection<AccountId> ids) {
    if (ids.isEmpty()) {
      return Map.of();
    }
    return jdbc
        .sql("SELECT " + COLUMNS + " FROM ledger.accounts WHERE id IN (:ids)")
        .param("ids", ids.stream().map(AccountId::value).toList())
        .query(AccountRepository::map)
        .list()
        .stream()
        .collect(Collectors.toMap(Account::id, Function.identity()));
  }

  /**
   * The accounts among {@code ids} that only an approved adjustment may touch: bank cash,
   * settlement clearing, payouts in transit, and merchant payables (read from the payments module's
   * published view).
   */
  public List<AccountId> protectedAmong(Collection<AccountId> ids) {
    if (ids.isEmpty()) {
      return List.of();
    }
    return jdbc.sql(
            """
            SELECT a.id FROM ledger.accounts a
            WHERE a.id IN (:ids)
              AND (a.system_role IN ('BANK_CASH', 'SETTLEMENT_CLEARING', 'PAYOUTS_IN_TRANSIT')
                   OR EXISTS (SELECT 1 FROM ledger.merchants_view m
                              WHERE m.payable_account_id = a.id))
            ORDER BY a.id
            """)
        .param("ids", ids.stream().map(AccountId::value).toList())
        .query((rs, n) -> AccountId.of(rs.getObject(1, UUID.class)))
        .list();
  }

  /**
   * The largest per-currency debit total of an adjustment that touches no protected account and may
   * post without an approval, as now in effect for the ledger; 0 when none is recorded.
   */
  public long adjustmentThreshold(LedgerId ledgerId, CurrencyCode currency) {
    return jdbc.sql("SELECT ledger.adjustment_threshold_at(:ledgerId, :currency, now())")
        .param("ledgerId", ledgerId.value())
        .param("currency", currency.value())
        .query(Long.class)
        .single();
  }

  /** The account of a ledger that holds {@code role} for {@code currency}, if there is one. */
  public Optional<Account> findByRole(LedgerId ledgerId, CurrencyCode currency, SystemRole role) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.accounts"
                + " WHERE ledger_id = :ledgerId AND currency = :currency AND system_role = :role")
        .param("ledgerId", ledgerId.value())
        .param("currency", currency.value())
        .param("role", role.name())
        .query(AccountRepository::map)
        .optional();
  }

  /** Every account of a ledger that holds {@code role}, by currency. */
  public List<Account> findAllByRole(LedgerId ledgerId, SystemRole role) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.accounts WHERE ledger_id = :ledgerId AND system_role = :role"
                + " ORDER BY currency")
        .param("ledgerId", ledgerId.value())
        .param("role", role.name())
        .query(AccountRepository::map)
        .list();
  }

  public List<Account> findByLedger(LedgerId ledgerId) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.accounts WHERE ledger_id = :ledgerId"
                + " ORDER BY code")
        .param("ledgerId", ledgerId.value())
        .query(AccountRepository::map)
        .list();
  }

  private static Account map(ResultSet rs, int rowNum) throws SQLException {
    return new Account(
        AccountId.of(rs.getObject("id", UUID.class)),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        rs.getString("code"),
        rs.getString("name"),
        AccountType.valueOf(rs.getString("type")),
        NormalBalance.valueOf(rs.getString("normal_balance")),
        CurrencyCode.of(rs.getString("currency")),
        rs.getBoolean("allow_negative"),
        rs.getString("system_role") == null
            ? null
            : SystemRole.valueOf(rs.getString("system_role")));
  }
}
