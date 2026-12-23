package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.Attempt;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.PaymentEvent;
import java.util.List;

/** A payment with its processor attempts and its status timeline. */
public record PaymentView(Payment payment, List<Attempt> attempts, List<PaymentEvent> events) {

  public PaymentView {
    attempts = List.copyOf(attempts);
    events = List.copyOf(events);
  }
}
