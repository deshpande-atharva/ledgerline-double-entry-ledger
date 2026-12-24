package com.ledgerline.outbox;

import java.util.Collection;
import java.util.Map;
import java.util.UUID;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

/** Read access to the outbox for other modules: publication counts and aggregate versions. */
@Component
public class OutboxReader {

  private final OutboxRepository repository;

  OutboxReader(OutboxRepository repository) {
    this.repository = repository;
  }

  /** Number of events of a topic that the relay has published. */
  @Transactional(readOnly = true)
  public long publishedCount(String topic) {
    return repository.publishedCount(topic);
  }

  /** The latest outbox version of each given aggregate that has outbox events. */
  @Transactional(readOnly = true)
  public Map<UUID, Long> latestVersions(AggregateType type, Collection<UUID> aggregateIds) {
    return repository.latestVersions(type, aggregateIds);
  }

  /** The highest outbox sequence number written so far, or 0. */
  @Transactional(readOnly = true)
  public long latestSeq() {
    return repository.latestSeq();
  }

  /** Number of unpublished outbox events. */
  @Transactional(readOnly = true)
  public long backlog() {
    return repository.backlog().count();
  }
}
