package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyLong;
import static org.mockito.ArgumentMatchers.anyString;
import static org.mockito.Mockito.doCallRealMethod;
import static org.mockito.Mockito.doThrow;
import static org.mockito.Mockito.reset;

import com.ledgerline.ledger.application.BankPostings;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean;
import org.springframework.test.util.AopTestUtils;
import tools.jackson.databind.JsonNode;

/**
 * A job that fails mid-parse or mid-reconciliation leaves nothing behind: each step commits in one
 * transaction, so a retry resumes at the failed step and stages and posts every line exactly once.
 */
class ReconciliationRestartIT extends ReconciliationTestSupport {

  private static final String RR_A = "RR-A";
  private static final LocalDate DAY = LocalDate.of(2026, 12, 23);

  @MockitoSpyBean InboundFileRepository files;
  @MockitoSpyBean BankPostings postings;

  @AfterEach
  void restore() {
    reset((Object) AopTestUtils.getTargetObject(files), AopTestUtils.getTargetObject(postings));
  }

  private Response retry(UUID ledgerId, UUID fileId) {
    return post("/v1/ledgers/" + ledgerId + "/inbound-files/" + fileId + "/reconcile", admin, null);
  }

  @Test
  void aCrashWhileStagingLeavesNoLinesAndTheRetryStagesThemOnce() {
    UUID ledgerId = createLedger(admin, "USD").ledgerId();
    InboundFileRepository target = AopTestUtils.getTargetObject(files);
    doThrow(new IllegalStateException("crash while staging"))
        .doCallRealMethod()
        .when(target)
        .markParsed(any(), any(), any());
    String content =
        statement(
            "USD",
            DAY,
            0,
            List.of(
                "2026-12-23,C-1,INCOMING TRANSFER,100,REF-1",
                "2026-12-23,C-2,INCOMING TRANSFER,200,REF-2"));

    JsonNode failed = uploaded(ledgerId, "BANK_STATEMENT", BANK, content);

    assertThat(failed.path("status").asString()).isEqualTo("RECEIVED");
    assertThat(failed.path("job").path("status").asString()).isEqualTo("FAILED");
    assertThat(staged("bank_statement_lines", fileId(failed))).isZero();
    assertThat(breaks(ledgerId, "")).isEmpty();

    Response retried = retry(ledgerId, fileId(failed));
    assertThat(retried.status()).as(retried.text()).isEqualTo(200);
    assertThat(retried.json().path("status").asString()).isEqualTo("RECONCILED");
    assertThat(staged("bank_statement_lines", fileId(failed))).isEqualTo(2);
    assertThat(breaks(ledgerId, "")).hasSize(2);
    assertThat(
            count(
                "SELECT count(*) FROM ledger.outbox_events WHERE aggregate_id = ?"
                    + " AND event_type = 'InboundFileIngested'",
                fileId(failed)))
        .isEqualTo(1);
  }

  @Test
  void aJobLeftRunningByAProcessThatDiedIsResumedByTheRetry() throws Exception {
    UUID ledgerId = createLedger(admin, "USD").ledgerId();
    InboundFileRepository target = AopTestUtils.getTargetObject(files);
    doThrow(new IllegalStateException("killed while staging"))
        .doCallRealMethod()
        .when(target)
        .markParsed(any(), any(), any());
    String content =
        statement(
            "USD",
            DAY,
            0,
            List.of(
                "2026-12-23,D-1,INCOMING TRANSFER,300,REF-3",
                "2026-12-23,D-2,INCOMING TRANSFER,400,REF-4"));
    JsonNode interrupted = uploaded(ledgerId, "BANK_STATEMENT", BANK, content);
    long executionId = interrupted.path("job").path("executionId").asLong();
    leaveAsAKilledProcessWould(executionId);

    Response retried = retry(ledgerId, fileId(interrupted));

    assertThat(retried.status()).as(retried.text()).isEqualTo(200);
    assertThat(retried.json().path("status").asString()).isEqualTo("RECONCILED");
    assertThat(retried.json().path("job").path("status").asString()).isEqualTo("COMPLETED");
    assertThat(staged("bank_statement_lines", fileId(interrupted))).isEqualTo(2);
    assertThat(breaks(ledgerId, "")).hasSize(2);
    assertThat(
            count(
                "SELECT count(*) FROM batch.batch_job_execution WHERE job_execution_id = ?"
                    + " AND status = 'FAILED' AND end_time IS NOT NULL",
                executionId))
        .isEqualTo(1);
  }

  private static void leaveAsAKilledProcessWould(long executionId) throws Exception {
    try (Connection c = connectAsOwner();
        PreparedStatement job =
            c.prepareStatement(
                "UPDATE batch.batch_job_execution SET status = 'STARTED', exit_code = 'UNKNOWN',"
                    + " exit_message = '', end_time = NULL WHERE job_execution_id = ?");
        PreparedStatement steps =
            c.prepareStatement(
                "UPDATE batch.batch_step_execution SET status = 'STARTED', exit_code = 'EXECUTING',"
                    + " exit_message = '', end_time = NULL"
                    + " WHERE job_execution_id = ? AND status = 'FAILED'")) {
      job.setLong(1, executionId);
      assertThat(job.executeUpdate()).isEqualTo(1);
      steps.setLong(1, executionId);
      assertThat(steps.executeUpdate()).isEqualTo(1);
    }
  }

  @Test
  void aCrashAfterSomePostingsRollsThemBackAndTheRetryPostsEachLineOnce() {
    Setup s = setUp(RR_A, SIM_A, "USD", 0, "0");
    UUID payment = capturedCard(s, "60.00", "USD");
    settle(RR_A, s.ledgerId(), "USD", List.of(captureTransaction(payment)));
    LocalDate d = settlementDateOf(List.of(captureTransaction(payment)));
    BankPostings target = AopTestUtils.getTargetObject(postings);
    doThrow(new IllegalStateException("crash after the deposit"))
        .doCallRealMethod()
        .when(target)
        .postFee(any(), any(), any(), anyLong(), anyString(), anyString());
    String content =
        statement(
            "USD",
            d,
            0,
            List.of(
                d + ",K-1,PROCESSOR SETTLEMENT,6000," + depositReference(RR_A, d),
                d + ",K-2,SERVICE ACCOUNT FEE,-100,FEE"));

    JsonNode failed = uploaded(s.ledgerId(), "BANK_STATEMENT", BANK, content);

    assertThat(failed.path("status").asString()).isEqualTo("PARSED");
    assertThat(failed.path("job").path("failure").asString()).contains("crash after the deposit");
    assertThat(bankTransactions(s.ledgerId())).isZero();
    assertThat(
            count(
                "SELECT count(*) FROM ledger.bank_statement_lines WHERE file_id = ?"
                    + " AND classification IS NOT NULL",
                fileId(failed)))
        .isZero();
    assertThat(postedBalance(s.bankCash())).isZero();

    Response retried = retry(s.ledgerId(), fileId(failed));
    assertThat(retried.json().path("status").asString()).isEqualTo("RECONCILED");
    assertThat(classifications("bank_statement_lines", fileId(failed)))
        .containsExactly("DEPOSIT_MATCHED", "FEE_MATCHED");
    assertThat(bankTransactions(s.ledgerId())).isEqualTo(2);
    assertThat(postedBalance(s.bankCash())).isEqualTo(5_900);
    assertThat(retry(s.ledgerId(), fileId(failed)).status()).isEqualTo(200);
    assertThat(bankTransactions(s.ledgerId())).isEqualTo(2);
    assertVerifiesClean(s.ledgerId());
    doCallRealMethod()
        .when(target)
        .postFee(any(), any(), any(), anyLong(), anyString(), anyString());
  }
}
