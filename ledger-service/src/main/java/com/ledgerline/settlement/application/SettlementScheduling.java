package com.ledgerline.settlement.application;

import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementException;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.settlement.persistence.SettlementReferenceRepository;
import java.time.Clock;
import java.time.Instant;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

/**
 * Launches the settlement job of every batch that is due, when {@code
 * ledgerline.settlement.scheduler.enabled}. A settlement date is due once the cutoff of its last
 * trade day plus the grace period has passed; the latest due date and the business days before it
 * within the catch-up window are launched, oldest first. Launching a completed batch is a no-op.
 */
@Configuration(proxyBeanMethods = false)
@EnableScheduling
@ConditionalOnBooleanProperty("ledgerline.settlement.scheduler.enabled")
class SettlementScheduling {

  private static final Logger log = LoggerFactory.getLogger(SettlementScheduling.class);

  private final SettlementJobService jobs;
  private final SettlementReferenceRepository references;
  private final PaymentAdminService payments;
  private final SettlementSettings settings;
  private final Clock clock;

  SettlementScheduling(
      SettlementJobService jobs,
      SettlementReferenceRepository references,
      PaymentAdminService payments,
      SettlementSettings settings,
      Clock clock) {
    this.jobs = jobs;
    this.references = references;
    this.payments = payments;
    this.settings = settings;
    this.clock = clock;
  }

  @Scheduled(
      initialDelayString = "${ledgerline.settlement.scheduler.initial-delay:PT1M}",
      fixedDelayString = "${ledgerline.settlement.scheduler.interval:PT5M}")
  void run() {
    Instant now = clock.instant();
    for (SettlementTerms terms : references.allTerms()) {
      try {
        launchDue(terms, now);
      } catch (RuntimeException e) {
        log.error(
            "Settlement jobs of integration {} {} did not run; the next run retries",
            terms.integrationId(),
            terms.currency().value(),
            e);
      }
    }
  }

  private void launchDue(SettlementTerms terms, Instant now) {
    Optional<BusinessCalendar> calendar = references.calendar(terms.calendarCode());
    if (calendar.isEmpty()) {
      return;
    }
    List<LocalDate> dates = dueDates(terms, calendar.get(), now);
    for (Processor processor : payments.processorsOfIntegration(terms.integrationId())) {
      if (!processor.currency().equals(terms.currency())) {
        continue;
      }
      String code = processor.code();
      for (LocalDate date : dates) {
        try {
          jobs.launch(
              code,
              processor.ledgerId(),
              terms.currency(),
              date,
              SettlementJobService.SYSTEM_PRINCIPAL);
        } catch (SettlementException e) {
          log.warn(
              "Settlement job {} {} {} not launched: {}",
              code,
              terms.currency().value(),
              date,
              e.getMessage());
        }
      }
    }
  }

  /** The due settlement dates within the catch-up window, oldest first. */
  private List<LocalDate> dueDates(SettlementTerms terms, BusinessCalendar calendar, Instant now) {
    LocalDate candidate =
        now.atZone(calendar.zone()).toLocalDate().plusDays(terms.lagBusinessDays() * 2L + 14);
    if (!calendar.isBusinessDay(candidate)) {
      candidate = calendar.previousBusinessDay(candidate);
    }
    while (SettlementDates.settledBefore(candidate, terms, calendar)
        .plus(settings.scheduler().grace())
        .isAfter(now)) {
      candidate = calendar.previousBusinessDay(candidate);
    }
    List<LocalDate> dates = new ArrayList<>();
    LocalDate date = candidate;
    for (int i = 0; i <= settings.scheduler().catchUpDays(); i++) {
      dates.addFirst(date);
      date = calendar.previousBusinessDay(date);
    }
    return dates;
  }
}
