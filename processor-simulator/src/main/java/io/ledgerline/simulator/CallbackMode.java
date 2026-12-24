package io.ledgerline.simulator;

/** How the callback of one processed operation is delivered, scripted through the admin API. */
public enum CallbackMode {
  NORMAL,
  /** Delivered twice with the same event id. */
  DUPLICATE,
  /** Kept back until released through the admin API, so later callbacks overtake it. */
  HELD,
  /** Delivered with the opposite outcome of what was applied. */
  CONFLICTING,
  /** Never delivered. */
  SUPPRESSED
}
