package com.ledgerline.ledger;

import static com.ledgerline.ledger.LedgerScenario.usd;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.HoldState;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.time.Duration;
import java.time.Instant;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class HoldServiceIT extends SpringIntegrationTest {

  @Autowired LedgerSetupService setup;
  @Autowired PostingService posting;
  @Autowired HoldService holds;
  @Autowired BalanceService balances;
  @Autowired TransactionRepository transactions;
  @Autowired VerificationService verification;
  @Autowired JdbcClient jdbc;

  private LedgerScenario s;

  @BeforeEach
  void scenario() {
    s = new LedgerScenario(setup, posting, holds, balances);
    s.fundWallet(1_000);
  }

  @Test
  void authorizationReservesFundsAsPendingEntries() {
    Hold hold = s.authorize(300);

    assertThat(hold.state()).isEqualTo(HoldState.AUTHORIZED);
    assertThat(hold.createdBy()).isEqualTo(TestPrincipals.SYSTEM);
    assertThat(s.posted(s.wallet())).isEqualTo(1_000);
    assertThat(s.pending(s.wallet())).isEqualTo(700);
    assertThat(s.available(s.wallet())).isEqualTo(700);
    LedgerTransaction authorization = transaction(hold);
    assertThat(authorization.status()).isEqualTo(TransactionStatus.PENDING);
    assertThat(authorization.kind()).isEqualTo(TransactionKind.HOLD_AUTHORIZATION);
    assertThat(authorization.entries()).hasSize(2);
    assertClean();
  }

  @Test
  void partialCapturePostsASeparateTransactionAndReleasesTheRemainder() {
    Hold hold = s.authorize(300);

    Hold captured = holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(120));

    assertThat(captured.state()).isEqualTo(HoldState.CAPTURED);
    assertThat(captured.capturedAmount()).contains(usd(120));
    assertThat(captured.closedAt()).isPresent();
    assertThat(captured.closedBy()).contains(TestPrincipals.SYSTEM);
    LedgerTransaction capture =
        transactions.find(captured.captureTransactionId().orElseThrow()).orElseThrow();
    assertThat(capture.kind()).isEqualTo(TransactionKind.HOLD_CAPTURE);
    assertThat(capture.status()).isEqualTo(TransactionStatus.POSTED);
    assertThat(capture.effectiveAt()).isAfterOrEqualTo(hold.createdAt());
    LedgerTransaction authorization = transaction(hold);
    assertThat(authorization.status()).isEqualTo(TransactionStatus.ARCHIVED);
    assertThat(authorization.entries())
        .allSatisfy(e -> assertThat(e.status().name()).isEqualTo("DISCARDED"));
    assertThat(s.posted(s.wallet())).isEqualTo(880);
    assertThat(s.available(s.wallet())).isEqualTo(880);
    assertThat(s.posted(s.merchant())).isEqualTo(120);
    assertThat(s.pending(s.merchant())).isEqualTo(120);
    assertClean();
  }

  @Test
  void discardAdvancesTheBalanceVersionButConsumesNoAccountVersion() {
    long before = balances.current(s.wallet()).version();
    Hold hold = s.authorize(100);
    holds.release(TestPrincipals.SYSTEM, hold.id());

    assertThat(balances.current(s.wallet()).version()).isEqualTo(before + 2);
    assertThat(
            jdbc.sql("SELECT max(account_version) FROM ledger.entries WHERE account_id = :a")
                .param("a", s.wallet().value())
                .query(Long.class)
                .single())
        .isEqualTo(before + 1);
    assertThat(balances.asOfVersion(s.wallet(), before + 2).posted()).isEqualTo(usd(1_000));
    assertClean();
  }

  @Test
  void fullCaptureMovesTheWholeAmount() {
    Hold hold = s.authorize(1_000);
    assertThat(s.available(s.wallet())).isZero();

    holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(1_000));

    assertThat(s.posted(s.wallet())).isZero();
    assertThat(s.available(s.wallet())).isZero();
    assertClean();
  }

  @Test
  void releaseRestoresAvailableBalanceAndPostsNothing() {
    Hold hold = s.authorize(400);
    long transactionsBefore = transactionCount();

    Hold released = holds.release(TestPrincipals.SYSTEM, hold.id());

    assertThat(released.state()).isEqualTo(HoldState.RELEASED);
    assertThat(released.capturedAmount()).isEmpty();
    assertThat(released.closedBy()).contains(TestPrincipals.SYSTEM);
    assertThat(transactionCount()).isEqualTo(transactionsBefore);
    assertThat(s.available(s.wallet())).isEqualTo(1_000);
    assertThat(s.pending(s.wallet())).isEqualTo(1_000);
    assertClean();
  }

  @Test
  void holdCannotOverdrawANoNegativeWallet() {
    s.authorize(800);

    assertRejected(() -> s.authorize(201), LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
    assertRejected(() -> s.spendWallet(201), LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
    s.spendWallet(200);
    assertThat(s.available(s.wallet())).isZero();
    assertClean();
  }

  @Test
  void captureIsAllowedOnlyOnceAndOnlyFromAuthorized() {
    Hold captured = s.authorize(100);
    holds.capture(TestPrincipals.SYSTEM, captured.id(), usd(50));
    Hold released = s.authorize(100);
    holds.release(TestPrincipals.SYSTEM, released.id());

    assertRejected(
        () -> holds.capture(TestPrincipals.SYSTEM, captured.id(), usd(10)),
        LedgerErrorCode.HOLD_NOT_AUTHORIZED);
    assertRejected(
        () -> holds.capture(TestPrincipals.SYSTEM, released.id(), usd(10)),
        LedgerErrorCode.HOLD_NOT_AUTHORIZED);
    assertRejected(
        () -> holds.release(TestPrincipals.SYSTEM, captured.id()),
        LedgerErrorCode.HOLD_NOT_AUTHORIZED);
    assertRejected(
        () -> holds.release(TestPrincipals.SYSTEM, released.id()),
        LedgerErrorCode.HOLD_NOT_AUTHORIZED);
    assertClean();
  }

  @Test
  void captureAboveTheAuthorizedAmountOrInAnotherCurrencyIsRejected() {
    Hold hold = s.authorize(100);

    assertRejected(
        () -> holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(101)),
        LedgerErrorCode.CAPTURE_EXCEEDS_AUTHORIZED);
    assertRejected(
        () ->
            holds.capture(
                TestPrincipals.SYSTEM,
                hold.id(),
                com.ledgerline.shared.money.Money.of(
                    50, com.ledgerline.shared.money.CurrencyCode.of("EUR"))),
        LedgerErrorCode.CURRENCY_MISMATCH);
    assertRejected(
        () -> holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(0)),
        LedgerErrorCode.INVALID_AMOUNT);
    assertThat(holds.hold(hold.id()).orElseThrow().state()).isEqualTo(HoldState.AUTHORIZED);
  }

  @Test
  void invalidAuthorizationsAreRejected() {
    Instant later = Instant.now().plus(Duration.ofHours(1));
    assertRejected(
        () -> s.authorize(100, Instant.now().minusSeconds(1)), LedgerErrorCode.INVALID_HOLD_EXPIRY);
    assertRejected(
        () -> s.authorize(100, Instant.now().plus(Duration.ofDays(31))),
        LedgerErrorCode.INVALID_HOLD_EXPIRY);
    assertRejected(
        () ->
            holds.authorize(
                TestPrincipals.SYSTEM,
                new AuthorizeHoldCommand(
                    s.ledgerId(), s.wallet(), s.wallet(), usd(1), later, null, null)),
        LedgerErrorCode.HOLD_ACCOUNTS_IDENTICAL);
    assertRejected(() -> s.authorize(0, later), LedgerErrorCode.INVALID_AMOUNT);
    assertRejected(
        () -> holds.capture(TestPrincipals.SYSTEM, HoldId.random(), usd(1)),
        LedgerErrorCode.HOLD_NOT_FOUND);
  }

  @Test
  void expiryClosesDueHoldsWithTheSystemPrincipalAndSkipsOthers() {
    Hold due = s.authorize(100, Instant.now().plusSeconds(60));
    Hold notDue = s.authorize(100, Instant.now().plus(Duration.ofHours(2)));

    int expired = holds.expireDue(Instant.now().plus(Duration.ofMinutes(5)), 100);

    assertThat(expired).isGreaterThanOrEqualTo(1);
    Hold closed = holds.hold(due.id()).orElseThrow();
    assertThat(closed.state()).isEqualTo(HoldState.EXPIRED);
    assertThat(closed.closedBy()).contains(HoldService.SYSTEM_PRINCIPAL);
    assertThat(holds.hold(notDue.id()).orElseThrow().state()).isEqualTo(HoldState.AUTHORIZED);
    assertThat(s.available(s.wallet())).isEqualTo(900);
    assertRejected(
        () -> holds.capture(TestPrincipals.SYSTEM, due.id(), usd(1)),
        LedgerErrorCode.HOLD_NOT_AUTHORIZED);
    assertClean();
  }

  @Test
  void captureAfterTheExpiryTimeIsRejectedEvenBeforeTheJobRuns() throws InterruptedException {
    Hold hold = s.authorize(100, Instant.now().plusMillis(1_500));
    Thread.sleep(1_600);

    assertRejected(
        () -> holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(100)),
        LedgerErrorCode.HOLD_EXPIRED);
    assertThat(holds.release(TestPrincipals.SYSTEM, hold.id()).state())
        .isEqualTo(HoldState.RELEASED);
    assertClean();
  }

  private LedgerTransaction transaction(Hold hold) {
    return transactions.find(hold.authorizationTransactionId()).orElseThrow();
  }

  private long transactionCount() {
    return jdbc.sql("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :l")
        .param("l", s.ledgerId().value())
        .query(Long.class)
        .single();
  }

  private void assertClean() {
    VerificationRun run = verification.run(s.ledgerId(), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }

  static void assertRejected(ThrowingCallable call, LedgerErrorCode code) {
    assertThatThrownBy(call)
        .isInstanceOf(LedgerException.class)
        .satisfies(e -> assertThat(((LedgerException) e).code()).isEqualTo(code));
  }
}
