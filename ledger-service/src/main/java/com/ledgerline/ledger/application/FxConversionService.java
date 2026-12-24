package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountBalance;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxConversionCommand;
import com.ledgerline.ledger.domain.FxConversionId;
import com.ledgerline.ledger.domain.FxMath;
import com.ledgerline.ledger.domain.FxPosition;
import com.ledgerline.ledger.domain.FxRules;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.SystemRole;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.CurrencyRepository;
import com.ledgerline.ledger.persistence.FxConversionRepository;
import com.ledgerline.ledger.persistence.LedgerRepository;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import com.ledgerline.shared.money.Money;
import java.util.List;
import java.util.Objects;
import java.util.Optional;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Converts money between accounts in different currencies through the ledger's FX position
 * accounts, and records the rate, the exact unrounded result, the rounding mode and the residual.
 */
@Service
public class FxConversionService {

  private final LedgerRepository ledgers;
  private final AccountRepository accounts;
  private final AccountBalanceRepository balances;
  private final CurrencyRepository currencies;
  private final FxConversionRepository conversions;
  private final TransactionRepository transactions;
  private final PostingService posting;
  private final DatabaseRejections rejections;
  private final LedgerEvents events;

  FxConversionService(
      LedgerRepository ledgers,
      AccountRepository accounts,
      AccountBalanceRepository balances,
      CurrencyRepository currencies,
      FxConversionRepository conversions,
      TransactionRepository transactions,
      PostingService posting,
      DatabaseRejections rejections,
      LedgerEvents events) {
    this.events = events;
    this.ledgers = ledgers;
    this.accounts = accounts;
    this.balances = balances;
    this.currencies = currencies;
    this.conversions = conversions;
    this.transactions = transactions;
    this.posting = posting;
    this.rejections = rejections;
  }

  /**
   * Converts {@code command.sourceAmount()} at {@code command.rate()}: posts one FX_CONVERSION
   * transaction whose four legs balance in each currency, through the FX position account of each
   * currency, and records the conversion. The target amount is the exact product rounded HALF_EVEN
   * to a whole target minor unit. Locks follow the posting order: the covering period, then the
   * balance rows of all four accounts in ascending account id. A no-negative source account must
   * cover the source amount.
   *
   * @throws LedgerException if the conversion violates a ledger rule
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public FxConversion convert(PrincipalId principal, FxConversionCommand command) {
    Objects.requireNonNull(principal, "principal");
    if (ledgers.find(command.ledgerId()).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + command.ledgerId() + " does not exist");
    }
    Account source = account(command.sourceAccountId());
    Account target = account(command.targetAccountId());
    FxRules.validateAccounts(command.ledgerId(), source, target, command.sourceAmount());
    Account sourcePosition = position(command.ledgerId(), source.currency());
    Account targetPosition = position(command.ledgerId(), target.currency());

    FxMath.Amounts amounts =
        FxMath.convert(
            command.sourceAmount().amountMinor(),
            unit(source.currency()).minorUnitExponent(),
            unit(target.currency()).minorUnitExponent(),
            command.rate());
    Money targetAmount = Money.of(amounts.targetMinor(), target.currency());

    try {
      PostingResult posted =
          posting.record(
              principal,
              new PostingCommand(
                  command.ledgerId(),
                  command.description(),
                  command.effectiveAt(),
                  FxRules.legs(
                      source,
                      sourcePosition,
                      targetPosition,
                      target,
                      command.sourceAmount(),
                      targetAmount),
                  command.externalReference(),
                  null,
                  TransactionKind.FX_CONVERSION,
                  null,
                  null),
              TransactionStatus.POSTED,
              null);
      FxConversionId id = FxConversionId.random();
      conversions.insert(
          new FxConversionRepository.NewConversion(
              id,
              command.ledgerId(),
              posted.transactionId(),
              source.id(),
              target.id(),
              command.sourceAmount(),
              targetAmount,
              command.rate().value(),
              amounts.unroundedTargetMinor(),
              FxMath.ROUNDING.name(),
              amounts.residualMinor(),
              command.rateSource(),
              command.quoteReference(),
              principal));
      FxConversion conversion = conversions.find(id).orElseThrow();
      events.fxConverted(conversion, posted.effectiveAt());
      transactions.checkFxConstraints();
      return conversion;
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<FxConversion> find(FxConversionId id) {
    return conversions.find(id);
  }

  /** The posted balance of every FX position account of a ledger, by currency. */
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<FxPosition> positions(LedgerId ledgerId) {
    if (ledgers.find(ledgerId).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + ledgerId + " does not exist");
    }
    return accounts.findAllByRole(ledgerId, SystemRole.FX_POSITION).stream()
        .map(a -> new FxPosition(a, snapshot(a).posted()))
        .toList();
  }

  private BalanceSnapshot snapshot(Account account) {
    AccountBalance balance =
        balances
            .find(account.id())
            .orElseThrow(() -> new IllegalStateException("No balance row for " + account.id()));
    return BalanceSnapshot.of(account, balance);
  }

  private Account account(AccountId id) {
    return accounts
        .find(id)
        .orElseThrow(() ->
            new LedgerException(LedgerErrorCode.ACCOUNT_NOT_FOUND, "account " + id + " not found"));
  }

  private Account position(LedgerId ledgerId, CurrencyCode currency) {
    return accounts
        .findByRole(ledgerId, currency, SystemRole.FX_POSITION)
        .orElseThrow(() ->
            new LedgerException(
                LedgerErrorCode.FX_POSITION_ACCOUNT_MISSING,
                "ledger " + ledgerId + " has no FX position account for " + currency));
  }

  private CurrencyUnit unit(CurrencyCode currency) {
    return currencies
        .find(currency)
        .orElseThrow(() ->
            new LedgerException(
                LedgerErrorCode.UNSUPPORTED_CURRENCY,
                "currency " + currency + " is not supported"));
  }
}
