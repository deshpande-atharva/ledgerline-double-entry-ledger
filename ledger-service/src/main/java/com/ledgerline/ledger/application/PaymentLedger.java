package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.SystemRole;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.HoldRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.Set;
import java.util.TreeSet;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * The ledger effects of payments, for the payments module. Every method joins the caller's database
 * transaction, so a payment's status change and its ledger effect commit together. The caller locks
 * its payment row first; these methods then lock, in the global order, the covering accounting
 * period, the hold row and the balance rows in ascending account id.
 */
@Service
public class PaymentLedger {

  private final AccountRepository accounts;
  private final AccountBalanceRepository balances;
  private final HoldRepository holds;
  private final HoldService holdService;
  private final PostingService posting;
  private final LedgerSetupService setup;
  private final Clock clock;

  PaymentLedger(
      AccountRepository accounts,
      AccountBalanceRepository balances,
      HoldRepository holds,
      HoldService holdService,
      PostingService posting,
      LedgerSetupService setup,
      Clock clock) {
    this.accounts = accounts;
    this.balances = balances;
    this.holds = holds;
    this.holdService = holdService;
    this.posting = posting;
    this.setup = setup;
    this.clock = clock;
  }

  /** The ledger's posting of a wallet capture: the captured hold and the fee transaction. */
  public record WalletCapture(Hold hold, Optional<TransactionId> feeTransactionId) {}

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<Account> account(AccountId id) {
    return accounts.find(id);
  }

  /** The ledger's fee revenue account (system role FEE_REVENUE) for a currency. */
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<Account> feeRevenueAccount(LedgerId ledgerId, CurrencyCode currency) {
    return accounts.findByRole(ledgerId, currency, SystemRole.FEE_REVENUE);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<Hold> hold(HoldId id) {
    return holds.find(id);
  }

  /** Opens an account and its balance row in the caller's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  public Account openAccount(LedgerId ledgerId, AccountSpec spec) {
    return setup.openAccount(ledgerId, spec);
  }

  /**
   * Posts a confirmed card capture effective now as one PAYMENT_CAPTURE transaction: a debit of the
   * processor's receivable for the gross amount, a credit of the merchant's payable for the gross
   * less the fee and a credit of the fee revenue account for the fee. A zero line is omitted.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public TransactionId postCardCapture(
      PrincipalId principal,
      LedgerId ledgerId,
      AccountId receivable,
      AccountId merchantPayable,
      AccountId feeRevenue,
      Money gross,
      Money fee,
      String description,
      String externalReference) {
    Money net = gross.minus(fee);
    List<EntryLine> lines = new ArrayList<>();
    lines.add(EntryLine.debit(receivable, gross));
    if (net.amountMinor() > 0) {
      lines.add(EntryLine.credit(merchantPayable, net));
    }
    if (fee.amountMinor() > 0) {
      lines.add(EntryLine.credit(feeRevenue, fee));
    }
    return posting
        .record(
            principal,
            command(
                ledgerId,
                description,
                now(),
                lines,
                externalReference,
                TransactionKind.PAYMENT_CAPTURE),
            TransactionStatus.POSTED,
            null)
        .transactionId();
  }

  /**
   * Posts a confirmed refund effective now as one REFUND transaction: a debit of the merchant's
   * payable and a credit of {@code refunded}, the processor's receivable for a card payment or the
   * customer's wallet for a wallet payment. The merchant payable may go negative; fees are not
   * refunded.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public TransactionId postRefund(
      PrincipalId principal,
      LedgerId ledgerId,
      AccountId merchantPayable,
      AccountId refunded,
      Money amount,
      String description,
      String externalReference) {
    return posting
        .record(
            principal,
            command(
                ledgerId,
                description,
                now(),
                List.of(
                    EntryLine.debit(merchantPayable, amount), EntryLine.credit(refunded, amount)),
                externalReference,
                TransactionKind.REFUND),
            TransactionStatus.POSTED,
            null)
        .transactionId();
  }

  /** Authorizes the hold of a wallet payment: wallet to merchant payable, pending. */
  @Transactional(propagation = Propagation.MANDATORY)
  public Hold authorizeWalletHold(PrincipalId principal, AuthorizeHoldCommand command) {
    return holdService.authorizeManaged(principal, command);
  }

  /**
   * Captures a wallet payment's hold for {@code amount} and, when {@code fee} is positive, posts a
   * PAYMENT_FEE transaction moving the fee from the merchant's payable to fee revenue, both
   * effective now. The period, the hold and all three balance rows are locked first, in that order,
   * so the fee posting never takes a balance lock out of ascending order.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public WalletCapture captureWalletHold(
      PrincipalId principal,
      HoldId holdId,
      Money amount,
      AccountId feeRevenue,
      Money fee,
      String externalReference) {
    Hold unlocked =
        holds
            .find(holdId)
            .orElseThrow(() ->
                new LedgerException(
                    LedgerErrorCode.HOLD_NOT_FOUND, "hold " + holdId + " does not exist"));
    Instant now = now();
    posting.lockOpenPeriod(unlocked.ledgerId(), now);
    Hold locked =
        holds
            .lockForUpdate(holdId)
            .orElseThrow(() ->
                new LedgerException(
                    LedgerErrorCode.HOLD_NOT_FOUND, "hold " + holdId + " does not exist"));
    Set<AccountId> ids =
        new TreeSet<>(List.of(locked.sourceAccountId(), locked.destinationAccountId(), feeRevenue));
    balances.lockForUpdate(ids);
    Hold captured = holdService.captureManaged(principal, holdId, amount);
    if (fee.amountMinor() == 0) {
      return new WalletCapture(captured, Optional.empty());
    }
    TransactionId feeTransaction =
        posting
            .record(
                principal,
                command(
                    locked.ledgerId(),
                    "Fee of hold capture " + holdId,
                    now,
                    List.of(
                        EntryLine.debit(locked.destinationAccountId(), fee),
                        EntryLine.credit(feeRevenue, fee)),
                    externalReference,
                    TransactionKind.PAYMENT_FEE),
                TransactionStatus.POSTED,
                null)
            .transactionId();
    return new WalletCapture(captured, Optional.of(feeTransaction));
  }

  /** Releases the hold of a canceled wallet payment. */
  @Transactional(propagation = Propagation.MANDATORY)
  public Hold releaseWalletHold(PrincipalId principal, HoldId holdId) {
    return holdService.releaseManaged(principal, holdId);
  }

  /**
   * Expires the hold of a wallet payment whose authorization expired: its pending entries are
   * discarded, which needs no open period.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public Hold expireWalletHold(HoldId holdId) {
    return holdService.expireManaged(holdId);
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }

  private static PostingCommand command(
      LedgerId ledgerId,
      String description,
      Instant effectiveAt,
      List<EntryLine> lines,
      String externalReference,
      TransactionKind kind) {
    return new PostingCommand(
        ledgerId, description, effectiveAt, lines, externalReference, null, kind, null, null);
  }
}
