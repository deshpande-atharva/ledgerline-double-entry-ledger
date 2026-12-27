package com.ledgerline.settlement.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.domain.ProcessorIntegration;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.CalendarHoliday;
import com.ledgerline.settlement.domain.ProcessorFeeSchedule;
import com.ledgerline.settlement.domain.RefundFeePolicy;
import com.ledgerline.settlement.domain.SettlementBatch;
import com.ledgerline.settlement.domain.SettlementBatchStatus;
import com.ledgerline.settlement.domain.SettlementErrorCode;
import com.ledgerline.settlement.domain.SettlementException;
import com.ledgerline.settlement.domain.SettlementItem;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.settlement.persistence.SettlementBatchRepository;
import com.ledgerline.settlement.persistence.SettlementReferenceRepository;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.DateTimeException;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.regex.Pattern;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/** Calendars, settlement terms and fee schedules, and read access to settlement batches. */
@Service
public class SettlementAdminService {

  private static final Pattern CODE = Pattern.compile("^[A-Z0-9][A-Z0-9_-]{0,31}$");

  private final SettlementReferenceRepository references;
  private final SettlementBatchRepository batches;
  private final PaymentAdminService payments;

  SettlementAdminService(
      SettlementReferenceRepository references,
      SettlementBatchRepository batches,
      PaymentAdminService payments) {
    this.references = references;
    this.batches = batches;
    this.payments = payments;
  }

  /** A calendar and its holidays. */
  public record CalendarView(BusinessCalendar calendar, List<CalendarHoliday> holidays) {}

  /**
   * Creates a calendar. Calendars are immutable apart from their holidays.
   *
   * @throws SettlementException INVALID_CALENDAR for a malformed code or unknown time zone,
   *     DUPLICATE_CALENDAR when the code exists
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public CalendarView createCalendar(String code, String timeZone, PrincipalId principal) {
    if (code == null || !CODE.matcher(code).matches()) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_CALENDAR,
          "code must be 1 to 32 upper-case letters, digits, '_' or '-'");
    }
    ZoneId zone;
    try {
      zone = ZoneId.of(timeZone);
    } catch (DateTimeException | NullPointerException e) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_CALENDAR, "unknown time zone " + timeZone);
    }
    if (!references.knownTimeZone(zone.getId())) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_CALENDAR,
          "time zone %s is not in the database's zone list; use a region id such as Europe/Berlin or Etc/GMT-6"
              .formatted(timeZone));
    }
    if (!references.insertCalendar(code, zone, principal)) {
      throw new SettlementException(
          SettlementErrorCode.DUPLICATE_CALENDAR, "calendar " + code + " already exists");
    }
    return calendar(code).orElseThrow();
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<CalendarView> calendar(String code) {
    return references.calendar(code).map(c -> new CalendarView(c, references.holidays(code)));
  }

  /**
   * Adds a holiday, or renames an existing one. Settlement dates already assigned to batches do not
   * change.
   *
   * @return true when the holiday was added, false when it existed
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public boolean putHoliday(String code, LocalDate date, String name, PrincipalId principal) {
    requireCalendar(code);
    if (name == null || name.isBlank() || name.strip().length() > 200) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_CALENDAR, "a holiday name has 1 to 200 characters");
    }
    return references.putHoliday(code, date, name.strip(), principal);
  }

  @Transactional(isolation = Isolation.READ_COMMITTED)
  public void deleteHoliday(String code, LocalDate date) {
    requireCalendar(code);
    if (!references.deleteHoliday(code, date)) {
      throw new SettlementException(
          SettlementErrorCode.HOLIDAY_NOT_FOUND, date + " is not a holiday of " + code);
    }
  }

  /** Sets the settlement terms of an integration for a currency; future assignments use them. */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public SettlementTerms putTerms(
      String integrationCode,
      CurrencyCode currency,
      String calendarCode,
      LocalTime cutoff,
      int lagBusinessDays,
      PrincipalId principal) {
    ProcessorIntegration integration = integration(integrationCode);
    requireCalendar(calendarCode);
    SettlementTerms terms =
        new SettlementTerms(integration.id(), currency, calendarCode, cutoff, lagBusinessDays);
    references.putTerms(terms, principal);
    return references.terms(integration.id(), currency).orElseThrow();
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public SettlementTerms terms(String integrationCode, CurrencyCode currency) {
    return references
        .terms(integration(integrationCode).id(), currency)
        .orElseThrow(() ->
            new SettlementException(
                SettlementErrorCode.SETTLEMENT_TERMS_NOT_FOUND,
                integrationCode + " has no settlement terms for " + currency));
  }

  /** Sets the processor fee schedule of an integration for a currency. */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public ProcessorFeeSchedule putFeeSchedule(
      String integrationCode,
      CurrencyCode currency,
      int feeBps,
      long feeFixedMinor,
      RefundFeePolicy refundFeePolicy,
      PrincipalId principal) {
    ProcessorIntegration integration = integration(integrationCode);
    ProcessorFeeSchedule schedule =
        new ProcessorFeeSchedule(
            integration.id(), currency, feeBps, feeFixedMinor, refundFeePolicy);
    references.putFeeSchedule(schedule, principal);
    return references.feeSchedule(integration.id(), currency).orElseThrow();
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public ProcessorFeeSchedule feeSchedule(String integrationCode, CurrencyCode currency) {
    return references
        .feeSchedule(integration(integrationCode).id(), currency)
        .orElseThrow(() ->
            new SettlementException(
                SettlementErrorCode.FEE_SCHEDULE_NOT_FOUND,
                integrationCode + " has no fee schedule for " + currency));
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<SettlementBatch> batch(UUID id) {
    return batches.find(id);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<SettlementBatch> batches(
      LedgerId ledgerId,
      Optional<String> integrationCode,
      Optional<CurrencyCode> currency,
      Optional<SettlementBatchStatus> status,
      Optional<LocalDate> from,
      Optional<LocalDate> to,
      Optional<LocalDate> afterDate,
      Optional<UUID> afterId,
      int limit) {
    return batches.page(
        ledgerId, integrationCode, currency, status, from, to, afterDate, afterId, limit);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<SettlementItem> items(UUID batchId, Optional<UUID> afterId, int limit) {
    return batches.items(batchId, afterId, limit);
  }

  private ProcessorIntegration integration(String code) {
    return payments
        .integration(code)
        .orElseThrow(() ->
            new SettlementException(
                SettlementErrorCode.INTEGRATION_NOT_FOUND,
                "processor integration " + code + " does not exist"));
  }

  private void requireCalendar(String code) {
    if (references.calendar(code).isEmpty()) {
      throw new SettlementException(
          SettlementErrorCode.CALENDAR_NOT_FOUND, "calendar " + code + " does not exist");
    }
  }
}
