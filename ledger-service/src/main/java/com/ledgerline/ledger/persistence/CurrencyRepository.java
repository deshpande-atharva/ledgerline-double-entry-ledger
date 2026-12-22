package com.ledgerline.ledger.persistence;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import java.util.Optional;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class CurrencyRepository {

  private final JdbcClient jdbc;

  CurrencyRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public Optional<CurrencyUnit> find(CurrencyCode code) {
    return jdbc.sql("SELECT code, minor_unit_exponent FROM ledger.currencies WHERE code = :code")
        .param("code", code.value())
        .query((rs, n) ->
            new CurrencyUnit(
                CurrencyCode.of(rs.getString("code")), rs.getInt("minor_unit_exponent")))
        .optional();
  }
}
