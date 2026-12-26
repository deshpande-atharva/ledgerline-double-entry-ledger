package com.ledgerline.payouts.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.persistence.PayoutRepository;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository.LedgerCurrency;
import java.time.Clock;
import java.time.LocalDate;
import java.time.ZoneOffset;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

/**
 * Launches the payout jobs when {@code ledgerline.payouts.scheduler.enabled}: for every ledger and
 * currency with an enabled merchant, the assembly of the catch-up days before today (UTC), oldest
 * first, and of today once the UTC time is past {@code assemble-after}, each followed by the file
 * job when the date has CREATED payouts. Each merchant decides on its own calendar whether a date
 * is one of its payout dates; a completed assembly is a no-op.
 */
@Configuration(proxyBeanMethods = false)
@EnableScheduling
@ConditionalOnBooleanProperty("ledgerline.payouts.scheduler.enabled")
class PayoutScheduling {

  private static final Logger log = LoggerFactory.getLogger(PayoutScheduling.class);

  private final PayoutJobService jobs;
  private final PayoutSettingsRepository settings;
  private final PayoutRepository payouts;
  private final PayoutProperties properties;
  private final Clock clock;

  PayoutScheduling(
      PayoutJobService jobs,
      PayoutSettingsRepository settings,
      PayoutRepository payouts,
      PayoutProperties properties,
      Clock clock) {
    this.jobs = jobs;
    this.settings = settings;
    this.payouts = payouts;
    this.properties = properties;
    this.clock = clock;
  }

  @Scheduled(
      initialDelayString = "${ledgerline.payouts.scheduler.initial-delay:PT2M}",
      fixedDelayString = "${ledgerline.payouts.scheduler.interval:PT15M}")
  void run() {
    java.time.ZonedDateTime now = clock.instant().atZone(ZoneOffset.UTC);
    LocalDate today = now.toLocalDate();
    int newest = now.toLocalTime().isBefore(properties.scheduler().assembleAfter()) ? 1 : 0;
    for (LedgerCurrency lc : settings.enabledLedgerCurrencies()) {
      LedgerId ledgerId = LedgerId.of(lc.ledgerId());
      for (int back = properties.scheduler().catchUpDays(); back >= newest; back--) {
        LocalDate date = today.minusDays(back);
        try {
          jobs.launchAssembly(ledgerId, lc.currency(), date, PayoutJobService.SYSTEM_PRINCIPAL);
          if (payouts.countCreated(lc.ledgerId(), lc.currency(), date) > 0) {
            jobs.launchFile(ledgerId, lc.currency(), date, PayoutJobService.SYSTEM_PRINCIPAL);
          }
        } catch (PayoutException e) {
          log.warn(
              "Payout jobs of ledger {} {} {} not launched: {}",
              ledgerId,
              lc.currency().value(),
              date,
              e.getMessage());
        } catch (RuntimeException e) {
          log.error(
              "Payout jobs of ledger {} {} {} failed; the next run retries",
              ledgerId,
              lc.currency().value(),
              date,
              e);
        }
      }
    }
  }
}
