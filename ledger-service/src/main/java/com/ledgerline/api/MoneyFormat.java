package com.ledgerline.api;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.shared.money.AmountOverflowException;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import com.ledgerline.shared.money.InvalidAmountFormatException;
import com.ledgerline.shared.money.Money;
import org.springframework.stereotype.Component;

/** Converts between JSON money and minor units using each currency's exponent. */
@Component
class MoneyFormat {

  private final LedgerQueryService ledgers;

  MoneyFormat(LedgerQueryService ledgers) {
    this.ledgers = ledgers;
  }

  Money parse(MoneyJson json) {
    CurrencyUnit unit = unit(CurrencyCode.of(json.currency()));
    try {
      return unit.parse(json.amount());
    } catch (InvalidAmountFormatException e) {
      throw ApiException.badRequest("INVALID_AMOUNT_FORMAT", e.getMessage());
    } catch (AmountOverflowException e) {
      throw ApiException.badRequest("AMOUNT_OVERFLOW", e.getMessage());
    }
  }

  MoneyJson format(Money money) {
    return new MoneyJson(unit(money.currency()).format(money), money.currency().value());
  }

  MoneyJson format(long amountMinor, CurrencyCode currency) {
    return format(Money.of(amountMinor, currency));
  }

  private CurrencyUnit unit(CurrencyCode code) {
    return ledgers
        .currency(code)
        .orElseThrow(() ->
            new LedgerException(
                LedgerErrorCode.UNSUPPORTED_CURRENCY, "currency " + code + " is not supported"));
  }
}
