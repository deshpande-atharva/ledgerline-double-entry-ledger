package com.ledgerline.ledger;

import static com.ledgerline.ledger.HoldServiceIT.assertRejected;
import static com.ledgerline.ledger.LedgerScenario.usd;
import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PeriodService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.ClosingBalance;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldState;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.PeriodStatus;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.time.Clock;
import java.time.Instant;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.util.List;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Primary;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class PeriodServiceIT extends SpringIntegrationTest {

  private static final Instant JAN = Instant.parse("2020-01-01T00:00:00Z");
  private static final Instant FEB = Instant.parse("2020-02-01T00:00:00Z");
  private static final Instant MAR = Instant.parse("2020-03-01T00:00:00Z");

  @TestConfiguration
  static class Clocks {
    @Bean
    @Primary
    MutableClock mutableClock() {
      return new MutableClock();
    }
  }

  @Autowired MutableClock clock;
  @Autowired LedgerSetupService setup;
  @Autowired PostingService posting;
  @Autowired HoldService holds;
  @Autowired BalanceService balances;
  @Autowired PeriodService periods;
  @Autowired ReversalService reversals;
  @Autowired VerificationService verification;
  @Autowired Clock injected;

  private LedgerScenario s;

  @BeforeEach
  void scenario() {
    clock.reset();
    s = new LedgerScenario(setup, posting, holds, balances);
  }

  @AfterEach
  void resetClock() {
    clock.reset();
  }

  @Test
  void ledgerCreationOpensTheCurrentAndNextUtcMonth() {
    YearMonth current = YearMonth.now(ZoneOffset.UTC);

    assertThat(injected).isSameAs(clock);
    assertThat(periods.periods(s.ledgerId()))
        .extracting(AccountingPeriod::startsAt, AccountingPeriod::endsAt, AccountingPeriod::status)
        .containsExactly(
            org.assertj.core.api.Assertions.tuple(
                start(current), start(current.plusMonths(1)), PeriodStatus.OPEN),
            org.assertj.core.api.Assertions.tuple(
                start(current.plusMonths(1)), start(current.plusMonths(2)), PeriodStatus.OPEN));
  }

  @Test
  void overlappingOrInvalidPeriodsAreRejected() {
    YearMonth current = YearMonth.now(ZoneOffset.UTC);

    assertRejected(
        () ->
            periods.open(s.ledgerId(), start(current).plusSeconds(1), start(current.plusMonths(3))),
        LedgerErrorCode.PERIOD_OVERLAP);
    assertRejected(() -> periods.open(s.ledgerId(), FEB, JAN), LedgerErrorCode.INVALID_PERIOD);
    assertRejected(() -> periods.open(s.ledgerId(), JAN, JAN), LedgerErrorCode.INVALID_PERIOD);
    periods.open(s.ledgerId(), JAN, FEB);
    periods.open(s.ledgerId(), FEB, MAR);
  }

  @Test
  void postingsNeedAnOpenCoveringPeriodAndAnEffectiveTimeNotInTheFuture() {
    assertRejected(
        () -> fundAt(Instant.parse("2019-06-01T00:00:00Z")), LedgerErrorCode.PERIOD_NOT_FOUND);
    assertRejected(
        () -> fundAt(Instant.now().plusSeconds(3_600)), LedgerErrorCode.EFFECTIVE_AT_IN_FUTURE);
    periods.open(s.ledgerId(), JAN, FEB);
    fundAt(JAN);
    assertRejected(() -> fundAt(FEB), LedgerErrorCode.PERIOD_NOT_FOUND);
  }

  @Test
  void closeRecordsCumulativeClosingBalancesAndBlocksFurtherPostings() {
    AccountingPeriod jan = periods.open(s.ledgerId(), JAN, FEB);
    AccountingPeriod feb = periods.open(s.ledgerId(), FEB, MAR);
    fundAt(Instant.parse("2020-01-10T00:00:00Z"));
    fundAt(Instant.parse("2020-01-31T23:59:59.999999Z"));
    fundAt(FEB);

    AccountingPeriod closed = periods.close(TestPrincipals.SYSTEM, jan.id());

    assertThat(closed.status()).isEqualTo(PeriodStatus.CLOSED);
    assertThat(closed.closedBy()).contains(TestPrincipals.SYSTEM);
    assertThat(closed.closedAt()).isPresent();
    List<ClosingBalance> closing = periods.closingBalances(jan.id());
    assertThat(closing).hasSize(s.chart.accountsByCode().size());
    assertThat(closing)
        .filteredOn(b -> b.accountId().equals(s.wallet()))
        .singleElement()
        .satisfies(b -> {
          assertThat(b.postedCredits()).isEqualTo(200);
          assertThat(b.postedDebits()).isZero();
        });
    assertRejected(
        () -> fundAt(Instant.parse("2020-01-15T00:00:00Z")), LedgerErrorCode.PERIOD_CLOSED);

    AccountingPeriod febClosed = periods.close(TestPrincipals.SYSTEM, feb.id());
    assertThat(periods.closingBalances(febClosed.id()))
        .filteredOn(b -> b.accountId().equals(s.wallet()))
        .singleElement()
        .satisfies(b -> assertThat(b.postedCredits()).isEqualTo(300));
    assertClean();
  }

  @Test
  void closeRulesAreEnforced() {
    AccountingPeriod jan = periods.open(s.ledgerId(), JAN, FEB);
    AccountingPeriod feb = periods.open(s.ledgerId(), FEB, MAR);
    AccountingPeriod current = periods.periods(s.ledgerId()).get(2);

    assertRejected(
        () -> periods.close(TestPrincipals.SYSTEM, feb.id()),
        LedgerErrorCode.PERIOD_CLOSE_OUT_OF_ORDER);
    assertRejected(
        () -> periods.close(TestPrincipals.SYSTEM, current.id()), LedgerErrorCode.PERIOD_NOT_ENDED);
    periods.close(TestPrincipals.SYSTEM, jan.id());
    assertRejected(
        () -> periods.close(TestPrincipals.SYSTEM, jan.id()),
        LedgerErrorCode.PERIOD_ALREADY_CLOSED);
    assertRejected(
        () -> periods.open(s.ledgerId(), Instant.parse("2019-12-01T00:00:00Z"), JAN),
        LedgerErrorCode.PERIOD_BEFORE_CLOSED_PERIOD);
    assertRejected(
        () -> periods.close(TestPrincipals.SYSTEM, com.ledgerline.ledger.domain.PeriodId.random()),
        LedgerErrorCode.PERIOD_NOT_FOUND);
  }

  @Test
  void holdAuthorizedInAPeriodThatClosedCanStillBeCapturedReleasedOrExpired() {
    AccountingPeriod jan = periods.open(s.ledgerId(), JAN, FEB);
    periods.open(s.ledgerId(), FEB, MAR);
    clock.set(Instant.parse("2020-01-20T00:00:00Z"));
    fundAt(Instant.parse("2020-01-20T00:00:00Z"));
    Hold toCapture = s.authorize(30, Instant.parse("2020-02-15T00:00:00Z"));
    Hold toRelease = s.authorize(20, Instant.parse("2020-02-15T00:00:00Z"));
    Hold toExpire = s.authorize(10, Instant.parse("2020-02-02T00:00:00Z"));
    clock.set(Instant.parse("2020-02-05T00:00:00Z"));
    periods.close(TestPrincipals.SYSTEM, jan.id());

    Hold captured = holds.capture(TestPrincipals.SYSTEM, toCapture.id(), usd(25));
    Hold released = holds.release(TestPrincipals.SYSTEM, toRelease.id());
    int expired = holds.expireDue(clock.instant(), 1_000);

    assertThat(captured.state()).isEqualTo(HoldState.CAPTURED);
    assertThat(released.state()).isEqualTo(HoldState.RELEASED);
    assertThat(expired).isGreaterThanOrEqualTo(1);
    assertThat(holds.hold(toExpire.id()).orElseThrow().state()).isEqualTo(HoldState.EXPIRED);
    assertThat(s.posted(s.wallet())).isEqualTo(75);
    assertThat(s.available(s.wallet())).isEqualTo(75);
    assertThat(periods.closingBalances(jan.id()))
        .filteredOn(b -> b.accountId().equals(s.wallet()))
        .singleElement()
        .satisfies(b -> assertThat(b.postedCredits()).isEqualTo(100));
    assertClean();
  }

  @Test
  void reversalOfATransactionInAClosedPeriodIsEffectiveInTheOpenPeriod() {
    AccountingPeriod jan = periods.open(s.ledgerId(), JAN, FEB);
    periods.open(s.ledgerId(), FEB, MAR);
    PostingResult funding = fundAt(Instant.parse("2020-01-20T00:00:00Z"));
    clock.set(Instant.parse("2020-02-05T00:00:00Z"));
    periods.close(TestPrincipals.SYSTEM, jan.id());

    assertRejected(
        () ->
            reversals.reverse(
                TestPrincipals.SYSTEM,
                funding.transactionId(),
                null,
                Instant.parse("2020-01-25T00:00:00Z")),
        LedgerErrorCode.PERIOD_CLOSED);
    reversals.reverse(TestPrincipals.SYSTEM, funding.transactionId(), null, null);
    assertThat(s.posted(s.wallet())).isZero();
    assertClean();
  }

  private PostingResult fundAt(Instant effectiveAt) {
    return posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            s.ledgerId(),
            "funding",
            effectiveAt,
            List.of(EntryLine.debit(s.cash(), usd(100)), EntryLine.credit(s.wallet(), usd(100)))));
  }

  private static Instant start(YearMonth month) {
    return month.atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant();
  }

  private void assertClean() {
    assertThat(verification.run(s.ledgerId(), VerificationRun.Trigger.ON_DEMAND, null).violations())
        .isEmpty();
  }
}
