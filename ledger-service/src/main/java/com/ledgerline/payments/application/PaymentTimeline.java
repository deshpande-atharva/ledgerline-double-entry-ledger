package com.ledgerline.payments.application;

import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.RefundStatusChanged;
import com.ledgerline.events.v1.RefundsSummary;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.outbox.AggregateType;
import com.ledgerline.outbox.OutboxWriter;
import com.ledgerline.payments.domain.AttemptId;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.PaymentRules;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.Refund;
import com.ledgerline.payments.domain.RefundStatus;
import com.ledgerline.payments.persistence.PaymentPartyRepository;
import com.ledgerline.payments.persistence.PaymentRepository;
import com.ledgerline.payments.persistence.RefundRepository;
import java.util.List;
import org.springframework.stereotype.Component;

/**
 * Records a payment's timeline: each entry is a payment_events row and, in the same transaction,
 * the outbox event that publishes it. Callers hold the payment row lock, so events of one payment
 * are numbered in commit order.
 */
@Component
class PaymentTimeline {

  private final PaymentRepository payments;
  private final RefundRepository refunds;
  private final PaymentPartyRepository parties;
  private final OutboxWriter outbox;

  PaymentTimeline(
      PaymentRepository payments,
      RefundRepository refunds,
      PaymentPartyRepository parties,
      OutboxWriter outbox) {
    this.payments = payments;
    this.refunds = refunds;
    this.parties = parties;
    this.outbox = outbox;
  }

  void record(
      Payment payment,
      PaymentStatus from,
      PaymentStatus to,
      String cause,
      AttemptId attempt,
      PrincipalId principal) {
    PaymentRepository.RecordedEvent recorded =
        payments.appendEvent(payment, from, to, cause, attempt, principal);
    outbox.append(
        AggregateType.PAYMENT,
        PaymentStatusChanged.class,
        payment.id().value(),
        recorded.id(),
        payment.ledgerId().value(),
        recorded.recordedAt(),
        envelope -> paymentChanged(envelope, payment, from, to, cause, attempt, principal));
  }

  void recordRefund(
      Payment payment,
      PaymentStatus from,
      PaymentStatus to,
      Refund refund,
      String cause,
      AttemptId attempt,
      PrincipalId principal) {
    PaymentRepository.RecordedEvent recorded =
        payments.appendEvent(payment, from, to, cause, attempt, principal);
    outbox.append(
        AggregateType.PAYMENT,
        RefundStatusChanged.class,
        payment.id().value(),
        recorded.id(),
        payment.ledgerId().value(),
        recorded.recordedAt(),
        envelope ->
            RefundStatusChanged.newBuilder()
                .setEnvelope(envelope)
                .setRefundId(refund.id().value().toString())
                .setPaymentId(payment.id().value().toString())
                .setLedgerId(payment.ledgerId().value().toString())
                .setMerchantId(payment.merchantId().value().toString())
                .setMethod(payment.method().name())
                .setRefundStatus(refund.status().name())
                .setAmountMinor(refund.amountMinor())
                .setPaymentAmountMinor(payment.amountMinor())
                .setCurrency(payment.currency().value())
                .setReason(refund.reason())
                .setRefundTransactionId(
                    refund.refundTransactionId().map(t -> t.value().toString()).orElse(null))
                .setFromPaymentStatus(from.name())
                .setPaymentStatus(to.name())
                .setCause(cause)
                .setCapturedAmountMinor(payment.capturedAmountMinor().orElse(null))
                .setFeeMinor(payment.feeMinor().orElse(null))
                .setProcessorIntegrationCode(integrationCode(payment))
                .setAttemptId(attempt == null ? null : attempt.value().toString())
                .setPrincipal(principal.value().toString())
                .setRefunds(summary(payment))
                .setPaymentCreatedAt(payment.createdAt())
                .setExternalReference(payment.externalReference().orElse(null))
                .setRefundCreatedAt(refund.createdAt())
                .build());
  }

  private PaymentStatusChanged paymentChanged(
      EventEnvelope envelope,
      Payment payment,
      PaymentStatus from,
      PaymentStatus to,
      String cause,
      AttemptId attempt,
      PrincipalId principal) {
    return PaymentStatusChanged.newBuilder()
        .setEnvelope(envelope)
        .setPaymentId(payment.id().value().toString())
        .setLedgerId(payment.ledgerId().value().toString())
        .setMerchantId(payment.merchantId().value().toString())
        .setMethod(payment.method().name())
        .setFromStatus(from == null ? null : from.name())
        .setToStatus(to.name())
        .setCause(cause)
        .setAmountMinor(payment.amountMinor())
        .setCurrency(payment.currency().value())
        .setCapturedAmountMinor(payment.capturedAmountMinor().orElse(null))
        .setFeeMinor(payment.feeMinor().orElse(null))
        .setProcessorIntegrationCode(integrationCode(payment))
        .setAttemptId(attempt == null ? null : attempt.value().toString())
        .setPrincipal(principal.value().toString())
        .setRefunds(summary(payment))
        .setPaymentCreatedAt(payment.createdAt())
        .setExternalReference(payment.externalReference().orElse(null))
        .build();
  }

  private String integrationCode(Payment payment) {
    return payment.processorId().flatMap(parties::findProcessor).map(p -> p.code()).orElse(null);
  }

  private RefundsSummary summary(Payment payment) {
    List<Refund> all = refunds.forPayment(payment.id());
    long reserved =
        all.stream()
            .filter(
                r -> r.status() == RefundStatus.PROCESSING || r.status() == RefundStatus.UNKNOWN)
            .mapToLong(Refund::amountMinor)
            .reduce(0, Math::addExact);
    return RefundsSummary.newBuilder()
        .setCount(all.size())
        .setSucceededMinor(PaymentRules.refunded(all))
        .setReservedMinor(reserved)
        .build();
  }
}
