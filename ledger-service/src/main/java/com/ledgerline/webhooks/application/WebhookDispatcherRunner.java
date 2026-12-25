package com.ledgerline.webhooks.application;

import java.time.Duration;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.SmartLifecycle;
import org.springframework.stereotype.Component;

/**
 * Runs the dispatcher workers and its maintenance. Several workers, here or in other instances, can
 * share one backlog: each claims different rows, and a delivery belongs to one worker for the
 * length of its lease.
 */
@Component
@ConditionalOnProperty(
    name = "ledgerline.webhooks.dispatcher.enabled",
    havingValue = "true",
    matchIfMissing = true)
class WebhookDispatcherRunner implements SmartLifecycle {

  private static final Logger log = LoggerFactory.getLogger(WebhookDispatcherRunner.class);

  private final WebhookDispatcher dispatcher;
  private final WebhookSettings.Dispatcher settings;
  private ExecutorService workers;
  private ScheduledExecutorService maintenance;
  private volatile boolean running;

  WebhookDispatcherRunner(WebhookDispatcher dispatcher, WebhookSettings settings) {
    this.dispatcher = dispatcher;
    this.settings = settings.dispatcher();
  }

  @Override
  public synchronized void start() {
    running = true;
    AtomicInteger counter = new AtomicInteger();
    workers =
        Executors.newFixedThreadPool(
            settings.threads(),
            r -> {
              Thread t = new Thread(r, "webhook-dispatcher-" + counter.incrementAndGet());
              t.setDaemon(true);
              return t;
            });
    for (int i = 0; i < settings.threads(); i++) {
      workers.execute(this::work);
    }
    maintenance =
        Executors.newSingleThreadScheduledExecutor(r -> {
          Thread t = new Thread(r, "webhook-maintenance");
          t.setDaemon(true);
          return t;
        });
    maintenance.scheduleWithFixedDelay(
        this::maintainQuietly, 0, settings.maintenanceInterval().toMillis(), TimeUnit.MILLISECONDS);
  }

  private void work() {
    Duration idle = settings.pollInterval();
    while (running) {
      try {
        if (dispatcher.dispatchBatch() == 0) {
          sleep(idle);
        }
      } catch (RuntimeException e) {
        log.warn("Webhook dispatch failed: {}", e.toString());
        sleep(idle);
      }
    }
  }

  private void maintainQuietly() {
    try {
      dispatcher.maintain();
    } catch (RuntimeException e) {
      log.warn("Webhook maintenance failed: {}", e.toString());
    }
  }

  private void sleep(Duration duration) {
    try {
      Thread.sleep(duration.toMillis());
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      running = false;
    }
  }

  @Override
  public synchronized void stop() {
    running = false;
    for (ExecutorService executor : new ExecutorService[] {workers, maintenance}) {
      if (executor != null) {
        executor.shutdownNow();
        try {
          executor.awaitTermination(30, TimeUnit.SECONDS);
        } catch (InterruptedException e) {
          Thread.currentThread().interrupt();
        }
      }
    }
  }

  @Override
  public boolean isRunning() {
    return running;
  }
}
