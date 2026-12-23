package com.ledgerline.payments.domain;

import java.util.EnumSet;
import java.util.Map;
import java.util.Set;

/**
 * Payment states. In-flight states (AUTHORIZING, CAPTURING, CANCELING) hold the payment while a
 * processor request is outstanding; unknown states record that the processor may have acted and the
 * outcome must be resolved with that same processor. WALLET payments move between CREATED,
 * AUTHORIZED, DECLINED, CAPTURED and CANCELED only. The database enforces the same table.
 */
public enum PaymentStatus {
  CREATED,
  AUTHORIZING,
  AUTHORIZED,
  DECLINED,
  FAILED,
  AUTH_UNKNOWN,
  CAPTURING,
  CAPTURED,
  CAPTURE_UNKNOWN,
  CANCELING,
  CANCELED,
  CANCEL_UNKNOWN;

  private static final Map<PaymentStatus, Set<PaymentStatus>> CARD =
      Map.ofEntries(
          Map.entry(CREATED, EnumSet.of(AUTHORIZING, FAILED)),
          Map.entry(AUTHORIZING, EnumSet.of(AUTHORIZED, DECLINED, FAILED, AUTH_UNKNOWN)),
          Map.entry(AUTH_UNKNOWN, EnumSet.of(AUTHORIZED, DECLINED, FAILED)),
          Map.entry(AUTHORIZED, EnumSet.of(CAPTURING, CANCELING)),
          Map.entry(CAPTURING, EnumSet.of(CAPTURED, CAPTURE_UNKNOWN, AUTHORIZED)),
          Map.entry(CAPTURE_UNKNOWN, EnumSet.of(CAPTURED, AUTHORIZED)),
          Map.entry(CANCELING, EnumSet.of(CANCELED, CANCEL_UNKNOWN, AUTHORIZED)),
          Map.entry(CANCEL_UNKNOWN, EnumSet.of(CANCELED, AUTHORIZED)));

  private static final Map<PaymentStatus, Set<PaymentStatus>> WALLET =
      Map.of(
          CREATED, EnumSet.of(AUTHORIZED, DECLINED),
          AUTHORIZED, EnumSet.of(CAPTURED, CANCELED));

  public boolean canMoveTo(PaymentMethod method, PaymentStatus next) {
    Map<PaymentStatus, Set<PaymentStatus>> table = method == PaymentMethod.CARD ? CARD : WALLET;
    return table.getOrDefault(this, Set.of()).contains(next);
  }

  public boolean terminal() {
    return this == DECLINED || this == FAILED || this == CAPTURED || this == CANCELED;
  }

  public boolean inFlight() {
    return this == AUTHORIZING || this == CAPTURING || this == CANCELING;
  }

  public boolean unknown() {
    return this == AUTH_UNKNOWN || this == CAPTURE_UNKNOWN || this == CANCEL_UNKNOWN;
  }
}
