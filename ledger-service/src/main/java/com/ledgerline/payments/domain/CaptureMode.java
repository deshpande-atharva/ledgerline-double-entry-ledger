package com.ledgerline.payments.domain;

/** AUTOMATIC captures the full amount right after a successful authorization, as its own step. */
public enum CaptureMode {
  AUTOMATIC,
  MANUAL
}
