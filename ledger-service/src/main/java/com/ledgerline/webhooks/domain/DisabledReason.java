package com.ledgerline.webhooks.domain;

/**
 * Why an endpoint is disabled: by an administrator, because it answered 410 Gone, or because its
 * recent deliveries all failed and it has had no success for the configured period.
 */
public enum DisabledReason {
  MANUAL,
  GONE,
  FAILING
}
