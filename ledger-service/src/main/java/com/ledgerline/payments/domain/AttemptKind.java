package com.ledgerline.payments.domain;

/** SEND performs the operation at the processor; INQUIRY asks for the result of an earlier SEND. */
public enum AttemptKind {
  SEND,
  INQUIRY
}
