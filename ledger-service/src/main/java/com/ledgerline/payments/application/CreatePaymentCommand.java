package com.ledgerline.payments.application;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.payments.domain.CaptureMode;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.PaymentMethod;
import com.ledgerline.shared.money.Money;
import java.util.Objects;

/**
 * A new payment. A CARD payment carries a simulated card token and no wallet; a WALLET payment
 * carries the wallet account it is paid from and no token.
 */
public record CreatePaymentCommand(
    MerchantId merchantId,
    Money amount,
    PaymentMethod method,
    String cardToken,
    AccountId walletAccountId,
    CaptureMode captureMode,
    String description,
    String externalReference) {

  public CreatePaymentCommand {
    Objects.requireNonNull(merchantId, "merchantId");
    Objects.requireNonNull(amount, "amount");
    Objects.requireNonNull(method, "method");
    Objects.requireNonNull(captureMode, "captureMode");
  }
}
