package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxConversionId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.math.BigDecimal;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class FxConversionRepository {

  private static final String COLUMNS =
      "id, ledger_id, transaction_id, source_account_id, target_account_id, source_currency,"
          + " target_currency, source_amount_minor, target_amount_minor, rate,"
          + " unrounded_target_minor, rounding_mode, residual_minor, rate_source, quote_reference,"
          + " created_by_api_key_id, created_at";

  private final JdbcClient jdbc;

  FxConversionRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** A conversion record to insert; created_at is assigned by the database. */
  public record NewConversion(
      FxConversionId id,
      LedgerId ledgerId,
      TransactionId transactionId,
      AccountId sourceAccountId,
      AccountId targetAccountId,
      Money sourceAmount,
      Money targetAmount,
      BigDecimal rate,
      BigDecimal unroundedTargetMinor,
      String roundingMode,
      BigDecimal residualMinor,
      String rateSource,
      String quoteReference,
      PrincipalId createdBy) {}

  public void insert(NewConversion c) {
    jdbc.sql(
            "INSERT INTO ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id,"
                + " target_account_id, source_currency, target_currency, source_amount_minor,"
                + " target_amount_minor, rate, unrounded_target_minor, rounding_mode,"
                + " residual_minor, rate_source, quote_reference, created_by_api_key_id)"
                + " VALUES (:id, :ledgerId, :transactionId, :sourceAccountId, :targetAccountId,"
                + " :sourceCurrency, :targetCurrency, :sourceAmount, :targetAmount, :rate,"
                + " :unrounded, :roundingMode, :residual, :rateSource, :quoteReference,"
                + " :createdBy)")
        .param("id", c.id().value())
        .param("ledgerId", c.ledgerId().value())
        .param("transactionId", c.transactionId().value())
        .param("sourceAccountId", c.sourceAccountId().value())
        .param("targetAccountId", c.targetAccountId().value())
        .param("sourceCurrency", c.sourceAmount().currency().value())
        .param("targetCurrency", c.targetAmount().currency().value())
        .param("sourceAmount", c.sourceAmount().amountMinor())
        .param("targetAmount", c.targetAmount().amountMinor())
        .param("rate", c.rate())
        .param("unrounded", c.unroundedTargetMinor())
        .param("roundingMode", c.roundingMode())
        .param("residual", c.residualMinor())
        .param("rateSource", c.rateSource())
        .param("quoteReference", c.quoteReference())
        .param("createdBy", c.createdBy().value())
        .update();
  }

  public Optional<FxConversion> find(FxConversionId id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.fx_conversions WHERE id = :id")
        .param("id", id.value())
        .query(FxConversionRepository::map)
        .optional();
  }

  private static FxConversion map(ResultSet rs, int rowNum) throws SQLException {
    CurrencyCode source = CurrencyCode.of(rs.getString("source_currency"));
    CurrencyCode target = CurrencyCode.of(rs.getString("target_currency"));
    return new FxConversion(
        FxConversionId.of(rs.getObject("id", UUID.class)),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        TransactionId.of(rs.getObject("transaction_id", UUID.class)),
        AccountId.of(rs.getObject("source_account_id", UUID.class)),
        AccountId.of(rs.getObject("target_account_id", UUID.class)),
        Money.of(rs.getLong("source_amount_minor"), source),
        Money.of(rs.getLong("target_amount_minor"), target),
        rs.getBigDecimal("rate"),
        rs.getBigDecimal("unrounded_target_minor"),
        rs.getString("rounding_mode"),
        rs.getBigDecimal("residual_minor"),
        rs.getString("rate_source"),
        rs.getString("quote_reference"),
        PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
        SqlTime.instant(rs, "created_at"));
  }
}
