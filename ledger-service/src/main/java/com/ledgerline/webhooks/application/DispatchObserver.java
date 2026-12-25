package com.ledgerline.webhooks.application;

import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.WebhookDelivery;

/** Notified around each webhook request, outside any database transaction. */
public interface DispatchObserver {

  DispatchObserver NONE = new DispatchObserver() {};

  default void beforeSend(WebhookDelivery delivery) {}

  /** Called after the request and before its outcome is recorded. */
  default void afterSend(WebhookDelivery delivery, SendResult result) {}
}
