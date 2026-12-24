package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.assertj.core.api.Assertions.tuple;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.EnumSource;

class LifecycleRulesTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");
  private static final LedgerId LEDGER = LedgerId.random();
  private static final Instant NOW = Instant.parse("2026-06-15T12:00:00Z");
  private static final PrincipalId PRINCIPAL = PrincipalId.of(new java.util.UUID(0, 1));

  private static final Account WALLET =
      new Account(
          AccountId.random(),
          LEDGER,
          "WALLET",
          "wallet",
          AccountType.LIABILITY,
          NormalBalance.CREDIT,
          USD,
          false);
  private static final Account MERCHANT =
      new Account(
          AccountId.random(),
          LEDGER,
          "MERCHANT",
          "merchant",
          AccountType.LIABILITY,
          NormalBalance.CREDIT,
          USD,
          true);

  private static Money usd(long minor) {
    return Money.of(minor, USD);
  }

  private static Hold hold(HoldState state, long authorized, Instant expiresAt) {
    boolean captured = state == HoldState.CAPTURED;
    return new Hold(
        HoldId.random(),
        LEDGER,
        TransactionId.random(),
        WALLET.id(),
        MERCHANT.id(),
        usd(authorized),
        state,
        captured ? Optional.of(usd(authorized)) : Optional.empty(),
        captured ? Optional.of(TransactionId.random()) : Optional.empty(),
        expiresAt,
        PRINCIPAL,
        state.terminal() ? Optional.of(PRINCIPAL) : Optional.empty(),
        NOW.minusSeconds(60),
        state.terminal() ? Optional.of(NOW) : Optional.empty(),
        false);
  }

  private static void assertRejected(ThrowingCallable call, LedgerErrorCode code) {
    assertThatThrownBy(call)
        .isInstanceOfSatisfying(LedgerException.class, e -> assertThat(e.code()).isEqualTo(code));
  }

  @Nested
  class HoldStateMachine {

    @ParameterizedTest
    @EnumSource(value = HoldState.class, names = "AUTHORIZED", mode = EnumSource.Mode.EXCLUDE)
    void authorizedMovesToEachTerminalStateAndTerminalStatesNeverMove(HoldState terminal) {
      assertThat(terminal.terminal()).isTrue();
      assertThat(HoldState.AUTHORIZED.canMoveTo(terminal)).isTrue();
      for (HoldState next : HoldState.values()) {
        assertThat(terminal.canMoveTo(next)).isFalse();
      }
    }

    @Test
    void authorizedIsNotTerminalAndCannotStayAuthorized() {
      assertThat(HoldState.AUTHORIZED.terminal()).isFalse();
      assertThat(HoldState.AUTHORIZED.canMoveTo(HoldState.AUTHORIZED)).isFalse();
    }
  }

  @Nested
  class Holds {

    @Test
    void authorizationDebitsTheSourceAndCreditsTheDestination() {
      assertThat(HoldRules.authorizationLines(WALLET.id(), MERCHANT.id(), usd(500)))
          .extracting(EntryLine::accountId, EntryLine::direction, EntryLine::amount)
          .containsExactly(
              tuple(WALLET.id(), Direction.DEBIT, usd(500)),
              tuple(MERCHANT.id(), Direction.CREDIT, usd(500)));
    }

    @Test
    void captureLinesMoveOnlyTheCapturedAmount() {
      Hold hold = hold(HoldState.AUTHORIZED, 500, NOW.plusSeconds(60));

      assertThat(HoldRules.captureLines(hold, usd(120)))
          .extracting(EntryLine::accountId, EntryLine::direction, EntryLine::amount)
          .containsExactly(
              tuple(WALLET.id(), Direction.DEBIT, usd(120)),
              tuple(MERCHANT.id(), Direction.CREDIT, usd(120)));
    }

    @Test
    void authorizationValidation() {
      Duration max = Duration.ofDays(30);
      assertThatCode(() ->
              HoldRules.validateAuthorization(
                  WALLET.id(), MERCHANT.id(), usd(1), NOW.plus(max), NOW, max))
          .doesNotThrowAnyException();
      assertRejected(
          () ->
              HoldRules.validateAuthorization(
                  WALLET.id(), MERCHANT.id(), usd(1), NOW.plus(max).plusNanos(1_000), NOW, max),
          LedgerErrorCode.INVALID_HOLD_EXPIRY);
      assertRejected(
          () -> HoldRules.validateAuthorization(WALLET.id(), MERCHANT.id(), usd(1), NOW, NOW, max),
          LedgerErrorCode.INVALID_HOLD_EXPIRY);
      assertRejected(
          () ->
              HoldRules.validateAuthorization(
                  WALLET.id(), WALLET.id(), usd(1), NOW.plusSeconds(1), NOW, max),
          LedgerErrorCode.HOLD_ACCOUNTS_IDENTICAL);
      assertRejected(
          () ->
              HoldRules.validateAuthorization(
                  WALLET.id(), MERCHANT.id(), usd(0), NOW.plusSeconds(1), NOW, max),
          LedgerErrorCode.INVALID_AMOUNT);
    }

    @Test
    void captureIsBoundedByTheAuthorizedAmountAndTheExpiryTime() {
      Hold hold = hold(HoldState.AUTHORIZED, 500, NOW.plusSeconds(60));

      assertThatCode(() -> HoldRules.requireCapturable(hold, usd(500), NOW))
          .doesNotThrowAnyException();
      assertThatCode(() -> HoldRules.requireCapturable(hold, usd(1), NOW))
          .doesNotThrowAnyException();
      assertRejected(
          () -> HoldRules.requireCapturable(hold, usd(501), NOW),
          LedgerErrorCode.CAPTURE_EXCEEDS_AUTHORIZED);
      assertRejected(
          () -> HoldRules.requireCapturable(hold, usd(0), NOW), LedgerErrorCode.INVALID_AMOUNT);
      assertRejected(
          () -> HoldRules.requireCapturable(hold, Money.of(5, CurrencyCode.of("EUR")), NOW),
          LedgerErrorCode.CURRENCY_MISMATCH);
      assertRejected(
          () -> HoldRules.requireCapturable(hold, usd(1), NOW.plusSeconds(60)),
          LedgerErrorCode.HOLD_EXPIRED);
    }

    @ParameterizedTest
    @EnumSource(value = HoldState.class, names = "AUTHORIZED", mode = EnumSource.Mode.EXCLUDE)
    void terminalHoldsCanNeitherBeCapturedNorReleased(HoldState state) {
      Hold hold = hold(state, 500, NOW.plusSeconds(60));

      assertRejected(
          () -> HoldRules.requireCapturable(hold, usd(1), NOW),
          LedgerErrorCode.HOLD_NOT_AUTHORIZED);
      assertRejected(() -> HoldRules.requireAuthorized(hold), LedgerErrorCode.HOLD_NOT_AUTHORIZED);
      assertThat(HoldRules.expirable(hold, NOW.plusSeconds(3_600))).isFalse();
    }

    @Test
    void expiryIsDueAtTheExpiryTime() {
      Hold hold = hold(HoldState.AUTHORIZED, 500, NOW);

      assertThat(HoldRules.expirable(hold, NOW.minusNanos(1_000))).isFalse();
      assertThat(HoldRules.expirable(hold, NOW)).isTrue();
    }
  }

  @Nested
  class Discard {

    private final Map<AccountId, Account> accounts =
        Map.of(WALLET.id(), WALLET, MERCHANT.id(), MERCHANT);

    @Test
    void discardingAnAuthorizationRestoresAvailableBalancesAndCountsAVersionPerEntry() {
      AccountBalance wallet = new AccountBalance(WALLET.id(), new BalanceSums(0, 1_000, 300, 0), 2);
      AccountBalance merchant = new AccountBalance(MERCHANT.id(), new BalanceSums(0, 0, 0, 300), 1);

      Map<AccountId, AccountBalance> after =
          PostingRules.planDiscard(
              List.of(
                  new DiscardedEntry(WALLET.id(), Direction.DEBIT, 300),
                  new DiscardedEntry(MERCHANT.id(), Direction.CREDIT, 300)),
              accounts,
              Map.of(WALLET.id(), wallet, MERCHANT.id(), merchant));

      assertThat(after.get(WALLET.id()))
          .isEqualTo(new AccountBalance(WALLET.id(), new BalanceSums(0, 1_000, 0, 0), 3));
      assertThat(after.get(MERCHANT.id()))
          .isEqualTo(new AccountBalance(MERCHANT.id(), new BalanceSums(0, 0, 0, 0), 2));
      Balances walletBalances = after.get(WALLET.id()).sums().balances(NormalBalance.CREDIT);
      assertThat(walletBalances.available()).isEqualTo(1_000);
      assertThat(walletBalances.pending()).isEqualTo(1_000);
    }

    @Test
    void twoDiscardsOnOneAccountAdvanceTheVersionTwice() {
      AccountBalance wallet = new AccountBalance(WALLET.id(), new BalanceSums(0, 100, 30, 20), 5);

      Map<AccountId, AccountBalance> after =
          PostingRules.planDiscard(
              List.of(
                  new DiscardedEntry(WALLET.id(), Direction.DEBIT, 30),
                  new DiscardedEntry(WALLET.id(), Direction.CREDIT, 20)),
              accounts,
              Map.of(WALLET.id(), wallet));

      assertThat(after.get(WALLET.id()).version()).isEqualTo(7);
      assertThat(after.get(WALLET.id()).sums()).isEqualTo(new BalanceSums(0, 100, 0, 0));
    }

    @Test
    void discardingMoreThanIsPendingIsAnError() {
      assertThatThrownBy(() -> new BalanceSums(0, 0, 10, 0).discard(Direction.DEBIT, 11))
          .isInstanceOf(IllegalStateException.class);
      assertThatThrownBy(() -> new BalanceSums(0, 0, 0, 0).discard(Direction.CREDIT, 1))
          .isInstanceOf(IllegalStateException.class);
    }
  }

  @Nested
  class Reversals {

    private LedgerTransaction transaction(
        TransactionStatus status, TransactionKind kind, List<LedgerEntry> entries) {
      return new LedgerTransaction(
          TransactionId.random(),
          LEDGER,
          status,
          kind,
          "t",
          null,
          null,
          NOW,
          NOW,
          1,
          PRINCIPAL,
          kind == TransactionKind.REVERSAL ? Optional.of(TransactionId.random()) : Optional.empty(),
          Optional.empty(),
          Optional.empty(),
          entries);
    }

    private LedgerEntry entry(
        Account account, Direction direction, long amount, EntryStatus status) {
      return new LedgerEntry(
          TransactionId.random(), account.id(), direction, usd(amount), status, 1, NOW);
    }

    @Test
    void mirrorFlipsEveryPostedEntry() {
      LedgerTransaction target =
          transaction(
              TransactionStatus.POSTED,
              TransactionKind.STANDARD,
              List.of(
                  entry(WALLET, Direction.DEBIT, 70, EntryStatus.POSTED),
                  entry(WALLET, Direction.DEBIT, 30, EntryStatus.POSTED),
                  entry(MERCHANT, Direction.CREDIT, 100, EntryStatus.POSTED)));

      assertThat(ReversalRules.mirror(target))
          .extracting(EntryLine::accountId, EntryLine::direction, EntryLine::amount)
          .containsExactlyInAnyOrder(
              tuple(WALLET.id(), Direction.CREDIT, usd(70)),
              tuple(WALLET.id(), Direction.CREDIT, usd(30)),
              tuple(MERCHANT.id(), Direction.DEBIT, usd(100)));
    }

    @Test
    void onlyPostedNonReversalTransactionsAreReversible() {
      List<LedgerEntry> entries =
          List.of(
              entry(WALLET, Direction.DEBIT, 1, EntryStatus.POSTED),
              entry(MERCHANT, Direction.CREDIT, 1, EntryStatus.POSTED));
      assertThatCode(() ->
              ReversalRules.requireReversible(
                  transaction(TransactionStatus.POSTED, TransactionKind.HOLD_CAPTURE, entries)))
          .doesNotThrowAnyException();
      for (TransactionStatus status :
          List.of(TransactionStatus.PENDING, TransactionStatus.ARCHIVED)) {
        assertRejected(
            () ->
                ReversalRules.requireReversible(
                    transaction(status, TransactionKind.STANDARD, entries)),
            LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE);
      }
      assertRejected(
          () ->
              ReversalRules.requireReversible(
                  transaction(TransactionStatus.POSTED, TransactionKind.REVERSAL, entries)),
          LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE);
    }

    @Test
    void reversalMayNotBeEffectiveBeforeItsTarget() {
      LedgerTransaction target =
          transaction(TransactionStatus.POSTED, TransactionKind.STANDARD, List.of());

      assertThatCode(() -> ReversalRules.requireEffectiveNotBefore(target, NOW))
          .doesNotThrowAnyException();
      assertRejected(
          () -> ReversalRules.requireEffectiveNotBefore(target, NOW.minusNanos(1_000)),
          LedgerErrorCode.REVERSAL_EFFECTIVE_BEFORE_TARGET);
    }
  }

  @Nested
  class Periods {

    private final Instant start = Instant.parse("2026-01-01T00:00:00Z");
    private final Instant end = Instant.parse("2026-02-01T00:00:00Z");

    @Test
    void periodsAreHalfOpen() {
      assertThat(PeriodRange.covers(start, end, start)).isTrue();
      assertThat(PeriodRange.covers(start, end, end.minusNanos(1_000))).isTrue();
      assertThat(PeriodRange.covers(start, end, end)).isFalse();
      assertThat(PeriodRange.covers(start, end, start.minusNanos(1_000))).isFalse();
    }

    @Test
    void emptyOrInvertedRangesAreInvalid() {
      assertRejected(() -> PeriodRange.requireValid(start, start), LedgerErrorCode.INVALID_PERIOD);
      assertRejected(() -> PeriodRange.requireValid(end, start), LedgerErrorCode.INVALID_PERIOD);
    }

    @Test
    void utcMonthOfAnInstant() {
      assertThat(PeriodRange.utcMonthOf(Instant.parse("2026-01-31T23:59:59Z")))
          .containsExactly(start, end);
      assertThat(PeriodRange.utcMonthOf(end))
          .containsExactly(end, Instant.parse("2026-03-01T00:00:00Z"));
    }
  }

  @Nested
  class DirectPosting {

    private PostingCommand command(TransactionKind kind, TransactionId adjusts, String reason) {
      return new PostingCommand(
          LEDGER,
          "x",
          null,
          List.of(EntryLine.debit(WALLET.id(), usd(1)), EntryLine.credit(MERCHANT.id(), usd(1))),
          null,
          null,
          kind,
          adjusts,
          reason);
    }

    @Test
    void onlyStandardAndAdjustmentKindsArePostedDirectly() {
      assertThatCode(() ->
              PostingRules.validateDirectPosting(command(TransactionKind.STANDARD, null, null)))
          .doesNotThrowAnyException();
      assertThatCode(() ->
              PostingRules.validateDirectPosting(
                  command(TransactionKind.ADJUSTMENT, TransactionId.random(), "fix")))
          .doesNotThrowAnyException();
      for (TransactionKind kind :
          List.of(
              TransactionKind.HOLD_AUTHORIZATION,
              TransactionKind.HOLD_CAPTURE,
              TransactionKind.REVERSAL,
              TransactionKind.FX_CONVERSION)) {
        assertRejected(
            () -> PostingRules.validateDirectPosting(command(kind, null, null)),
            LedgerErrorCode.TRANSACTION_KIND_NOT_ALLOWED);
      }
    }

    @Test
    void adjustmentNeedsAReasonAndOnlyAdjustmentsCarryLinks() {
      assertRejected(
          () -> PostingRules.validateDirectPosting(command(TransactionKind.ADJUSTMENT, null, " ")),
          LedgerErrorCode.ADJUSTMENT_REASON_REQUIRED);
      assertRejected(
          () ->
              PostingRules.validateDirectPosting(
                  command(TransactionKind.STANDARD, TransactionId.random(), null)),
          LedgerErrorCode.INVALID_TRANSACTION_LINK);
      assertRejected(
          () -> PostingRules.validateDirectPosting(command(TransactionKind.STANDARD, null, "why")),
          LedgerErrorCode.INVALID_TRANSACTION_LINK);
    }

    @Test
    void effectiveTimesBeyondTheToleranceAreInTheFuture() {
      Duration tolerance = Duration.ofMinutes(5);
      assertThatCode(() -> PostingRules.requireNotInFuture(NOW.plus(tolerance), NOW, tolerance))
          .doesNotThrowAnyException();
      assertRejected(
          () ->
              PostingRules.requireNotInFuture(NOW.plus(tolerance).plusNanos(1_000), NOW, tolerance),
          LedgerErrorCode.EFFECTIVE_AT_IN_FUTURE);
    }
  }
}
