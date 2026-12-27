package com.ledgerline.verification;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.shared.money.CurrencyCode;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * With scheduling enabled, ledgers are verified a few per tick, least recently verified first, and
 * the runs are recorded; a new ledger has never been verified, so it is verified at the next tick.
 */
@SpringBootTest(
    webEnvironment = SpringBootTest.WebEnvironment.NONE,
    properties = {
      "ledgerline.verification.schedule.enabled=true",
      "ledgerline.verification.schedule.initial-delay=PT0.2S",
      "ledgerline.verification.schedule.interval=PT0.5S",
      "ledgerline.verification.schedule.max-ledgers-per-tick=3"
    })
class VerificationSchedulerIT extends SpringIntegrationTest {

  @Autowired LedgerSetupService setup;
  @Autowired JdbcClient jdbc;

  @Test
  void scheduledRunsAreRecordedForNewLedgers() throws InterruptedException {
    LedgerChart chart =
        setup.createLedger("scheduled-" + UUID.randomUUID(), CurrencyCode.of("USD"));
    long deadline = System.nanoTime() + 60_000_000_000L;
    long runs = 0;
    while (runs == 0 && System.nanoTime() < deadline) {
      Thread.sleep(100);
      runs =
          jdbc.sql(
                  "SELECT count(*) FROM ledger.verification_runs WHERE ledger_id = :id"
                      + " AND trigger_kind = 'SCHEDULED' AND status = 'PASSED'"
                      + " AND requested_by_api_key_id IS NULL")
              .param("id", chart.ledger().id().value())
              .query(Long.class)
              .single();
    }
    assertThat(runs).isPositive();
  }
}
