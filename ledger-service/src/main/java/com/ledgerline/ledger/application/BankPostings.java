package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.BankLines;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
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

/**
 * The ledger side of bank reconciliation: one transaction per matched bank statement line,
 * effective when the line is processed. The line's value date is recorded by the reconciliation
 * module, not used as the effective time, so a statement never posts into a closed period.
 */
@Service
public class BankPostings {

  private final AccountRepository accounts;
  private final PostingService posting;
  private final Clock clock;

  BankPostings(AccountRepository accounts, PostingService posting, Clock clock) {
    this.accounts = accounts;
    this.posting = posting;
    this.clock = clock;
  }

  /** The ledger's bank cash account in the currency. */
  @Transactional(propagation = Propagation.MANDATORY)
  public Account bankCash(LedgerId ledgerId, CurrencyCode currency) {
    return role(ledgerId, currency, SystemRole.BANK_CASH);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public TransactionId postDeposit(
      PrincipalId principal,
      LedgerId ledgerId,
      CurrencyCode currency,
      long amountMinor,
      String description,
      String externalReference) {
    return post(
        principal,
        ledgerId,
        BankLines.deposit(
            bankCash(ledgerId, currency).id(),
            role(ledgerId, currency, SystemRole.SETTLEMENT_CLEARING).id(),
            amountMinor,
            currency),
        TransactionKind.BANK_DEPOSIT,
        description,
        externalReference);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public TransactionId postPayoutCleared(
      PrincipalId principal,
      LedgerId ledgerId,
      CurrencyCode currency,
      long amountMinor,
      String description,
      String externalReference) {
    return post(
        principal,
        ledgerId,
        BankLines.payoutCleared(
            bankCash(ledgerId, currency).id(),
            role(ledgerId, currency, SystemRole.PAYOUTS_IN_TRANSIT).id(),
            amountMinor,
            currency),
        TransactionKind.PAYOUT_CLEARED,
        description,
        externalReference);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public TransactionId postFee(
      PrincipalId principal,
      LedgerId ledgerId,
      CurrencyCode currency,
      long amountMinor,
      String description,
      String externalReference) {
    return post(
        principal,
        ledgerId,
        BankLines.fee(
            bankCash(ledgerId, currency).id(),
            role(ledgerId, currency, SystemRole.BANK_FEE_EXPENSE).id(),
            amountMinor,
            currency),
        TransactionKind.BANK_FEE,
        description,
        externalReference);
  }

  private TransactionId post(
      PrincipalId principal,
      LedgerId ledgerId,
      List<EntryLine> lines,
      TransactionKind kind,
      String description,
      String externalReference) {
    Instant now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    return posting
        .record(
            principal,
            new PostingCommand(
                ledgerId, description, now, lines, externalReference, null, kind, null, null),
            TransactionStatus.POSTED,
            null)
        .transactionId();
  }

  private Account role(LedgerId ledgerId, CurrencyCode currency, SystemRole role) {
    return accounts
        .findByRole(ledgerId, currency, role)
        .orElseThrow(() ->
            new LedgerException(
                LedgerErrorCode.BANK_ACCOUNT_MISSING,
                "ledger %s has no %s account in %s".formatted(ledgerId, role, currency)));
  }
}
