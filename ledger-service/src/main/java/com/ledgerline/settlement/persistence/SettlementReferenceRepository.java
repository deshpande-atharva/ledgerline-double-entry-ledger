package com.ledgerline.settlement.persistence;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.CalendarHoliday;
import com.ledgerline.settlement.domain.ProcessorFeeSchedule;
import com.ledgerline.settlement.domain.RefundFeePolicy;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.util.HashSet;
import java.util.List;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Business calendars with their holidays, settlement terms and processor fee schedules. */
@Repository
public class SettlementReferenceRepository {

  /** A holiday of a calendar. */
  private final JdbcClient jdbc;

  SettlementReferenceRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * Whether PostgreSQL knows the time zone by this name; the calendar table accepts only such
   * zones, while Java also accepts ids such as fixed offsets that PostgreSQL does not list.
   */
  public boolean knownTimeZone(String zoneId) {
    return jdbc.sql("SELECT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = :zone)")
        .param("zone", zoneId)
        .query(Boolean.class)
        .single();
  }

  /** Inserts a calendar unless one with the code exists; true if it was inserted. */
  public boolean insertCalendar(String code, ZoneId zone, PrincipalId createdBy) {
    return jdbc.sql(
                "INSERT INTO ledger.business_calendars (code, time_zone, created_by_api_key_id)"
                    + " VALUES (:code, :zone, :by) ON CONFLICT (code) DO NOTHING")
            .param("code", code)
            .param("zone", zone.getId())
            .param("by", createdBy.value())
            .update()
        == 1;
  }

  public Optional<BusinessCalendar> calendar(String code) {
    Optional<String> zone =
        jdbc.sql("SELECT time_zone FROM ledger.business_calendars WHERE code = :code")
            .param("code", code)
            .query(String.class)
            .optional();
    if (zone.isEmpty()) {
      return Optional.empty();
    }
    Set<LocalDate> holidays =
        new HashSet<>(holidays(code).stream().map(CalendarHoliday::date).toList());
    return Optional.of(new BusinessCalendar(code, ZoneId.of(zone.get()), holidays));
  }

  public List<CalendarHoliday> holidays(String code) {
    return jdbc.sql(
            "SELECT holiday_date, name FROM ledger.calendar_holidays"
                + " WHERE calendar_code = :code ORDER BY holiday_date")
        .param("code", code)
        .query((rs, row) ->
            new CalendarHoliday(
                rs.getObject("holiday_date", LocalDate.class), rs.getString("name")))
        .list();
  }

  /** Adds a holiday, or renames it if the date is already one; true if it was added. */
  public boolean putHoliday(String code, LocalDate date, String name, PrincipalId by) {
    boolean added =
        jdbc.sql(
                    "INSERT INTO ledger.calendar_holidays (calendar_code, holiday_date, name,"
                        + " created_by_api_key_id) VALUES (:code, :date, :name, :by)"
                        + " ON CONFLICT (calendar_code, holiday_date) DO NOTHING")
                .param("code", code)
                .param("date", date)
                .param("name", name)
                .param("by", by.value())
                .update()
            == 1;
    if (!added) {
      jdbc.sql(
              "DELETE FROM ledger.calendar_holidays"
                  + " WHERE calendar_code = :code AND holiday_date = :date AND name <> :name")
          .param("code", code)
          .param("date", date)
          .param("name", name)
          .update();
      jdbc.sql(
              "INSERT INTO ledger.calendar_holidays (calendar_code, holiday_date, name,"
                  + " created_by_api_key_id) VALUES (:code, :date, :name, :by)"
                  + " ON CONFLICT (calendar_code, holiday_date) DO NOTHING")
          .param("code", code)
          .param("date", date)
          .param("name", name)
          .param("by", by.value())
          .update();
    }
    return added;
  }

  public boolean deleteHoliday(String code, LocalDate date) {
    return jdbc.sql(
                "DELETE FROM ledger.calendar_holidays"
                    + " WHERE calendar_code = :code AND holiday_date = :date")
            .param("code", code)
            .param("date", date)
            .update()
        == 1;
  }

  public void putTerms(SettlementTerms terms, PrincipalId by) {
    jdbc.sql(
            "INSERT INTO ledger.settlement_terms (integration_id, currency, calendar_code,"
                + " cutoff_local_time, settlement_lag_business_days, created_by_api_key_id,"
                + " updated_by_api_key_id)"
                + " VALUES (:integration, :currency, :calendar, :cutoff, :lag, :by, :by)"
                + " ON CONFLICT (integration_id, currency) DO UPDATE SET"
                + " calendar_code = EXCLUDED.calendar_code,"
                + " cutoff_local_time = EXCLUDED.cutoff_local_time,"
                + " settlement_lag_business_days = EXCLUDED.settlement_lag_business_days,"
                + " updated_by_api_key_id = EXCLUDED.updated_by_api_key_id, updated_at = now()")
        .param("integration", terms.integrationId())
        .param("currency", terms.currency().value())
        .param("calendar", terms.calendarCode())
        .param("cutoff", terms.cutoffLocalTime())
        .param("lag", terms.lagBusinessDays())
        .param("by", by.value())
        .update();
  }

  public Optional<SettlementTerms> terms(UUID integrationId, CurrencyCode currency) {
    return jdbc.sql(
            "SELECT integration_id, currency, calendar_code, cutoff_local_time,"
                + " settlement_lag_business_days FROM ledger.settlement_terms"
                + " WHERE integration_id = :integration AND currency = :currency")
        .param("integration", integrationId)
        .param("currency", currency.value())
        .query(SettlementReferenceRepository::terms)
        .optional();
  }

  public List<SettlementTerms> allTerms() {
    return jdbc.sql(
            "SELECT integration_id, currency, calendar_code, cutoff_local_time,"
                + " settlement_lag_business_days FROM ledger.settlement_terms"
                + " ORDER BY integration_id, currency")
        .query(SettlementReferenceRepository::terms)
        .list();
  }

  public void putFeeSchedule(ProcessorFeeSchedule schedule, PrincipalId by) {
    jdbc.sql(
            "INSERT INTO ledger.processor_fee_schedules (integration_id, currency, fee_bps,"
                + " fee_fixed_minor, refund_fee_policy, created_by_api_key_id,"
                + " updated_by_api_key_id)"
                + " VALUES (:integration, :currency, :bps, :fixed, :policy, :by, :by)"
                + " ON CONFLICT (integration_id, currency) DO UPDATE SET"
                + " fee_bps = EXCLUDED.fee_bps, fee_fixed_minor = EXCLUDED.fee_fixed_minor,"
                + " refund_fee_policy = EXCLUDED.refund_fee_policy,"
                + " updated_by_api_key_id = EXCLUDED.updated_by_api_key_id, updated_at = now()")
        .param("integration", schedule.integrationId())
        .param("currency", schedule.currency().value())
        .param("bps", schedule.feeBps())
        .param("fixed", schedule.feeFixedMinor())
        .param("policy", schedule.refundFeePolicy().name())
        .param("by", by.value())
        .update();
  }

  public Optional<ProcessorFeeSchedule> feeSchedule(UUID integrationId, CurrencyCode currency) {
    return jdbc.sql(
            "SELECT integration_id, currency, fee_bps, fee_fixed_minor, refund_fee_policy"
                + " FROM ledger.processor_fee_schedules"
                + " WHERE integration_id = :integration AND currency = :currency")
        .param("integration", integrationId)
        .param("currency", currency.value())
        .query((rs, row) ->
            new ProcessorFeeSchedule(
                rs.getObject("integration_id", UUID.class),
                CurrencyCode.of(rs.getString("currency")),
                rs.getInt("fee_bps"),
                rs.getLong("fee_fixed_minor"),
                RefundFeePolicy.valueOf(rs.getString("refund_fee_policy"))))
        .optional();
  }

  private static SettlementTerms terms(ResultSet rs, int row) throws SQLException {
    return new SettlementTerms(
        rs.getObject("integration_id", UUID.class),
        CurrencyCode.of(rs.getString("currency")),
        rs.getString("calendar_code"),
        rs.getObject("cutoff_local_time", LocalTime.class),
        rs.getInt("settlement_lag_business_days"));
  }
}
