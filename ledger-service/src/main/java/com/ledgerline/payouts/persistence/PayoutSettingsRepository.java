package com.ledgerline.payouts.persistence;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.Destination;
import com.ledgerline.payouts.domain.DestinationStatus;
import com.ledgerline.payouts.domain.PayoutSchedule;
import com.ledgerline.payouts.domain.PayoutSettings;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.DayOfWeek;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Merchant payout settings. */
@Repository
public class PayoutSettingsRepository {

  private static final String COLUMNS =
      "merchant_id, ledger_id, currency, schedule, weekly_day, calendar_code,"
          + " payout_lag_business_days, minimum_payout_minor, destination_token,"
          + " destination_last4, payouts_enabled, wallet_hold_business_days, destination_status";

  private final JdbcClient jdbc;

  PayoutSettingsRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * Inserts the settings, or updates them when the merchant already has settings. A new destination
   * token makes the destination VALID; the same token keeps its status.
   */
  public void save(PayoutSettings s, PrincipalId principal, Instant now) {
    jdbc.sql(
            "INSERT INTO ledger.merchant_payout_settings (merchant_id, ledger_id, currency,"
                + " schedule, weekly_day, calendar_code, payout_lag_business_days,"
                + " minimum_payout_minor, destination_token, destination_last4, payouts_enabled,"
                + " wallet_hold_business_days, created_by_api_key_id, updated_by_api_key_id,"
                + " created_at, updated_at)"
                + " VALUES (:merchant, :ledger, :currency, :schedule, :weeklyDay, :calendar,"
                + " :lag, :minimum, :token, :last4, :enabled, :hold, :principal, :principal,"
                + " :now, :now)"
                + " ON CONFLICT (merchant_id) DO UPDATE SET schedule = EXCLUDED.schedule,"
                + " weekly_day = EXCLUDED.weekly_day, calendar_code = EXCLUDED.calendar_code,"
                + " payout_lag_business_days = EXCLUDED.payout_lag_business_days,"
                + " minimum_payout_minor = EXCLUDED.minimum_payout_minor,"
                + " destination_status = CASE WHEN EXCLUDED.destination_token"
                + "   <> ledger.merchant_payout_settings.destination_token THEN 'VALID'"
                + "   ELSE ledger.merchant_payout_settings.destination_status END,"
                + " destination_invalidated_by_payout_id = CASE WHEN EXCLUDED.destination_token"
                + "   <> ledger.merchant_payout_settings.destination_token THEN NULL"
                + "   ELSE ledger.merchant_payout_settings.destination_invalidated_by_payout_id END,"
                + " destination_invalidated_at = CASE WHEN EXCLUDED.destination_token"
                + "   <> ledger.merchant_payout_settings.destination_token THEN NULL"
                + "   ELSE ledger.merchant_payout_settings.destination_invalidated_at END,"
                + " destination_token = EXCLUDED.destination_token,"
                + " destination_last4 = EXCLUDED.destination_last4,"
                + " payouts_enabled = EXCLUDED.payouts_enabled,"
                + " wallet_hold_business_days = EXCLUDED.wallet_hold_business_days,"
                + " updated_by_api_key_id = EXCLUDED.updated_by_api_key_id,"
                + " updated_at = EXCLUDED.updated_at")
        .param("merchant", s.merchantId())
        .param("ledger", s.ledgerId())
        .param("currency", s.currency().value())
        .param("schedule", s.schedule().name())
        .param("weeklyDay", s.weeklyDay() == null ? null : (short) s.weeklyDay().getValue())
        .param("calendar", s.calendarCode())
        .param("lag", s.payoutLagBusinessDays())
        .param("minimum", s.minimumPayoutMinor())
        .param("token", s.destination().token())
        .param("last4", s.destination().last4())
        .param("enabled", s.payoutsEnabled())
        .param("hold", s.walletHoldBusinessDays())
        .param("principal", principal.value())
        .param("now", OffsetDateTime.ofInstant(now, ZoneOffset.UTC))
        .update();
  }

  /**
   * Marks the merchant's destination INVALID because {@code payoutId}, made to {@code token}, was
   * returned as unusable. Nothing changes when the merchant has since given another token or the
   * destination is already invalid. Returns whether the destination was invalidated.
   */
  public boolean invalidateDestination(UUID merchantId, UUID payoutId, String token, Instant now) {
    return jdbc.sql(
                "UPDATE ledger.merchant_payout_settings SET destination_status = 'INVALID',"
                    + " destination_invalidated_by_payout_id = :payout,"
                    + " destination_invalidated_at = :now"
                    + " WHERE merchant_id = :merchant AND destination_token = :token"
                    + "   AND destination_status = 'VALID'")
            .param("payout", payoutId)
            .param("now", OffsetDateTime.ofInstant(now, ZoneOffset.UTC))
            .param("merchant", merchantId)
            .param("token", token)
            .update()
        == 1;
  }

  public Optional<PayoutSettings> find(UUID merchantId) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.merchant_payout_settings WHERE merchant_id = :m")
        .param("m", merchantId)
        .query(PayoutSettingsRepository::map)
        .optional();
  }

  /** The settings of merchants of a ledger and currency, enabled or not, by merchant id. */
  public List<PayoutSettings> ofLedger(UUID ledgerId, CurrencyCode currency) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.merchant_payout_settings"
                + " WHERE ledger_id = :ledger AND currency = :currency ORDER BY merchant_id")
        .param("ledger", ledgerId)
        .param("currency", currency.value())
        .query(PayoutSettingsRepository::map)
        .list();
  }

  /** The distinct ledger and currency pairs that have enabled merchants. */
  public List<LedgerCurrency> enabledLedgerCurrencies() {
    return jdbc.sql(
            "SELECT DISTINCT ledger_id, currency FROM ledger.merchant_payout_settings"
                + " WHERE payouts_enabled ORDER BY ledger_id, currency")
        .query((rs, row) ->
            new LedgerCurrency(
                rs.getObject("ledger_id", UUID.class), CurrencyCode.of(rs.getString("currency"))))
        .list();
  }

  /** A ledger and currency. */
  public record LedgerCurrency(UUID ledgerId, CurrencyCode currency) {}

  static PayoutSettings map(ResultSet rs, int row) throws SQLException {
    short weekly = rs.getShort("weekly_day");
    DayOfWeek weeklyDay = rs.wasNull() ? null : DayOfWeek.of(weekly);
    return new PayoutSettings(
        rs.getObject("merchant_id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        CurrencyCode.of(rs.getString("currency")),
        PayoutSchedule.valueOf(rs.getString("schedule")),
        weeklyDay,
        rs.getString("calendar_code"),
        rs.getInt("payout_lag_business_days"),
        rs.getLong("minimum_payout_minor"),
        new Destination(rs.getString("destination_token"), rs.getString("destination_last4")),
        rs.getBoolean("payouts_enabled"),
        rs.getInt("wallet_hold_business_days"),
        DestinationStatus.valueOf(rs.getString("destination_status")));
  }
}
