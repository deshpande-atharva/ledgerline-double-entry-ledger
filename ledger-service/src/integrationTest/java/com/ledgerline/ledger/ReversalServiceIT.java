package com.ledgerline.ledger;

import static com.ledgerline.ledger.HoldServiceIT.assertRejected;
import static com.ledgerline.ledger.LedgerScenario.usd;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.SUSPENSE;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.WRITE_OFF_EXPENSE;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.tuple;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class ReversalServiceIT extends SpringIntegrationTest {

  @Autowired LedgerSetupService setup;
  @Autowired PostingService posting;
  @Autowired HoldService holds;
  @Autowired BalanceService balances;
  @Autowired ReversalService reversals;
  @Autowired TransactionRepository transactions;
  @Autowired VerificationService verification;

  private LedgerScenario s;

  @BeforeEach
  void scenario() {
    s = new LedgerScenario(setup, posting, holds, balances);
  }

  @Test
  void reversalMirrorsTheTargetAndRestoresBalances() {
    PostingResult funding = s.fundWallet(500);

    LedgerTransaction reversal =
        reversals.reverse(TestPrincipals.SYSTEM, funding.transactionId(), "undo", null);

    assertThat(reversal.kind()).isEqualTo(TransactionKind.REVERSAL);
    assertThat(reversal.createdBy()).isEqualTo(TestPrincipals.SYSTEM);
    assertThat(reversal.reversesTransactionId()).contains(funding.transactionId());
    assertThat(reversal.entries())
        .extracting(e -> e.accountId(), e -> e.direction(), e -> e.amount())
        .containsExactlyInAnyOrder(
            tuple(s.cash(), Direction.CREDIT, usd(500)),
            tuple(s.wallet(), Direction.DEBIT, usd(500)));
    assertThat(s.posted(s.wallet())).isZero();
    assertThat(s.posted(s.cash())).isZero();
    assertClean();
  }

  @Test
  void aTransactionIsReversedAtMostOnceAndAReversalIsNeverReversed() {
    PostingResult funding = s.fundWallet(500);
    LedgerTransaction reversal =
        reversals.reverse(TestPrincipals.SYSTEM, funding.transactionId(), null, null);

    assertRejected(
        () -> reversals.reverse(TestPrincipals.SYSTEM, funding.transactionId(), null, null),
        LedgerErrorCode.TRANSACTION_ALREADY_REVERSED);
    assertRejected(
        () -> reversals.reverse(TestPrincipals.SYSTEM, reversal.id(), null, null),
        LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE);
    assertClean();
  }

  @Test
  void pendingAndArchivedTransactionsAreNotReversible() {
    s.fundWallet(500);
    Hold open = s.authorize(100);
    Hold released = s.authorize(100);
    holds.release(TestPrincipals.SYSTEM, released.id());

    assertRejected(
        () ->
            reversals.reverse(TestPrincipals.SYSTEM, open.authorizationTransactionId(), null, null),
        LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE);
    assertRejected(
        () ->
            reversals.reverse(
                TestPrincipals.SYSTEM, released.authorizationTransactionId(), null, null),
        LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE);
    assertRejected(
        () -> reversals.reverse(TestPrincipals.SYSTEM, TransactionId.random(), null, null),
        LedgerErrorCode.TRANSACTION_NOT_FOUND);
  }

  @Test
  void aCaptureCanBeReversed() {
    s.fundWallet(500);
    Hold hold = s.authorize(200);
    Hold captured = holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(150));

    reversals.reverse(
        TestPrincipals.SYSTEM, captured.captureTransactionId().orElseThrow(), "refund", null);

    assertThat(s.posted(s.wallet())).isEqualTo(500);
    assertThat(s.available(s.wallet())).isEqualTo(500);
    assertClean();
  }

  @Test
  void reversalThatWouldOverdrawAWalletIsRejected() {
    s.fundWallet(500);
    PostingResult refundToMerchant = s.transfer(s.merchant(), s.wallet(), 100);
    s.spendWallet(600);

    assertRejected(
        () ->
            reversals.reverse(TestPrincipals.SYSTEM, refundToMerchant.transactionId(), null, null),
        LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
    assertClean();
  }

  @Test
  void reversalEffectiveTimeMustNotPrecedeTheTargetOrFallOutsideAnOpenPeriod() {
    PostingResult funding = s.fundWallet(500);

    assertRejected(
        () ->
            reversals.reverse(
                TestPrincipals.SYSTEM,
                funding.transactionId(),
                null,
                funding.effectiveAt().minusSeconds(1)),
        LedgerErrorCode.REVERSAL_EFFECTIVE_BEFORE_TARGET);
    assertRejected(
        () ->
            reversals.reverse(
                TestPrincipals.SYSTEM,
                funding.transactionId(),
                null,
                Instant.now().plus(Duration.ofDays(1))),
        LedgerErrorCode.EFFECTIVE_AT_IN_FUTURE);
  }

  @Test
  void adjustmentRequiresAReasonAndMayLinkToATransactionOfTheSameLedger() throws Exception {
    PostingResult funding = s.fundWallet(500);
    assertRejected(
        () -> adjustment(funding.transactionId(), "over the threshold"),
        LedgerErrorCode.ADJUSTMENT_REQUIRES_APPROVAL);
    setAdjustmentThreshold(s.ledgerId().value(), "USD", 5);
    PostingResult adjustment =
        posting.post(
            TestPrincipals.SYSTEM,
            new PostingCommand(
                s.ledgerId(),
                "write off",
                null,
                List.of(
                    EntryLine.debit(s.id(WRITE_OFF_EXPENSE), usd(5)),
                    EntryLine.credit(s.id(SUSPENSE), usd(5))),
                null,
                null,
                TransactionKind.ADJUSTMENT,
                funding.transactionId(),
                "rounding difference"));

    LedgerTransaction stored = transactions.find(adjustment.transactionId()).orElseThrow();
    assertThat(stored.kind()).isEqualTo(TransactionKind.ADJUSTMENT);
    assertThat(stored.adjustsTransactionId()).contains(funding.transactionId());
    assertThat(stored.reason()).contains("rounding difference");

    assertRejected(() -> adjustment(null, null), LedgerErrorCode.ADJUSTMENT_REASON_REQUIRED);
    assertRejected(() -> adjustment(null, " "), LedgerErrorCode.ADJUSTMENT_REASON_REQUIRED);
    LedgerScenario other = new LedgerScenario(setup, posting, holds, balances);
    PostingResult foreign = other.fundWallet(1);
    assertRejected(
        () -> adjustment(foreign.transactionId(), "cross ledger"),
        LedgerErrorCode.TRANSACTION_NOT_FOUND);
    assertClean();
  }

  @Test
  void holdAndReversalKindsCannotBePostedDirectly() {
    for (TransactionKind kind :
        List.of(
            TransactionKind.HOLD_AUTHORIZATION,
            TransactionKind.HOLD_CAPTURE,
            TransactionKind.REVERSAL,
            TransactionKind.FX_CONVERSION)) {
      assertRejected(
          () ->
              posting.post(
                  TestPrincipals.SYSTEM,
                  new PostingCommand(
                      s.ledgerId(),
                      "direct",
                      null,
                      List.of(
                          EntryLine.debit(s.cash(), usd(1)), EntryLine.credit(s.wallet(), usd(1))),
                      null,
                      null,
                      kind,
                      null,
                      null)),
          LedgerErrorCode.TRANSACTION_KIND_NOT_ALLOWED);
    }
  }

  private PostingResult adjustment(TransactionId adjusts, String reason) {
    return posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            s.ledgerId(),
            "adjustment",
            null,
            List.of(
                EntryLine.debit(s.id(WRITE_OFF_EXPENSE), usd(1)),
                EntryLine.credit(s.id(SUSPENSE), usd(1))),
            null,
            null,
            TransactionKind.ADJUSTMENT,
            adjusts,
            reason));
  }

  private void assertClean() {
    assertThat(verification.run(s.ledgerId(), VerificationRun.Trigger.ON_DEMAND, null).violations())
        .isEmpty();
  }
}
