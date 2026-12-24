package com.ledgerline.consumer;

import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.function.Predicate;
import org.springframework.transaction.support.TransactionSynchronization;
import org.springframework.transaction.support.TransactionSynchronizationManager;

/**
 * A test consumer that counts, per event, the transactions that applied it and committed. It can be
 * told to fail while applying chosen events, or to stop its thread right after the commit of one
 * event, before the offset is acknowledged.
 */
class CountingHandler implements EventHandler {

  /** Thrown after a commit to end the listener thread before it acknowledges the offset. */
  static final class SimulatedCrash extends RuntimeException {
    private static final long serialVersionUID = 1L;

    SimulatedCrash() {
      super("simulated crash between the database commit and the offset commit");
    }
  }

  private final String name;
  private final Map<UUID, AtomicInteger> committed = new ConcurrentHashMap<>();
  private volatile Predicate<IncomingEvent> failing = e -> false;
  private final Set<UUID> crashAfterCommit = ConcurrentHashMap.newKeySet();
  final CountDownLatch crashed = new CountDownLatch(1);
  final CountDownLatch releaseCrash = new CountDownLatch(1);

  CountingHandler(String name) {
    this.name = name;
  }

  @Override
  public String consumerName() {
    return name;
  }

  void failWhile(Predicate<IncomingEvent> condition) {
    this.failing = condition;
  }

  void crashAfterCommitOf(UUID eventId) {
    crashAfterCommit.add(eventId);
  }

  Map<UUID, AtomicInteger> committed() {
    return committed;
  }

  @Override
  public void apply(IncomingEvent event) {
    if (failing.test(event)) {
      throw new IllegalStateException("handler defect for event " + event.eventId());
    }
    UUID id = event.eventId();
    TransactionSynchronizationManager.registerSynchronization(
        new TransactionSynchronization() {
          @Override
          public void afterCommit() {
            committed.computeIfAbsent(id, k -> new AtomicInteger()).incrementAndGet();
            if (crashAfterCommit.remove(id)) {
              crashed.countDown();
              try {
                releaseCrash.await(60, TimeUnit.SECONDS);
              } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
              }
              throw new SimulatedCrash();
            }
          }
        });
  }
}
