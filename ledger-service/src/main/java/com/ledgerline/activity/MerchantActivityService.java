package com.ledgerline.activity;

import com.ledgerline.consumer.ConsumerStatus;
import com.ledgerline.outbox.AggregateType;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.outbox.OutboxReader;
import com.ledgerline.payments.application.PaymentConsistencyReader;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.PaymentSnapshot;
import java.time.Clock;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Optional;
import java.util.UUID;
import java.util.function.Function;
import java.util.stream.Collectors;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Reads the merchant activity projection. The projection is built from Kafka and is eventually
 * consistent with PostgreSQL: pages report how many published payment events the active version has
 * not applied yet.
 */
@Service
public class MerchantActivityService {

  public static final int MAX_PAGE = 200;

  private final MerchantActivityRepository repository;
  private final OutboxReader outbox;
  private final ConsumerStatus consumers;
  private final PaymentConsistencyReader payments;
  private final ObjectProvider<MerchantActivityProjection> projection;
  private final TransactionTemplate snapshot;
  private final Clock clock;

  MerchantActivityService(
      MerchantActivityRepository repository,
      OutboxReader outbox,
      ConsumerStatus consumers,
      PaymentConsistencyReader payments,
      ObjectProvider<MerchantActivityProjection> projection,
      PlatformTransactionManager transactionManager,
      Clock clock) {
    this.repository = repository;
    this.outbox = outbox;
    this.consumers = consumers;
    this.payments = payments;
    this.projection = projection;
    this.clock = clock;
    this.snapshot = new TransactionTemplate(transactionManager);
    snapshot.setReadOnly(true);
    snapshot.setIsolationLevel(TransactionDefinition.ISOLATION_REPEATABLE_READ);
  }

  @Transactional(readOnly = true)
  public ActivityPage page(UUID merchantId, Optional<ActivityCursor> after, int limit) {
    if (limit < 1 || limit > MAX_PAGE) {
      throw new IllegalArgumentException("limit must be between 1 and " + MAX_PAGE);
    }
    MerchantActivityRepository.State state = repository.state();
    List<ActivityItem> rows = repository.page(merchantId, after, limit + 1);
    Optional<ActivityCursor> next = Optional.empty();
    if (rows.size() > limit) {
      rows = rows.subList(0, limit);
      ActivityItem last = rows.get(limit - 1);
      next =
          Optional.of(
              new ActivityCursor(last.occurredAt(), last.paymentId(), last.aggregateVersion()));
    }
    return new ActivityPage(List.copyOf(rows), next, state.activeVersion(), lag(state));
  }

  @Transactional(readOnly = true)
  public ProjectionStatus status() {
    MerchantActivityRepository.State state = repository.state();
    return new ProjectionStatus(
        MerchantActivityRepository.PROJECTION,
        state.activeVersion(),
        state.buildingVersion(),
        lag(state),
        consumers.parkedCount(MerchantActivityHandler.consumerName(state.activeVersion())),
        projection.getIfAvailable() != null);
  }

  /**
   * Starts a rebuild of the projection.
   *
   * @throws ProjectionException if consumers are disabled here or a rebuild is running
   */
  public UUID startRebuild(UUID principal) {
    MerchantActivityProjection running = projection.getIfAvailable();
    if (running == null) {
      throw new ProjectionException(
          "EVENT_CONSUMERS_DISABLED", "event consumers are disabled on this instance");
    }
    return running.startRebuild(principal);
  }

  @Transactional(readOnly = true)
  public Optional<Rebuild> rebuild(UUID id) {
    return repository
        .rebuild(id)
        .map(r -> new Rebuild(r.id(), r.version(), r.status(), r.startedAt(), r.finishedAt()));
  }

  /** A rebuild of the projection into a new version. */
  public record Rebuild(
      UUID id,
      int projectionVersion,
      String status,
      java.time.Instant startedAt,
      Optional<java.time.Instant> finishedAt) {}

  /**
   * Compares the active version with the payments in PostgreSQL, all read from one snapshot so that
   * payments, their outbox versions and the projection agree with each other.
   */
  public ProjectionHealth health(Optional<UUID> merchantId) {
    return Objects.requireNonNull(snapshot.execute(tx -> compare(merchantId)));
  }

  private ProjectionHealth compare(Optional<UUID> merchantId) {
    MerchantActivityRepository.State state = repository.state();
    List<PaymentSnapshot> truth = payments.snapshots(merchantId.map(MerchantId::of));
    Map<UUID, Long> published =
        outbox.latestVersions(
            AggregateType.PAYMENT, truth.stream().map(PaymentSnapshot::paymentId).toList());
    Map<UUID, MerchantActivityRepository.Latest> projected =
        repository.latestPerPayment(merchantId).stream()
            .collect(
                Collectors.toMap(
                    MerchantActivityRepository.Latest::paymentId, Function.identity()));
    int consistent = 0;
    int lagging = 0;
    int unpublished = 0;
    List<ProjectionHealth.Mismatch> mismatches = new ArrayList<>();
    for (PaymentSnapshot p : truth) {
      Long latest = published.get(p.paymentId());
      MerchantActivityRepository.Latest row = projected.get(p.paymentId());
      if (latest == null) {
        unpublished++;
        continue;
      }
      if (row == null || row.version() < latest) {
        lagging++;
        continue;
      }
      int before = mismatches.size();
      compare(mismatches, p.paymentId(), "version", latest, row.version());
      compare(mismatches, p.paymentId(), "status", p.status().name(), row.status());
      compare(
          mismatches,
          p.paymentId(),
          "capturedAmountMinor",
          p.capturedAmountMinor().orElse(null),
          row.captured());
      compare(mismatches, p.paymentId(), "feeMinor", p.feeMinor().orElse(null), row.fee());
      compare(mismatches, p.paymentId(), "refundedMinor", p.refundedMinor(), row.refunded());
      if (mismatches.size() == before) {
        consistent++;
      }
    }
    return new ProjectionHealth(
        clock.instant(),
        state.activeVersion(),
        truth.size(),
        consistent,
        lagging,
        unpublished,
        List.copyOf(mismatches));
  }

  private static void compare(
      List<ProjectionHealth.Mismatch> out,
      UUID payment,
      String field,
      Object expected,
      Object actual) {
    if (!Objects.equals(expected, actual)) {
      out.add(
          new ProjectionHealth.Mismatch(
              payment, field, String.valueOf(expected), String.valueOf(actual)));
    }
  }

  private long lag(MerchantActivityRepository.State state) {
    long published = outbox.publishedCount(EventTopics.PAYMENTS);
    long consumed =
        consumers.consumedCount(MerchantActivityHandler.consumerName(state.activeVersion()));
    return Math.max(0, published - consumed);
  }
}
