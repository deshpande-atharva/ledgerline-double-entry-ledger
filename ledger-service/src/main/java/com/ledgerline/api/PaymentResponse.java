package com.ledgerline.api;

import com.ledgerline.payments.domain.AttemptKind;
import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.CaptureMode;
import com.ledgerline.payments.domain.FenceState;
import com.ledgerline.payments.domain.PaymentMethod;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.PaymentStatus;
import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

record PaymentResponse(
    UUID id,
    UUID ledgerId,
    UUID merchantId,
    PaymentMethod method,
    @Schema(
            description =
                "Current status. In-flight statuses (AUTHORIZING, CAPTURING, CANCELING) mean a"
                    + " processor request is outstanding; *_UNKNOWN statuses mean the processor may"
                    + " have acted and the outcome is being resolved with that same processor;"
                    + " EXPIRED means the authorization was neither captured nor canceled before"
                    + " authorizationExpiresAt")
        PaymentStatus status,
    @Schema(nullable = true, description = "Why a DECLINED or FAILED payment ended")
        String failureCode,
    @Schema(
            nullable = true,
            description =
                "CARD payments failed for lack of a processor record: progress of the cancel sent"
                    + " under the authorization key so that a late copy of it is never applied")
        FenceState fenceState,
    MoneyJson amount,
    CaptureMode captureMode,
    @Schema(nullable = true) UUID walletAccountId,
    @Schema(nullable = true, description = "WALLET: the hold reserving the amount") UUID holdId,
    @Schema(nullable = true, description = "CARD: the processor, fixed once assigned")
        UUID processorId,
    @Schema(nullable = true) String processorReference,
    @Schema(
            nullable = true,
            description =
                "When the authorization stops being capturable: the processor validity window"
                    + " (CARD) or the hold expiry (WALLET). Set once the payment is authorized")
        Instant authorizationExpiresAt,
    @Schema(nullable = true) MoneyJson capturedAmount,
    @Schema(nullable = true) MoneyJson fee,
    @Schema(nullable = true, description = "CARD: the PAYMENT_CAPTURE transaction")
        UUID captureTransactionId,
    @Schema(nullable = true, description = "WALLET: the PAYMENT_FEE transaction")
        UUID feeTransactionId,
    @Schema(nullable = true) String description,
    @Schema(nullable = true) String externalReference,
    UUID createdBy,
    Instant createdAt,
    Instant updatedAt,
    long version,
    List<Attempt> attempts,
    List<Event> events,
    List<RefundResponse> refunds) {

  record Attempt(
      UUID id,
      int attemptNo,
      PaymentOperation operation,
      AttemptKind kind,
      UUID processorId,
      String processorIdempotencyKey,
      @Schema(nullable = true) MoneyJson amount,
      Instant sentAt,
      @Schema(nullable = true) Instant completedAt,
      AttemptOutcome outcome,
      @Schema(nullable = true) Integer httpStatus,
      @Schema(nullable = true) String errorClass,
      @Schema(nullable = true) Long latencyMs,
      @Schema(nullable = true, description = "REFUND requests: the refund they belong to")
          UUID refundId) {}

  record Event(
      int seq,
      @Schema(nullable = true) PaymentStatus fromStatus,
      PaymentStatus toStatus,
      String cause,
      @Schema(nullable = true) UUID attemptId,
      UUID principal,
      Instant recordedAt) {}
}
