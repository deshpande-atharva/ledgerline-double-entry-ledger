package com.ledgerline.payments.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorId;
import com.ledgerline.payments.domain.ProcessorIntegration;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Merchants, processor integrations and processors. All are immutable once created. */
@Repository
public class PaymentPartyRepository {

  private static final String MERCHANT_COLUMNS =
      "id, ledger_id, code, name, currency, payable_account_id, fee_bps, fee_fixed_minor,"
          + " created_by_api_key_id, created_at";

  private static final String PROCESSOR_COLUMNS =
      "p.id, p.ledger_id, p.code, p.integration_id, i.base_url, p.currency,"
          + " p.receivable_account_id, p.priority, p.enabled, p.created_by_api_key_id,"
          + " p.created_at";

  private static final String PROCESSORS =
      " FROM ledger.processors p"
          + " JOIN ledger.processor_integrations i ON i.id = p.integration_id";

  private static final String INTEGRATION_COLUMNS =
      "id, code, base_url, callback_secret_ref, enabled, created_by_api_key_id, created_at";

  private final JdbcClient jdbc;

  PaymentPartyRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public Merchant insertMerchant(
      MerchantId id,
      LedgerId ledgerId,
      String code,
      String name,
      CurrencyCode currency,
      AccountId payableAccountId,
      int feeBps,
      long feeFixedMinor,
      PrincipalId createdBy) {
    jdbc.sql(
            "INSERT INTO ledger.merchants (id, ledger_id, code, name, currency,"
                + " payable_account_id, fee_bps, fee_fixed_minor, created_by_api_key_id)"
                + " VALUES (:id, :ledgerId, :code, :name, :currency, :payable, :feeBps,"
                + " :feeFixed, :createdBy)")
        .param("id", id.value())
        .param("ledgerId", ledgerId.value())
        .param("code", code)
        .param("name", name)
        .param("currency", currency.value())
        .param("payable", payableAccountId.value())
        .param("feeBps", feeBps)
        .param("feeFixed", feeFixedMinor)
        .param("createdBy", createdBy.value())
        .update();
    return findMerchant(id).orElseThrow();
  }

  public Optional<Merchant> findMerchant(MerchantId id) {
    return jdbc.sql("SELECT " + MERCHANT_COLUMNS + " FROM ledger.merchants WHERE id = :id")
        .param("id", id.value())
        .query(PaymentPartyRepository::mapMerchant)
        .optional();
  }

  public List<Merchant> merchants(LedgerId ledgerId) {
    return jdbc.sql(
            "SELECT "
                + MERCHANT_COLUMNS
                + " FROM ledger.merchants WHERE ledger_id = :ledgerId ORDER BY code")
        .param("ledgerId", ledgerId.value())
        .query(PaymentPartyRepository::mapMerchant)
        .list();
  }

  public ProcessorIntegration insertIntegration(
      UUID id,
      String code,
      String baseUrl,
      String callbackSecretRef,
      boolean enabled,
      PrincipalId createdBy) {
    jdbc.sql(
            "INSERT INTO ledger.processor_integrations (id, code, base_url, callback_secret_ref,"
                + " enabled, created_by_api_key_id)"
                + " VALUES (:id, :code, :baseUrl, :secretRef, :enabled, :createdBy)")
        .param("id", id)
        .param("code", code)
        .param("baseUrl", baseUrl)
        .param("secretRef", callbackSecretRef)
        .param("enabled", enabled)
        .param("createdBy", createdBy.value())
        .update();
    return findIntegration(code).orElseThrow();
  }

  public Optional<ProcessorIntegration> findIntegration(String code) {
    return jdbc.sql(
            "SELECT "
                + INTEGRATION_COLUMNS
                + " FROM ledger.processor_integrations WHERE code = :code")
        .param("code", code)
        .query(PaymentPartyRepository::mapIntegration)
        .optional();
  }

  public Processor insertProcessor(
      ProcessorId id,
      LedgerId ledgerId,
      ProcessorIntegration integration,
      CurrencyCode currency,
      AccountId receivableAccountId,
      int priority,
      boolean enabled,
      PrincipalId createdBy) {
    jdbc.sql(
            "INSERT INTO ledger.processors (id, ledger_id, code, integration_id, currency,"
                + " receivable_account_id, priority, enabled, created_by_api_key_id)"
                + " VALUES (:id, :ledgerId, :code, :integration, :currency, :receivable,"
                + " :priority, :enabled, :createdBy)")
        .param("id", id.value())
        .param("ledgerId", ledgerId.value())
        .param("code", integration.code())
        .param("integration", integration.id())
        .param("currency", currency.value())
        .param("receivable", receivableAccountId.value())
        .param("priority", priority)
        .param("enabled", enabled)
        .param("createdBy", createdBy.value())
        .update();
    return findProcessor(id).orElseThrow();
  }

  public Optional<Processor> findProcessor(ProcessorId id) {
    return jdbc.sql("SELECT " + PROCESSOR_COLUMNS + PROCESSORS + " WHERE p.id = :id")
        .param("id", id.value())
        .query(PaymentPartyRepository::mapProcessor)
        .optional();
  }

  /** Enabled processors of enabled integrations, of a ledger for a currency, in routing order. */
  public List<Processor> routable(LedgerId ledgerId, CurrencyCode currency) {
    return jdbc.sql(
            "SELECT "
                + PROCESSOR_COLUMNS
                + PROCESSORS
                + " WHERE p.ledger_id = :ledgerId AND p.currency = :currency"
                + " AND p.enabled AND i.enabled ORDER BY p.priority, p.code")
        .param("ledgerId", ledgerId.value())
        .param("currency", currency.value())
        .query(PaymentPartyRepository::mapProcessor)
        .list();
  }

  public List<Processor> processorsOfIntegration(UUID integrationId) {
    return jdbc.sql(
            "SELECT "
                + PROCESSOR_COLUMNS
                + PROCESSORS
                + " WHERE p.integration_id = :integrationId ORDER BY p.ledger_id, p.currency")
        .param("integrationId", integrationId)
        .query(PaymentPartyRepository::mapProcessor)
        .list();
  }

  public List<Processor> processors(LedgerId ledgerId) {
    return jdbc.sql(
            "SELECT "
                + PROCESSOR_COLUMNS
                + PROCESSORS
                + " WHERE p.ledger_id = :ledgerId ORDER BY p.priority, p.code")
        .param("ledgerId", ledgerId.value())
        .query(PaymentPartyRepository::mapProcessor)
        .list();
  }

  private static Merchant mapMerchant(ResultSet rs, int rowNum) throws SQLException {
    return new Merchant(
        MerchantId.of(rs.getObject("id", UUID.class)),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        rs.getString("code"),
        rs.getString("name"),
        CurrencyCode.of(rs.getString("currency")),
        AccountId.of(rs.getObject("payable_account_id", UUID.class)),
        rs.getInt("fee_bps"),
        rs.getLong("fee_fixed_minor"),
        PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
        PaymentRepository.instant(rs, "created_at"));
  }

  private static ProcessorIntegration mapIntegration(ResultSet rs, int rowNum) throws SQLException {
    return new ProcessorIntegration(
        rs.getObject("id", UUID.class),
        rs.getString("code"),
        rs.getString("base_url"),
        rs.getString("callback_secret_ref"),
        rs.getBoolean("enabled"),
        PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
        PaymentRepository.instant(rs, "created_at"));
  }

  private static Processor mapProcessor(ResultSet rs, int rowNum) throws SQLException {
    return new Processor(
        ProcessorId.of(rs.getObject("id", UUID.class)),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        rs.getString("code"),
        rs.getObject("integration_id", UUID.class),
        rs.getString("base_url"),
        CurrencyCode.of(rs.getString("currency")),
        AccountId.of(rs.getObject("receivable_account_id", UUID.class)),
        rs.getInt("priority"),
        rs.getBoolean("enabled"),
        PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
        PaymentRepository.instant(rs, "created_at"));
  }
}
