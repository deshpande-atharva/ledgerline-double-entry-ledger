package com.ledgerline.activity;

import com.ledgerline.consumer.ConsumerContainers;
import com.ledgerline.consumer.ConsumerStatus;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.outbox.TopicProvisioner;
import java.time.Duration;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.SmartLifecycle;
import org.springframework.kafka.listener.ConcurrentMessageListenerContainer;
import org.springframework.stereotype.Component;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Runs the consumers of the merchant activity projection. Every instance reconciles its running
 * consumers with projection_state: one for the active version and, during a rebuild, one for the
 * version being built, each in its own consumer group.
 *
 * <p>A rebuild consumes the payments topic from the earliest offset into a new version. Once its
 * committed offsets have reached the active group's on every partition and it has nothing parked,
 * one transaction makes it the active version; reads switch with that commit, since every read
 * joins projection_state. The previous version's consumer then stops and its rows are deleted.
 */
@Component
@ConditionalOnProperty(name = "ledgerline.events.consumers.enabled", havingValue = "true")
class MerchantActivityProjection implements SmartLifecycle {

  private static final Logger log = LoggerFactory.getLogger(MerchantActivityProjection.class);

  private final MerchantActivityRepository repository;
  private final ConsumerContainers containers;
  private final ConsumerStatus status;
  private final TopicProvisioner topics;
  private final TransactionTemplate transactions;
  private final Duration interval;
  private final int concurrency;
  private final Map<Integer, ConcurrentMessageListenerContainer<byte[], byte[]>> running =
      new ConcurrentHashMap<>();
  private ScheduledExecutorService scheduler;
  private volatile boolean started;

  MerchantActivityProjection(
      MerchantActivityRepository repository,
      ConsumerContainers containers,
      ConsumerStatus status,
      TopicProvisioner topics,
      PlatformTransactionManager transactionManager,
      @Value("${ledgerline.events.projection.reconcile-interval:1s}") Duration interval,
      @Value("${ledgerline.events.consumers.concurrency:1}") int concurrency) {
    this.repository = repository;
    this.containers = containers;
    this.status = status;
    this.topics = topics;
    this.transactions = new TransactionTemplate(transactionManager);
    this.interval = interval;
    this.concurrency = concurrency;
  }

  @Override
  public synchronized void start() {
    scheduler =
        Executors.newSingleThreadScheduledExecutor(r -> {
          Thread t = new Thread(r, "merchant-activity-projection");
          t.setDaemon(true);
          return t;
        });
    scheduler.scheduleWithFixedDelay(
        this::reconcileQuietly, 0, interval.toMillis(), TimeUnit.MILLISECONDS);
    started = true;
  }

  @Override
  public synchronized void stop() {
    started = false;
    if (scheduler != null) {
      scheduler.shutdownNow();
      try {
        scheduler.awaitTermination(30, TimeUnit.SECONDS);
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
      }
    }
    running.values().forEach(ConcurrentMessageListenerContainer::stop);
    running.clear();
  }

  @Override
  public boolean isRunning() {
    return started;
  }

  /**
   * Starts a rebuild into a new projection version.
   *
   * @throws ProjectionException if a rebuild is already running
   */
  UUID startRebuild(UUID principal) {
    UUID id = UUID.randomUUID();
    transactions.executeWithoutResult(tx -> {
      MerchantActivityRepository.State state = repository.lockState();
      if (state.buildingVersion().isPresent()) {
        throw new ProjectionException(
            "PROJECTION_REBUILD_IN_PROGRESS",
            "version " + state.buildingVersion().get() + " is already being built");
      }
      repository.startBuilding(id, repository.nextVersion(), principal);
    });
    if (scheduler != null) {
      scheduler.execute(this::reconcileQuietly);
    }
    return id;
  }

  Set<Integer> runningVersions() {
    return Set.copyOf(running.keySet());
  }

  private void reconcileQuietly() {
    try {
      reconcile();
    } catch (RuntimeException e) {
      log.warn("Merchant activity projection reconciliation failed: {}", e.toString());
    }
  }

  synchronized void reconcile() {
    MerchantActivityRepository.State state = repository.state();
    Set<Integer> desired = new HashSet<>();
    desired.add(state.activeVersion());
    state.buildingVersion().ifPresent(desired::add);
    if (!desired.stream().allMatch(running::containsKey)) {
      topics.ensureTopics();
    }
    for (int version : desired) {
      running.computeIfAbsent(version, this::startContainer);
    }
    for (int version : Set.copyOf(running.keySet())) {
      if (!desired.contains(version)) {
        running.remove(version).stop();
        log.info("Stopped merchant activity projection version {}", version);
      }
    }
    state
        .buildingVersion()
        .ifPresent(building -> switchIfCaughtUp(state.activeVersion(), building));
  }

  private ConcurrentMessageListenerContainer<byte[], byte[]> startContainer(int version) {
    ConcurrentMessageListenerContainer<byte[], byte[]> container =
        containers.create(
            new MerchantActivityHandler(version, repository),
            MerchantActivityHandler.groupId(version),
            List.of(EventTopics.PAYMENTS),
            concurrency);
    container.start();
    log.info("Started merchant activity projection version {}", version);
    return container;
  }

  private void switchIfCaughtUp(int active, int building) {
    if (!caughtUp(active, building)) {
      return;
    }
    Boolean switched =
        transactions.execute(tx -> {
          MerchantActivityRepository.State state = repository.lockState();
          if (state.activeVersion() != active
              || state.buildingVersion().filter(v -> v == building).isEmpty()) {
            return false;
          }
          repository.switchTo(building);
          return true;
        });
    if (Boolean.TRUE.equals(switched)) {
      log.info("Merchant activity projection switched from version {} to {}", active, building);
      var previous = running.remove(active);
      if (previous != null) {
        previous.stop();
      }
      int deleted;
      do {
        deleted = repository.deleteVersion(active, 5_000);
      } while (deleted > 0);
    }
  }

  private boolean caughtUp(int active, int building) {
    if (status.parkedCount(MerchantActivityHandler.consumerName(building)) > 0) {
      return false;
    }
    Map<Integer, Long> live =
        status.committedOffsets(MerchantActivityHandler.groupId(active), EventTopics.PAYMENTS);
    Map<Integer, Long> rebuilt =
        status.committedOffsets(MerchantActivityHandler.groupId(building), EventTopics.PAYMENTS);
    for (int partition = 0; partition < topics.partitions(); partition++) {
      if (rebuilt.getOrDefault(partition, 0L) < live.getOrDefault(partition, 0L)) {
        return false;
      }
    }
    return true;
  }
}
