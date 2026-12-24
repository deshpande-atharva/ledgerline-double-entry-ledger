package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.ClosingBalance;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PeriodId;
import com.ledgerline.ledger.domain.PeriodRange;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.persistence.LedgerRepository;
import com.ledgerline.ledger.persistence.PeriodRepository;
import java.time.Clock;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Opens and closes accounting periods. Opening and closing periods of one ledger are serialised by
 * a ledger-scoped advisory lock taken before any period row, so a period can never be opened before
 * a period that is being closed. Closing then locks the period row FOR UPDATE, which waits for
 * every in-flight posting holding it FOR SHARE, and never locks balance rows.
 */
@Service
public class PeriodService {

  private final PeriodRepository periods;
  private final LedgerRepository ledgers;
  private final Clock clock;
  private final DatabaseRejections rejections;
  private final LedgerEvents events;

  PeriodService(
      PeriodRepository periods,
      LedgerRepository ledgers,
      Clock clock,
      DatabaseRejections rejections,
      LedgerEvents events) {
    this.events = events;
    this.rejections = rejections;
    this.periods = periods;
    this.ledgers = ledgers;
    this.clock = clock;
  }

  /** Opens the UTC calendar months containing {@code now} and the month after it. */
  void openInitialPeriods(LedgerId ledgerId, Instant now) {
    Instant[] current = PeriodRange.utcMonthOf(now);
    Instant[] next = PeriodRange.utcMonthOf(current[1]);
    periods.insert(PeriodId.random(), ledgerId, current[0], current[1]);
    periods.insert(PeriodId.random(), ledgerId, next[0], next[1]);
  }

  /**
   * Opens a period [startsAt, endsAt). It may not overlap another period of the ledger, and may not
   * end before a closed period starts: closing balances of a closed period must stay final.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public AccountingPeriod open(LedgerId ledgerId, Instant startsAt, Instant endsAt) {
    requireLedger(ledgerId);
    PeriodRange.requireValid(startsAt, endsAt);
    periods.lockAdministration(ledgerId);
    if (periods.existsClosedStartingFrom(ledgerId, endsAt)) {
      throw new LedgerException(
          LedgerErrorCode.PERIOD_BEFORE_CLOSED_PERIOD,
          "a period ending at " + endsAt + " would precede a closed period");
    }
    PeriodId id = PeriodId.random();
    try {
      periods.insert(id, ledgerId, startsAt, endsAt);
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
    return periods.find(id).orElseThrow();
  }

  /**
   * Closes a period: marks it CLOSED and records each account's cumulative posted sums of entries
   * effective before the period end. Periods close in order, only after they end, and once.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public AccountingPeriod close(PrincipalId principal, PeriodId periodId) {
    AccountingPeriod unlocked = find(periodId).orElseThrow(() -> notFound(periodId));
    periods.lockAdministration(unlocked.ledgerId());
    AccountingPeriod period = periods.lockForUpdate(periodId).orElseThrow(() -> notFound(periodId));
    if (!period.open()) {
      throw new LedgerException(
          LedgerErrorCode.PERIOD_ALREADY_CLOSED, "period " + periodId + " is already closed");
    }
    if (period.endsAt().isAfter(clock.instant())) {
      throw new LedgerException(
          LedgerErrorCode.PERIOD_NOT_ENDED,
          "period " + periodId + " ends at " + period.endsAt() + " and cannot close before then");
    }
    if (periods.existsOpenEndingBy(period.ledgerId(), period.startsAt())) {
      throw new LedgerException(
          LedgerErrorCode.PERIOD_CLOSE_OUT_OF_ORDER,
          "an earlier period of the ledger is still open");
    }
    try {
      periods.close(periodId, principal);
      periods.insertClosingBalances(periodId, period.ledgerId(), period.endsAt());
      AccountingPeriod closed = periods.find(periodId).orElseThrow();
      events.periodClosed(closed, periods.closingBalances(periodId));
      return closed;
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<AccountingPeriod> find(PeriodId periodId) {
    return periods.find(periodId);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<AccountingPeriod> periods(LedgerId ledgerId) {
    requireLedger(ledgerId);
    return periods.findByLedger(ledgerId);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<ClosingBalance> closingBalances(PeriodId periodId) {
    return periods.closingBalances(periodId);
  }

  private void requireLedger(LedgerId ledgerId) {
    if (ledgers.find(ledgerId).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + ledgerId + " does not exist");
    }
  }

  private static LedgerException notFound(PeriodId periodId) {
    return new LedgerException(
        LedgerErrorCode.PERIOD_NOT_FOUND, "period " + periodId + " does not exist");
  }
}
