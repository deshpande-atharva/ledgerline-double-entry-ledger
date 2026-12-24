package io.ledgerline.simulator;

/** The requests a simulated processor accepts. */
public enum Operation {
  AUTHORIZE,
  CAPTURE,
  CANCEL,
  REFUND,
  INQUIRY
}
