package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.time.Duration;
import java.time.Instant;
import java.util.List;

/** Validation and entry construction for holds. Pure functions over domain values. */
public final class HoldRules {

  private HoldRules() {}

  /** The pending entries of an authorization: debit the source, credit the destination. */
  public static List<EntryLine> authorizationLines(
      AccountId source, AccountId destination, Money amount) {
    return transferLines(source, destination, amount);
  }

  /** The posted entries of a capture: the captured amount from source to destination. */
  public static List<EntryLine> captureLines(Hold hold, Money captured) {
    return transferLines(hold.sourceAccountId(), hold.destinationAccountId(), captured);
  }

  public static void validateAuthorization(
      AccountId source,
      AccountId destination,
      Money amount,
      Instant expiresAt,
      Instant now,
      Duration maxExpiry) {
    if (source.equals(destination)) {
      throw new LedgerException(
          LedgerErrorCode.HOLD_ACCOUNTS_IDENTICAL,
          "a hold needs distinct source and destination accounts");
    }
    if (!amount.isPositive()) {
      throw new LedgerException(
          LedgerErrorCode.INVALID_AMOUNT,
          "a hold amount must be positive, got " + amount.amountMinor());
    }
    if (!expiresAt.isAfter(now)) {
      throw new LedgerException(
          LedgerErrorCode.INVALID_HOLD_EXPIRY, "expiresAt must be in the future: " + expiresAt);
    }
    if (expiresAt.isAfter(now.plus(maxExpiry))) {
      throw new LedgerException(
          LedgerErrorCode.INVALID_HOLD_EXPIRY,
          "expiresAt may be at most " + maxExpiry + " ahead: " + expiresAt);
    }
  }

  /**
   * Checks that a hold can be captured for {@code amount} at {@code now}: it is still authorized,
   * not past its expiry time, and the amount is positive, in the hold's currency and at most the
   * authorized amount.
   */
  public static void requireCapturable(Hold hold, Money amount, Instant now) {
    requireAuthorized(hold);
    if (!now.isBefore(hold.expiresAt())) {
      throw new LedgerException(
          LedgerErrorCode.HOLD_EXPIRED, "hold " + hold.id() + " expired at " + hold.expiresAt());
    }
    if (!amount.currency().equals(hold.authorizedAmount().currency())) {
      throw new LedgerException(
          LedgerErrorCode.CURRENCY_MISMATCH,
          "hold %s is in %s but the capture is in %s"
              .formatted(hold.id(), hold.authorizedAmount().currency(), amount.currency()));
    }
    if (!amount.isPositive()) {
      throw new LedgerException(
          LedgerErrorCode.INVALID_AMOUNT,
          "a capture amount must be positive, got " + amount.amountMinor());
    }
    if (amount.amountMinor() > hold.authorizedAmount().amountMinor()) {
      throw new LedgerException(
          LedgerErrorCode.CAPTURE_EXCEEDS_AUTHORIZED,
          "capture of %d exceeds the authorized %d"
              .formatted(amount.amountMinor(), hold.authorizedAmount().amountMinor()));
    }
  }

  public static void requireAuthorized(Hold hold) {
    if (hold.state() != HoldState.AUTHORIZED) {
      throw new LedgerException(
          LedgerErrorCode.HOLD_NOT_AUTHORIZED, "hold " + hold.id() + " is " + hold.state());
    }
  }

  /** Whether the expiry job may expire this hold at {@code asOf}. */
  public static boolean expirable(Hold hold, Instant asOf) {
    return hold.state() == HoldState.AUTHORIZED && !asOf.isBefore(hold.expiresAt());
  }

  private static List<EntryLine> transferLines(
      AccountId source, AccountId destination, Money amount) {
    return List.of(EntryLine.debit(source, amount), EntryLine.credit(destination, amount));
  }
}
