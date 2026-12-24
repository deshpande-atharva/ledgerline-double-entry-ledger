package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;

/** Payment and attempt values for domain tests. */
final class Payments {

  private Payments() {}

  static Payment card(PaymentStatus status, long amountMinor) {
    Instant now = Instant.parse("2026-12-01T10:00:00Z");
    return Payment.builder()
        .id(PaymentId.of(new UUID(1, 1)))
        .ledgerId(LedgerId.of(new UUID(2, 2)))
        .merchantId(MerchantId.of(new UUID(3, 3)))
        .method(PaymentMethod.CARD)
        .amountMinor(amountMinor)
        .currency(CurrencyCode.of("USD"))
        .captureMode(CaptureMode.MANUAL)
        .cardToken(Optional.of("tok_visa_ok"))
        .processorId(Optional.of(ProcessorId.of(new UUID(4, 4))))
        .status(status)
        .feeBps(250)
        .feeFixedMinor(30)
        .createdBy(PrincipalId.of(new UUID(0, 0)))
        .createdAt(now)
        .updatedAt(now)
        .version(0)
        .build();
  }

  static Attempt attempt(
      PaymentOperation operation, AttemptKind kind, String key, AttemptOutcome outcome) {
    return new Attempt(
        AttemptId.random(),
        PaymentId.of(new UUID(1, 1)),
        ProcessorId.of(new UUID(4, 4)),
        operation,
        kind,
        key,
        1,
        Optional.of(100L),
        Instant.parse("2026-12-01T10:00:00Z"),
        Optional.empty(),
        outcome,
        Optional.empty(),
        Optional.empty(),
        Optional.empty());
  }

  static Payment captured(PaymentStatus status, long capturedMinor) {
    return card(status, capturedMinor).toBuilder()
        .capturedAmountMinor(Optional.of(capturedMinor))
        .feeMinor(Optional.of(0L))
        .build();
  }

  static Refund refund(long amountMinor, RefundStatus status) {
    Instant now = Instant.parse("2026-12-02T10:00:00Z");
    return new Refund(
        RefundId.random(),
        PaymentId.of(new UUID(1, 1)),
        LedgerId.of(new UUID(2, 2)),
        amountMinor,
        "customer request",
        status,
        Optional.empty(),
        Optional.empty(),
        PrincipalId.of(new UUID(0, 0)),
        now,
        status.terminal() ? Optional.of(now) : Optional.empty());
  }

  static List<Attempt> none() {
    return List.of();
  }
}
