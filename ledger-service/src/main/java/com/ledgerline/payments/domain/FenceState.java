package com.ledgerline.payments.domain;

/**
 * Progress of the fence sent after an authorization failed for lack of a processor record: a cancel
 * under the authorization's own key, so that a late copy of the request is never applied.
 */
public enum FenceState {
  /** The fence has not been confirmed yet; the resolver sends it until the processor answers. */
  PENDING,
  /**
   * The processor confirmed the fence: the key is tombstoned and any authorization under it void.
   */
  DONE,
  /** The processor definitively refused the fence; the payment needs manual review. */
  REJECTED
}
