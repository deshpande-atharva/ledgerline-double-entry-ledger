package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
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
      "id, ledger_id, code, name, type, normal_balance, currency, allow_negative";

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
                + " :allowNegative)")
        .param("id", account.id().value())
        .param("ledgerId", account.ledgerId().value())
        .param("code", account.code())
        .param("name", account.name())
        .param("type", account.type().name())
        .param("normalBalance", account.normalBalance().name())
        .param("currency", account.currency().value())
        .param("allowNegative", account.allowNegative())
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
        rs.getBoolean("allow_negative"));
  }
}
