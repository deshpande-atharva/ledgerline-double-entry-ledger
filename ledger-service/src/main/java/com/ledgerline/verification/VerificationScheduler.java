package com.ledgerline.verification;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

/** Verifies every ledger at a fixed delay when {@code ledgerline.verification.schedule.enabled}. */
@Configuration(proxyBeanMethods = false)
@EnableScheduling
@ConditionalOnBooleanProperty("ledgerline.verification.schedule.enabled")
class VerificationScheduler {

  private static final Logger log = LoggerFactory.getLogger(VerificationScheduler.class);

  private final VerificationService verification;
  private final LedgerQueryService ledgers;

  VerificationScheduler(VerificationService verification, LedgerQueryService ledgers) {
    this.verification = verification;
    this.ledgers = ledgers;
  }

  @Scheduled(
      initialDelayString = "${ledgerline.verification.schedule.initial-delay:PT1M}",
      fixedDelayString = "${ledgerline.verification.schedule.interval:PT5M}")
  void verifyAllLedgers() {
    for (LedgerId ledgerId : ledgers.ledgerIds()) {
      try {
        VerificationRun run = verification.run(ledgerId, VerificationRun.Trigger.SCHEDULED, null);
        if (run.status() == VerificationRun.Status.FAILED) {
          log.error(
              "Verification run {} of ledger {} found {} violations",
              run.id(),
              ledgerId,
              run.violations().size());
        }
      } catch (RuntimeException e) {
        log.error("Verification of ledger {} could not complete", ledgerId, e);
      }
    }
  }
}
