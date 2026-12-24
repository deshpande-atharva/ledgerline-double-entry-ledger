package com.ledgerline.api;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.payments.application.PaymentView;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorId;
import com.ledgerline.payments.domain.ProcessorIntegration;
import com.ledgerline.payments.domain.Refund;
import com.ledgerline.payments.domain.RefundId;
import com.ledgerline.shared.money.CurrencyCode;
import org.springframework.stereotype.Component;

@Component
class PaymentViews {

  private final MoneyFormat money;

  PaymentViews(MoneyFormat money) {
    this.money = money;
  }

  MerchantResponse merchant(Merchant m) {
    return new MerchantResponse(
        m.id().value(),
        m.ledgerId().value(),
        m.code(),
        m.name(),
        m.currency().value(),
        m.payableAccountId().value(),
        m.feeBps(),
        money.format(m.feeFixedMinor(), m.currency()),
        m.createdBy().value(),
        m.createdAt());
  }

  ProcessorIntegrationResponse integration(ProcessorIntegration i) {
    return new ProcessorIntegrationResponse(
        i.id(),
        i.code(),
        i.baseUrl(),
        i.callbackSecretRef(),
        i.enabled(),
        i.createdBy().value(),
        i.createdAt());
  }

  ProcessorResponse processor(Processor p) {
    return new ProcessorResponse(
        p.id().value(),
        p.ledgerId().value(),
        p.code(),
        p.integrationId(),
        p.baseUrl(),
        p.currency().value(),
        p.receivableAccountId().value(),
        p.priority(),
        p.enabled(),
        p.createdBy().value(),
        p.createdAt());
  }

  PaymentResponse payment(PaymentView view) {
    Payment p = view.payment();
    return new PaymentResponse(
        p.id().value(),
        p.ledgerId().value(),
        p.merchantId().value(),
        p.method(),
        p.status(),
        p.failureCode().orElse(null),
        p.fenceState().orElse(null),
        money.format(p.amountMinor(), p.currency()),
        p.captureMode(),
        p.walletAccountId().map(AccountId::value).orElse(null),
        p.holdId().map(HoldId::value).orElse(null),
        p.processorId().map(ProcessorId::value).orElse(null),
        p.processorReference().orElse(null),
        p.authorizationExpiresAt().orElse(null),
        p.capturedAmountMinor().map(a -> money.format(a, p.currency())).orElse(null),
        p.feeMinor().map(a -> money.format(a, p.currency())).orElse(null),
        p.captureTransactionId().map(TransactionId::value).orElse(null),
        p.feeTransactionId().map(TransactionId::value).orElse(null),
        p.description().orElse(null),
        p.externalReference().orElse(null),
        p.createdBy().value(),
        p.createdAt(),
        p.updatedAt(),
        p.version(),
        view.attempts().stream()
            .map(a ->
                new PaymentResponse.Attempt(
                    a.id().value(),
                    a.attemptNo(),
                    a.operation(),
                    a.kind(),
                    a.processorId().value(),
                    a.processorKey(),
                    a.amountMinor().map(x -> money.format(x, p.currency())).orElse(null),
                    a.sentAt(),
                    a.completedAt().orElse(null),
                    a.outcome(),
                    a.httpStatus().orElse(null),
                    a.errorClass().orElse(null),
                    a.latencyMillis().orElse(null),
                    a.refundId().map(RefundId::value).orElse(null)))
            .toList(),
        view.events().stream()
            .map(e ->
                new PaymentResponse.Event(
                    e.seq(),
                    e.fromStatus().orElse(null),
                    e.toStatus(),
                    e.cause(),
                    e.attemptId().map(id -> id.value()).orElse(null),
                    e.principal().value(),
                    e.recordedAt()))
            .toList(),
        view.refunds().stream().map(r -> refund(r, p.currency())).toList());
  }

  RefundResponse refund(Refund r, CurrencyCode currency) {
    return new RefundResponse(
        r.id().value(),
        r.paymentId().value(),
        r.ledgerId().value(),
        money.format(r.amountMinor(), currency),
        r.reason(),
        r.status(),
        r.refundTransactionId().map(TransactionId::value).orElse(null),
        r.createdBy().value(),
        r.createdAt(),
        r.completedAt().orElse(null));
  }
}
