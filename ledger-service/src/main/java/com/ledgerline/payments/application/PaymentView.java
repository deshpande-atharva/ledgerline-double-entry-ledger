package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.Attempt;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.PaymentEvent;
import com.ledgerline.payments.domain.Refund;
import java.util.List;

/** A payment with its processor attempts, its status timeline and its refunds. */
public record PaymentView(
    Payment payment, List<Attempt> attempts, List<PaymentEvent> events, List<Refund> refunds) {

  public PaymentView {
    attempts = List.copyOf(attempts);
    events = List.copyOf(events);
    refunds = List.copyOf(refunds);
  }
}
