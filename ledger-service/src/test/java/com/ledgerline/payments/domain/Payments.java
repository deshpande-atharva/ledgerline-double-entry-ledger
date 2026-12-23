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
    return new Payment(
        PaymentId.of(new UUID(1, 1)),
        LedgerId.of(new UUID(2, 2)),
        MerchantId.of(new UUID(3, 3)),
        PaymentMethod.CARD,
        amountMinor,
        CurrencyCode.of("USD"),
        CaptureMode.MANUAL,
        Optional.of("tok_visa_ok"),
        Optional.empty(),
        Optional.empty(),
        Optional.of(ProcessorId.of(new UUID(4, 4))),
        Optional.empty(),
        status,
        Optional.empty(),
        250,
        30,
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        PrincipalId.of(new UUID(0, 0)),
        now,
        now,
        0);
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

  static List<Attempt> none() {
    return List.of();
  }
}
