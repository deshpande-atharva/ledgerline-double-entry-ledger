package com.ledgerline.webhooks;

import com.ledgerline.webhooks.application.DispatchObserver;
import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.WebhookDelivery;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import org.springframework.transaction.support.TransactionSynchronizationManager;

/**
 * Observes every webhook request: counts requests made while a database transaction was active on
 * the sending thread, and can make the worker stop after a request and before recording it.
 */
public class RecordingDispatchObserver implements DispatchObserver {

  private final AtomicInteger sends = new AtomicInteger();
  private final AtomicInteger sendsInsideTransaction = new AtomicInteger();
  private final Set<UUID> stopAfterSend = ConcurrentHashMap.newKeySet();
  private final Set<UUID> stopNextSendTo = ConcurrentHashMap.newKeySet();
  private final Set<UUID> stopEverySendTo = ConcurrentHashMap.newKeySet();

  @Override
  public void beforeSend(WebhookDelivery delivery) {
    sends.incrementAndGet();
    if (TransactionSynchronizationManager.isActualTransactionActive()
        || TransactionSynchronizationManager.isSynchronizationActive()) {
      sendsInsideTransaction.incrementAndGet();
    }
  }

  @Override
  public void afterSend(WebhookDelivery delivery, SendResult result) {
    if (stopAfterSend.remove(delivery.id())
        || stopNextSendTo.remove(delivery.endpointId())
        || stopEverySendTo.contains(delivery.endpointId())) {
      throw new IllegalStateException("worker stopped after sending delivery " + delivery.id());
    }
  }

  /** The next attempt of this delivery stops after its request, before recording the outcome. */
  public void stopAfterSend(UUID deliveryId) {
    stopAfterSend.add(deliveryId);
  }

  /** The next attempt to this endpoint stops after its request, before recording the outcome. */
  public void stopNextSendTo(UUID endpointId) {
    stopNextSendTo.add(endpointId);
  }

  /** Every attempt to this endpoint stops after its request, until {@link #resume} is called. */
  public void stopEverySendTo(UUID endpointId) {
    stopEverySendTo.add(endpointId);
  }

  public void resume(UUID endpointId) {
    stopEverySendTo.remove(endpointId);
  }

  public int sends() {
    return sends.get();
  }

  public int sendsInsideTransaction() {
    return sendsInsideTransaction.get();
  }
}
