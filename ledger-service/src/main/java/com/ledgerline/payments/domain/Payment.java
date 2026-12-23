package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.util.Optional;

/** A payment intent and its current state. */
public record Payment(
    PaymentId id,
    LedgerId ledgerId,
    MerchantId merchantId,
    PaymentMethod method,
    long amountMinor,
    CurrencyCode currency,
    CaptureMode captureMode,
    Optional<String> cardToken,
    Optional<AccountId> walletAccountId,
    Optional<HoldId> holdId,
    Optional<ProcessorId> processorId,
    Optional<String> processorReference,
    PaymentStatus status,
    Optional<String> failureCode,
    int feeBps,
    long feeFixedMinor,
    Optional<Long> capturedAmountMinor,
    Optional<Long> feeMinor,
    Optional<AccountId> feeAccountId,
    Optional<TransactionId> captureTransactionId,
    Optional<TransactionId> feeTransactionId,
    Optional<String> description,
    Optional<String> externalReference,
    Optional<Instant> nextResolutionAt,
    PrincipalId createdBy,
    Instant createdAt,
    Instant updatedAt,
    long version) {

  public Payment withStatus(PaymentStatus next, String failure) {
    return new Payment(
        id,
        ledgerId,
        merchantId,
        method,
        amountMinor,
        currency,
        captureMode,
        cardToken,
        walletAccountId,
        holdId,
        processorId,
        processorReference,
        next,
        Optional.ofNullable(failure),
        feeBps,
        feeFixedMinor,
        capturedAmountMinor,
        feeMinor,
        feeAccountId,
        captureTransactionId,
        feeTransactionId,
        description,
        externalReference,
        nextResolutionAt,
        createdBy,
        createdAt,
        updatedAt,
        version);
  }

  public Payment withStatus(PaymentStatus next) {
    return withStatus(next, failureCode.orElse(null));
  }

  public Payment withProcessor(ProcessorId processor) {
    return new Payment(
        id,
        ledgerId,
        merchantId,
        method,
        amountMinor,
        currency,
        captureMode,
        cardToken,
        walletAccountId,
        holdId,
        Optional.of(processor),
        processorReference,
        status,
        failureCode,
        feeBps,
        feeFixedMinor,
        capturedAmountMinor,
        feeMinor,
        feeAccountId,
        captureTransactionId,
        feeTransactionId,
        description,
        externalReference,
        nextResolutionAt,
        createdBy,
        createdAt,
        updatedAt,
        version);
  }

  public Payment withProcessorReference(String reference) {
    return new Payment(
        id,
        ledgerId,
        merchantId,
        method,
        amountMinor,
        currency,
        captureMode,
        cardToken,
        walletAccountId,
        holdId,
        processorId,
        Optional.of(reference),
        status,
        failureCode,
        feeBps,
        feeFixedMinor,
        capturedAmountMinor,
        feeMinor,
        feeAccountId,
        captureTransactionId,
        feeTransactionId,
        description,
        externalReference,
        nextResolutionAt,
        createdBy,
        createdAt,
        updatedAt,
        version);
  }

  public Payment withHold(HoldId hold) {
    return new Payment(
        id,
        ledgerId,
        merchantId,
        method,
        amountMinor,
        currency,
        captureMode,
        cardToken,
        walletAccountId,
        Optional.of(hold),
        processorId,
        processorReference,
        status,
        failureCode,
        feeBps,
        feeFixedMinor,
        capturedAmountMinor,
        feeMinor,
        feeAccountId,
        captureTransactionId,
        feeTransactionId,
        description,
        externalReference,
        nextResolutionAt,
        createdBy,
        createdAt,
        updatedAt,
        version);
  }

  /** Records a confirmed capture: the amount, the fee and the ledger transactions moving them. */
  public Payment withCapture(
      long captured,
      long fee,
      AccountId feeAccount,
      TransactionId captureTransaction,
      TransactionId feeTransaction) {
    return new Payment(
        id,
        ledgerId,
        merchantId,
        method,
        amountMinor,
        currency,
        captureMode,
        cardToken,
        walletAccountId,
        holdId,
        processorId,
        processorReference,
        PaymentStatus.CAPTURED,
        failureCode,
        feeBps,
        feeFixedMinor,
        Optional.of(captured),
        Optional.of(fee),
        Optional.of(feeAccount),
        Optional.ofNullable(captureTransaction),
        Optional.ofNullable(feeTransaction),
        description,
        externalReference,
        nextResolutionAt,
        createdBy,
        createdAt,
        updatedAt,
        version);
  }

  public Payment withNextResolutionAt(Instant next) {
    return new Payment(
        id,
        ledgerId,
        merchantId,
        method,
        amountMinor,
        currency,
        captureMode,
        cardToken,
        walletAccountId,
        holdId,
        processorId,
        processorReference,
        status,
        failureCode,
        feeBps,
        feeFixedMinor,
        capturedAmountMinor,
        feeMinor,
        feeAccountId,
        captureTransactionId,
        feeTransactionId,
        description,
        externalReference,
        Optional.ofNullable(next),
        createdBy,
        createdAt,
        updatedAt,
        version);
  }
}
