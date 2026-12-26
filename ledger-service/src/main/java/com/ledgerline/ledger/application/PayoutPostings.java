package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PayoutLines;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.SystemRole;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.List;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/** The ledger side of merchant payouts: the PAYOUT transaction and its PAYOUT_REVERSAL. */
@Service
public class PayoutPostings {

  private final AccountRepository accounts;
  private final PostingService posting;
  private final BalanceService balances;
  private final Clock clock;

  PayoutPostings(
      AccountRepository accounts, PostingService posting, BalanceService balances, Clock clock) {
    this.accounts = accounts;
    this.posting = posting;
    this.balances = balances;
    this.clock = clock;
  }

  /**
   * A posted payout transaction, when it is effective, and the merchant payable's available balance
   * right after it, read while the posting holds the payable's balance row locked.
   */
  public record PostedPayout(
      TransactionId transactionId, Instant effectiveAt, long payableAvailableMinor) {}

  /** The merchant payable's available balance now, in the caller's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  public long availableMinor(AccountId merchantPayable) {
    return balances.current(merchantPayable).available().amountMinor();
  }

  /**
   * Posts the PAYOUT transaction of {@code amountMinor}, effective now, in the caller's
   * transaction: merchant payable debited, payouts in transit credited (see {@link PayoutLines}).
   *
   * @throws LedgerException PAYOUT_ACCOUNT_MISSING when the ledger has no payouts-in-transit
   *     account in the currency
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public PostedPayout postPayout(
      PrincipalId principal,
      LedgerId ledgerId,
      AccountId merchantPayable,
      CurrencyCode currency,
      long amountMinor,
      String description,
      String externalReference) {
    AccountId inTransit = inTransit(ledgerId, currency);
    return post(
        principal,
        ledgerId,
        PayoutLines.payout(merchantPayable, inTransit, amountMinor, currency),
        TransactionKind.PAYOUT,
        merchantPayable,
        description,
        externalReference);
  }

  /** Posts the PAYOUT_REVERSAL of a canceled or returned payout, in the caller's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  public PostedPayout postReversal(
      PrincipalId principal,
      LedgerId ledgerId,
      AccountId merchantPayable,
      CurrencyCode currency,
      long amountMinor,
      String description,
      String externalReference) {
    AccountId inTransit = inTransit(ledgerId, currency);
    return post(
        principal,
        ledgerId,
        PayoutLines.reversal(merchantPayable, inTransit, amountMinor, currency),
        TransactionKind.PAYOUT_REVERSAL,
        merchantPayable,
        description,
        externalReference);
  }

  private PostedPayout post(
      PrincipalId principal,
      LedgerId ledgerId,
      List<EntryLine> lines,
      TransactionKind kind,
      AccountId merchantPayable,
      String description,
      String externalReference) {
    Instant now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    TransactionId id =
        posting
            .record(
                principal,
                new PostingCommand(
                    ledgerId, description, now, lines, externalReference, null, kind, null, null),
                TransactionStatus.POSTED,
                null)
            .transactionId();
    return new PostedPayout(id, now, availableMinor(merchantPayable));
  }

  private AccountId inTransit(LedgerId ledgerId, CurrencyCode currency) {
    return accounts
        .findByRole(ledgerId, currency, SystemRole.PAYOUTS_IN_TRANSIT)
        .map(Account::id)
        .orElseThrow(() ->
            new LedgerException(
                LedgerErrorCode.PAYOUT_ACCOUNT_MISSING,
                "ledger %s has no %s account in %s"
                    .formatted(ledgerId, SystemRole.PAYOUTS_IN_TRANSIT, currency)));
  }
}
