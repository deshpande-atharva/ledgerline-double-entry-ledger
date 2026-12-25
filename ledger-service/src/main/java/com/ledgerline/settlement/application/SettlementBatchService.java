package com.ledgerline.settlement.application;

import com.ledgerline.ledger.application.SettlementPostings;
import com.ledgerline.ledger.application.SettlementPostings.PostedSettlement;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.settlement.domain.SettlementBatch;
import com.ledgerline.settlement.domain.SettlementBatchStatus;
import com.ledgerline.settlement.domain.SettlementItem;
import com.ledgerline.settlement.persistence.SettlementBatchRepository;
import com.ledgerline.settlement.persistence.SettlementBatchRepository.ItemSums;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Optional;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Assigns items to settlement batches and closes batches, inside the transactions of the settlement
 * job's steps.
 */
@Service
public class SettlementBatchService {

  private static final Logger log = LoggerFactory.getLogger(SettlementBatchService.class);

  private final SettlementBatchRepository batches;
  private final SettlementPostings postings;
  private final SettlementEvents events;
  private final SettlementMetrics metrics;
  private final SettlementJobObserver observer;
  private final Clock clock;

  SettlementBatchService(
      SettlementBatchRepository batches,
      SettlementPostings postings,
      SettlementEvents events,
      SettlementMetrics metrics,
      ObjectProvider<SettlementJobObserver> observer,
      Clock clock) {
    this.batches = batches;
    this.postings = postings;
    this.events = events;
    this.metrics = metrics;
    this.observer = observer.getIfAvailable(() -> SettlementJobObserver.NONE);
    this.clock = clock;
  }

  /**
   * Inserts priced items into the run's batch, creating it OPEN if absent. An item whose source is
   * already in a batch is skipped, so a chunk retried after a crash adds nothing twice. When the
   * batch is no longer OPEN nothing is inserted: the items stay unassigned and settle, marked late,
   * in the batch of a later settlement date.
   *
   * @return the number of items inserted
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public int assign(SettlementRun run, List<SettlementItem> items) {
    if (items.isEmpty()) {
      return 0;
    }
    SettlementBatch batch = batches.openOrGet(run.key(), run.processorId());
    if (batch.status() != SettlementBatchStatus.OPEN) {
      log.warn(
          "Settlement batch {} is {}; {} items wait for a later settlement date",
          batch.id(),
          batch.status(),
          items.size());
      metrics.itemsDeferred(run.integrationCode(), run.currency().value(), items.size());
      return 0;
    }
    int inserted = batches.insertItems(batch.id(), items);
    int late = (int) items.stream().filter(SettlementItem::late).count();
    metrics.itemsAssigned(run.integrationCode(), run.currency().value(), inserted, late);
    observer.itemsWritten(run, inserted);
    return inserted;
  }

  /**
   * Closes the run's batch in the caller's transaction: locks the batch row, moves it OPEN to
   * CLOSING (no item can enter it from here on), totals its items, posts the SETTLEMENT transaction
   * through the posting engine, marks it CLOSED and writes SettlementBatchClosed to the outbox. A
   * batch already CLOSED, or no batch at all, is left as it is, so a restarted close does nothing
   * twice. The batch row is locked before any lock the posting engine takes.
   *
   * @return the closed batch, or empty when there was nothing to close
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public Optional<SettlementBatch> close(SettlementRun run) {
    Instant started = clock.instant();
    Optional<SettlementBatch> locked = batches.lockForClose(run.key());
    if (locked.isEmpty() || locked.get().status() == SettlementBatchStatus.CLOSED) {
      return locked;
    }
    SettlementBatch batch = locked.get();
    batches.markClosing(batch.id());
    ItemSums sums = batches.sums(batch.id());
    Optional<PostedSettlement> posted =
        postings.postSettlement(
            run.principal(),
            run.ledgerId(),
            run.receivableAccountId(),
            run.currency(),
            sums.grossMinor(),
            sums.feeMinor(),
            "Settlement %s %s %s"
                .formatted(run.integrationCode(), run.currency().value(), run.settlementDate()),
            "settlement:" + batch.id());
    Instant closedAt =
        posted
            .map(PostedSettlement::effectiveAt)
            .orElseGet(() -> clock.instant().truncatedTo(ChronoUnit.MICROS));
    batches.markClosed(
        batch.id(), sums, posted.map(PostedSettlement::transactionId), run.principal(), closedAt);
    SettlementBatch closed = batches.find(batch.id()).orElseThrow();
    events.batchClosed(closed, sums.lateCount());
    observer.beforeCloseCommit(closed);
    metrics.batchClosed(
        run.integrationCode(), run.currency().value(), Duration.between(started, clock.instant()));
    log.info(
        "Closed settlement batch {} ({} {} {}): {} items, gross {}, fee {}, transaction {}",
        closed.id(),
        run.integrationCode(),
        run.currency().value(),
        run.settlementDate(),
        sums.itemCount(),
        sums.grossMinor(),
        sums.feeMinor(),
        closed.settlementTransactionId().map(TransactionId::toString).orElse("none"));
    return Optional.of(closed);
  }
}
