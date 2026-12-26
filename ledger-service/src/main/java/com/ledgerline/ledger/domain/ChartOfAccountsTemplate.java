package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.List;

/** The accounts every payments-platform ledger starts with. */
public final class ChartOfAccountsTemplate {

  public static final String BANK_CASH = "BANK_CASH";
  public static final String PROCESSOR_RECEIVABLE = "PROCESSOR_RECEIVABLE";
  public static final String SETTLEMENT_CLEARING = "SETTLEMENT_CLEARING";
  public static final String MERCHANT_PAYABLE = "MERCHANT_PAYABLE";
  public static final String CUSTOMER_WALLETS = "CUSTOMER_WALLETS";
  public static final String FEE_REVENUE = "FEE_REVENUE";
  public static final String SUSPENSE = "SUSPENSE";
  public static final String WRITE_OFF_EXPENSE = "WRITE_OFF_EXPENSE";
  public static final String PROCESSOR_FEE_EXPENSE = "PROCESSOR_FEE_EXPENSE";
  public static final String PAYOUTS_IN_TRANSIT = "PAYOUTS_IN_TRANSIT";
  public static final String BANK_FEE_EXPENSE = "BANK_FEE_EXPENSE";
  public static final String FX_POSITION_PREFIX = "FX_POSITION_";

  private ChartOfAccountsTemplate() {}

  public static String fxPositionCode(CurrencyCode currency) {
    return FX_POSITION_PREFIX + currency.value();
  }

  public static List<AccountSpec> accountsFor(CurrencyCode currency) {
    return List.of(
        new AccountSpec(
            BANK_CASH,
            "Cash at settlement bank",
            AccountType.ASSET,
            NormalBalance.DEBIT,
            currency,
            true,
            SystemRole.BANK_CASH),
        new AccountSpec(
            PROCESSOR_RECEIVABLE,
            "Receivable from card processor",
            AccountType.ASSET,
            NormalBalance.DEBIT,
            currency,
            true),
        new AccountSpec(
            SETTLEMENT_CLEARING,
            "Settlement clearing",
            AccountType.ASSET,
            NormalBalance.DEBIT,
            currency,
            true,
            SystemRole.SETTLEMENT_CLEARING),
        new AccountSpec(
            MERCHANT_PAYABLE,
            "Payable to merchants",
            AccountType.LIABILITY,
            NormalBalance.CREDIT,
            currency,
            true),
        new AccountSpec(
            CUSTOMER_WALLETS,
            "Customer wallet balances",
            AccountType.LIABILITY,
            NormalBalance.CREDIT,
            currency,
            false),
        new AccountSpec(
            FEE_REVENUE,
            "Processing fee revenue",
            AccountType.REVENUE,
            NormalBalance.CREDIT,
            currency,
            true,
            SystemRole.FEE_REVENUE),
        new AccountSpec(
            fxPositionCode(currency),
            "FX position " + currency.value(),
            AccountType.ASSET,
            NormalBalance.DEBIT,
            currency,
            true,
            SystemRole.FX_POSITION),
        new AccountSpec(
            SUSPENSE,
            "Suspense for unmatched items",
            AccountType.LIABILITY,
            NormalBalance.CREDIT,
            currency,
            true),
        new AccountSpec(
            WRITE_OFF_EXPENSE,
            "Write-off expense",
            AccountType.EXPENSE,
            NormalBalance.DEBIT,
            currency,
            true),
        new AccountSpec(
            PROCESSOR_FEE_EXPENSE,
            "Processor fee expense",
            AccountType.EXPENSE,
            NormalBalance.DEBIT,
            currency,
            true,
            SystemRole.PROCESSOR_FEE_EXPENSE),
        new AccountSpec(
            PAYOUTS_IN_TRANSIT,
            "Merchant payouts in transit",
            AccountType.LIABILITY,
            NormalBalance.CREDIT,
            currency,
            false,
            SystemRole.PAYOUTS_IN_TRANSIT),
        new AccountSpec(
            BANK_FEE_EXPENSE,
            "Bank fee expense",
            AccountType.EXPENSE,
            NormalBalance.DEBIT,
            currency,
            true,
            SystemRole.BANK_FEE_EXPENSE));
  }
}
