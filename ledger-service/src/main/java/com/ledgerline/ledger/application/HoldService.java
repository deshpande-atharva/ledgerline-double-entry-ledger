package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountBalance;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.DiscardedEntry;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.HoldRules;
import com.ledgerline.ledger.domain.HoldState;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PostingRules;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.HoldRepository;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.shared.money.Money;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.TreeSet;
import java.util.UUID;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Authorizes, captures, releases and expires holds.
 *
 * <p>Capture is not done in place. The authorization's entries are effective at authorization time,
 * and entry effective times are pinned to their transaction's, so posting them would value-date the
 * captured money at authorization. Instead capture posts a separate HOLD_CAPTURE transaction,
 * effective now, for the captured amount, and archives the authorization (its pending entries
 * become DISCARDED) in the same database transaction. Discarding is allowed even when the
 * authorization's period has closed, because it never changes posted history.
 *
 * <p>Locks follow the global order: accounting period (capture only), hold row, balance rows in
 * ascending account id.
 */
@Service
public class HoldService {

  /** Principal recorded as the closer of holds that expire. */
  public static final PrincipalId SYSTEM_PRINCIPAL = PrincipalId.of(new UUID(0, 0));

  private final HoldRepository holds;
  private final AccountRepository accounts;
  private final AccountBalanceRepository balances;
  private final TransactionRepository transactions;
  private final PostingService posting;
  private final Clock clock;
  private final Duration maxExpiry;
  private final DatabaseRejections rejections;

  HoldService(
      HoldRepository holds,
      AccountRepository accounts,
      AccountBalanceRepository balances,
      TransactionRepository transactions,
      PostingService posting,
      Clock clock,
      @Value("${ledgerline.holds.max-expiry:30d}") Duration maxExpiry,
      DatabaseRejections rejections) {
    this.rejections = rejections;
    this.holds = holds;
    this.accounts = accounts;
    this.balances = balances;
    this.transactions = transactions;
    this.posting = posting;
    this.clock = clock;
    this.maxExpiry = maxExpiry;
  }

  /**
   * Reserves funds: records a PENDING HOLD_AUTHORIZATION transaction (pending debit of the source,
   * pending credit of the destination) and the hold. The pending debit reduces the source's
   * available balance, so a no-negative source must cover the hold.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Hold authorize(PrincipalId principal, AuthorizeHoldCommand command) {
    return authorize(principal, command, false);
  }

  /** Authorizes the hold of a wallet payment, which only the payment may close. */
  @Transactional(propagation = Propagation.MANDATORY)
  Hold authorizeManaged(PrincipalId principal, AuthorizeHoldCommand command) {
    return authorize(principal, command, true);
  }

  private Hold authorize(PrincipalId principal, AuthorizeHoldCommand command, boolean managed) {
    Instant now = clock.instant();
    Instant expiresAt = command.expiresAt().truncatedTo(ChronoUnit.MICROS);
    HoldRules.validateAuthorization(
        command.sourceAccountId(),
        command.destinationAccountId(),
        command.amount(),
        expiresAt,
        now,
        maxExpiry);
    PostingResult authorization =
        posting.record(
            principal,
            new PostingCommand(
                command.ledgerId(),
                command.description(),
                null,
                HoldRules.authorizationLines(
                    command.sourceAccountId(), command.destinationAccountId(), command.amount()),
                command.externalReference(),
                null,
                TransactionKind.HOLD_AUTHORIZATION,
                null,
                null),
            TransactionStatus.PENDING,
            null);
    HoldId id = HoldId.random();
    holds.insert(
        id,
        command.ledgerId(),
        authorization.transactionId(),
        command.sourceAccountId(),
        command.destinationAccountId(),
        command.amount(),
        expiresAt,
        principal,
        managed);
    transactions.checkLinkConstraints();
    return holds.find(id).orElseThrow();
  }

  /**
   * Captures up to the authorized amount, once. Archives the authorization, posts a HOLD_CAPTURE
   * transaction effective now for {@code amount}, and marks the hold CAPTURED; any uncaptured
   * remainder is released by the archive.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Hold capture(PrincipalId principal, HoldId holdId, Money amount) {
    return capture(principal, holdId, amount, false);
  }

  /** Captures the hold of a wallet payment, in the payment's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  Hold captureManaged(PrincipalId principal, HoldId holdId, Money amount) {
    return capture(principal, holdId, amount, true);
  }

  private Hold capture(PrincipalId principal, HoldId holdId, Money amount, boolean managed) {
    Hold unlocked = find(holdId);
    Instant now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    try {
      posting.lockOpenPeriod(unlocked.ledgerId(), now);
      Hold hold = lock(holdId);
      requireOwner(hold, managed);
      HoldRules.requireCapturable(hold, amount, now);
      discard(hold);
      PostingResult capture =
          posting.record(
              principal,
              new PostingCommand(
                  hold.ledgerId(),
                  "Capture of hold " + hold.id(),
                  now,
                  HoldRules.captureLines(hold, amount),
                  null,
                  null,
                  TransactionKind.HOLD_CAPTURE,
                  null,
                  null),
              TransactionStatus.POSTED,
              null);
      holds.close(
          holdId, HoldState.CAPTURED, amount.amountMinor(), capture.transactionId(), principal);
      transactions.checkLinkConstraints();
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
    return holds.find(holdId).orElseThrow();
  }

  /** Releases an authorized hold: archives the authorization without posting anything. */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Hold release(PrincipalId principal, HoldId holdId) {
    return close(principal, holdId, HoldState.RELEASED, false);
  }

  /** Releases the hold of a canceled wallet payment, in the payment's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  Hold releaseManaged(PrincipalId principal, HoldId holdId) {
    return close(principal, holdId, HoldState.RELEASED, true);
  }

  /**
   * Expires the hold of a wallet payment whose authorization expired, in the payment's transaction,
   * attributed to the system principal.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  Hold expireManaged(HoldId holdId) {
    return close(SYSTEM_PRINCIPAL, holdId, HoldState.EXPIRED, true);
  }

  private Hold close(PrincipalId principal, HoldId holdId, HoldState state, boolean managed) {
    try {
      Hold hold = lock(holdId);
      requireOwner(hold, managed);
      HoldRules.requireAuthorized(hold);
      discard(hold);
      holds.close(holdId, state, null, null, principal);
      transactions.checkLinkConstraints();
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
    return holds.find(holdId).orElseThrow();
  }

  /**
   * Expires up to {@code batchSize} authorized holds whose expiry time is at or before {@code
   * asOf}, in one database transaction, attributed to the system principal. Holds locked by a
   * concurrent operation are skipped. Returns the number expired.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public int expireDue(Instant asOf, int batchSize) {
    List<Hold> due = holds.lockExpirable(asOf, batchSize);
    if (due.isEmpty()) {
      return 0;
    }
    Set<AccountId> allAccounts = new TreeSet<>();
    due.forEach(h -> allAccounts.addAll(List.of(h.sourceAccountId(), h.destinationAccountId())));
    balances.lockForUpdate(allAccounts);
    for (Hold hold : due) {
      discard(hold);
      holds.close(hold.id(), HoldState.EXPIRED, null, null, SYSTEM_PRINCIPAL);
    }
    transactions.checkLinkConstraints();
    return due.size();
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<Hold> hold(HoldId holdId) {
    return holds.find(holdId);
  }

  /**
   * Archives a locked hold's authorization and removes its discarded pending entries from the
   * balances of the source and destination, locked in ascending account id order.
   */
  private void discard(Hold hold) {
    Set<AccountId> ids =
        new TreeSet<>(List.of(hold.sourceAccountId(), hold.destinationAccountId()));
    Map<AccountId, Account> found = accounts.findAll(ids);
    Map<AccountId, AccountBalance> locked = balances.lockForUpdate(ids);
    List<DiscardedEntry> discarded = holds.archiveAuthorization(hold.authorizationTransactionId());
    Map<AccountId, AccountBalance> updated = PostingRules.planDiscard(discarded, found, locked);
    balances.updateAll(updated.values(), locked);
  }

  private static void requireOwner(Hold hold, boolean managed) {
    if (hold.managedByPayments() && !managed) {
      throw new LedgerException(
          LedgerErrorCode.HOLD_MANAGED_BY_PAYMENT,
          "hold " + hold.id() + " belongs to a payment; capture or cancel the payment instead");
    }
    if (managed && !hold.managedByPayments()) {
      throw new IllegalStateException("hold " + hold.id() + " is not managed by payments");
    }
  }

  private Hold find(HoldId holdId) {
    return holds.find(holdId).orElseThrow(() -> notFound(holdId));
  }

  private Hold lock(HoldId holdId) {
    return holds.lockForUpdate(holdId).orElseThrow(() -> notFound(holdId));
  }

  private static LedgerException notFound(HoldId holdId) {
    return new LedgerException(
        LedgerErrorCode.HOLD_NOT_FOUND, "hold " + holdId + " does not exist");
  }
}
