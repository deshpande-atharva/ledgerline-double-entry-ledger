package com.ledgerline.payments.domain;

/** CARD payments go through a processor; WALLET payments are holds on a customer wallet. */
public enum PaymentMethod {
  CARD,
  WALLET
}
