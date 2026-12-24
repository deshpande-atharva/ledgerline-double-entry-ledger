package com.ledgerline.payments.domain;

/**
 * Processing states of a received callback. PENDING awaits processing (or a retry after a
 * processing failure); UNMATCHED names no attempt yet and is retried for a bounded time; the others
 * are settled.
 */
public enum CallbackStatus {
  PENDING,
  APPLIED,
  DUPLICATE,
  NO_OP,
  CONFLICT,
  UNMATCHED
}
