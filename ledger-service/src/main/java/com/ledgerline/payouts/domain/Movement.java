package com.ledgerline.payouts.domain;

/** What a payable source transaction did to the merchant's payable. */
public enum Movement {
  /** A card capture (net of the platform fee) or a wallet capture (gross): positive. */
  CAPTURE,
  /** The platform fee of a wallet capture: negative. */
  FEE,
  /** A card or wallet refund: negative. */
  REFUND
}
