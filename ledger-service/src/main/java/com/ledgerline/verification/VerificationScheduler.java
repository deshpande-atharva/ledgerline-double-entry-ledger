package com.ledgerline.verification;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import java.time.Clock;
import java.time.Instant;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

/**
 * Verifies ledgers at a fixed delay when {@code ledgerline.verification.schedule.enabled}. Each
 * tick re-reads every ledger and the time it was last verified, and verifies at most {@code
 * max-ledgers-per-tick} of them in {@link FairVerificationOrder}: never-verified ledgers first,
 * then the least recently verified. A ledger counts as verified once a run of it is recorded,
 * whatever the outcome, or once this scheduler has attempted it, so a ledger that fails or cannot
 * be checked does not keep its place at the front.
 */
@Configuration(proxyBeanMethods = false)
@EnableScheduling
@ConditionalOnBooleanProperty("ledgerline.verification.schedule.enabled")
class VerificationScheduler {

  private static final Logger log = LoggerFactory.getLogger(VerificationScheduler.class);

  private final VerificationService verification;
  private final LedgerQueryService ledgers;
  private final VerificationRunRepository runs;
  private final Clock clock;
  private final int perTick;
  private final Map<LedgerId, Instant> attempted = new ConcurrentHashMap<>();

  VerificationScheduler(
      VerificationService verification,
      LedgerQueryService ledgers,
      VerificationRunRepository runs,
      Clock clock,
      @Value("${ledgerline.verification.schedule.max-ledgers-per-tick:50}") int perTick) {
    if (perTick < 1) {
      throw new IllegalArgumentException(
          "ledgerline.verification.schedule.max-ledgers-per-tick must be at least 1");
    }
    this.verification = verification;
    this.ledgers = ledgers;
    this.runs = runs;
    this.clock = clock;
    this.perTick = perTick;
  }

  @Scheduled(
      initialDelayString = "${ledgerline.verification.schedule.initial-delay:PT1M}",
      fixedDelayString = "${ledgerline.verification.schedule.interval:PT5M}")
  void verifyDueLedgers() {
    for (LedgerId ledgerId : due()) {
      attempted.put(ledgerId, clock.instant());
      verify(ledgerId);
    }
  }

  private List<LedgerId> due() {
    Map<LedgerId, Instant> last = new HashMap<>();
    runs.lastFinishedByLedger().forEach((id, at) -> last.put(LedgerId.of(id), at));
    attempted.forEach((id, at) -> last.merge(id, at, (a, b) -> a.isAfter(b) ? a : b));
    return FairVerificationOrder.next(ledgers.ledgerIds(), last, perTick);
  }

  private void verify(LedgerId ledgerId) {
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
