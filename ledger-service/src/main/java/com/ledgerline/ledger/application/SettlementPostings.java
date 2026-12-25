package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.SettlementLines;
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
import java.util.Optional;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/** The ledger side of card settlement: the SETTLEMENT transaction of a closed batch. */
@Service
public class SettlementPostings {

  private final AccountRepository accounts;
  private final PostingService posting;
  private final Clock clock;

  SettlementPostings(AccountRepository accounts, PostingService posting, Clock clock) {
    this.accounts = accounts;
    this.posting = posting;
    this.clock = clock;
  }

  /** A posted settlement and the instant it is effective at. */
  public record PostedSettlement(TransactionId transactionId, Instant effectiveAt) {}

  /**
   * Posts the SETTLEMENT transaction of a batch with signed gross {@code grossMinor} and processor
   * fee {@code feeMinor}, effective now, in the caller's transaction: the receivable is credited
   * the gross, settlement clearing debited the net and processor fee expense debited the fee (see
   * {@link SettlementLines}). The period gate and the balance rows are locked by the posting
   * engine, after the batch row the caller holds. Returns empty, posting nothing, when gross and
   * fee are both zero.
   *
   * @throws LedgerException SETTLEMENT_ACCOUNT_MISSING when the ledger has no settlement clearing
   *     account, or no processor fee expense account while the fee is positive, in the currency
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public Optional<PostedSettlement> postSettlement(
      PrincipalId principal,
      LedgerId ledgerId,
      AccountId receivable,
      CurrencyCode currency,
      long grossMinor,
      long feeMinor,
      String description,
      String externalReference) {
    if (grossMinor == 0 && feeMinor == 0) {
      return Optional.empty();
    }
    AccountId clearing = roleAccount(ledgerId, currency, SystemRole.SETTLEMENT_CLEARING);
    AccountId feeExpense =
        feeMinor > 0 ? roleAccount(ledgerId, currency, SystemRole.PROCESSOR_FEE_EXPENSE) : null;
    List<EntryLine> lines =
        SettlementLines.of(receivable, clearing, feeExpense, grossMinor, feeMinor, currency);
    Instant now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    TransactionId id =
        posting
            .record(
                principal,
                new PostingCommand(
                    ledgerId,
                    description,
                    now,
                    lines,
                    externalReference,
                    null,
                    TransactionKind.SETTLEMENT,
                    null,
                    null),
                TransactionStatus.POSTED,
                null)
            .transactionId();
    return Optional.of(new PostedSettlement(id, now));
  }

  private AccountId roleAccount(LedgerId ledgerId, CurrencyCode currency, SystemRole role) {
    return accounts
        .findByRole(ledgerId, currency, role)
        .map(Account::id)
        .orElseThrow(() ->
            new LedgerException(
                LedgerErrorCode.SETTLEMENT_ACCOUNT_MISSING,
                "ledger %s has no %s account in %s".formatted(ledgerId, role, currency)));
  }
}
