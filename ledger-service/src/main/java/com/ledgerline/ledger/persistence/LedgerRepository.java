package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.Ledger;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.shared.money.CurrencyCode;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class LedgerRepository {

  private final JdbcClient jdbc;

  LedgerRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public void insert(Ledger ledger) {
    jdbc.sql(
            "INSERT INTO ledger.ledgers (id, name, default_currency)"
                + " VALUES (:id, :name, :currency)")
        .param("id", ledger.id().value())
        .param("name", ledger.name())
        .param("currency", ledger.defaultCurrency().value())
        .update();
  }

  public List<LedgerId> allIds() {
    return jdbc.sql("SELECT id FROM ledger.ledgers ORDER BY created_at, id")
        .query((rs, n) -> LedgerId.of(rs.getObject("id", UUID.class)))
        .list();
  }

  public List<LedgerId> idsCreatedAfter(LedgerId last) {
    return jdbc.sql(
            "SELECT l.id FROM ledger.ledgers l, ledger.ledgers c WHERE c.id = :last"
                + " AND (l.created_at, l.id) > (c.created_at, c.id) ORDER BY l.created_at, l.id")
        .param("last", last.value())
        .query((rs, n) -> LedgerId.of(rs.getObject("id", UUID.class)))
        .list();
  }

  public Optional<Ledger> find(LedgerId id) {
    return jdbc.sql("SELECT id, name, default_currency FROM ledger.ledgers WHERE id = :id")
        .param("id", id.value())
        .query((rs, n) ->
            new Ledger(
                LedgerId.of(rs.getObject("id", UUID.class)),
                rs.getString("name"),
                CurrencyCode.of(rs.getString("default_currency"))))
        .optional();
  }
}
