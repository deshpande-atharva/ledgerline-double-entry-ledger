package com.ledgerline.webhooks.application;

import com.ledgerline.webhooks.domain.DeliveryOutcome;
import com.ledgerline.webhooks.domain.DeliveryStatus;
import com.ledgerline.webhooks.domain.DisabledReason;
import com.ledgerline.webhooks.domain.EndpointStatus;
import com.ledgerline.webhooks.domain.RetrySchedule;
import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.WebhookDelivery;
import com.ledgerline.webhooks.domain.WebhookEndpoint;
import com.ledgerline.webhooks.domain.WebhookSecret;
import com.ledgerline.webhooks.domain.WebhookSignature;
import com.ledgerline.webhooks.domain.WebhookUrl;
import com.ledgerline.webhooks.domain.WebhookUrl.RejectedUrlException;
import com.ledgerline.webhooks.persistence.WebhookDeliveryRepository;
import com.ledgerline.webhooks.persistence.WebhookDeliveryRepository.Claimed;
import com.ledgerline.webhooks.persistence.WebhookDeliveryRepository.Exhausted;
import com.ledgerline.webhooks.persistence.WebhookEndpointRepository;
import com.ledgerline.webhooks.persistence.WebhookSecretRepository;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.ThreadLocalRandom;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Component;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Sends webhook deliveries in two short transactions around each request, never holding a
 * transaction or a row lock while waiting on the network.
 *
 * <ol>
 *   <li>Claim: due deliveries are locked with {@code SKIP LOCKED}, moved to DELIVERING under a new
 *       lease, and an attempt row naming the signing secrets is written; then the transaction
 *       commits.
 *   <li>Send: the stored body is signed with every secret in use and posted, outside any
 *       transaction.
 *   <li>Record: the endpoint and delivery rows are locked, in that order, and the attempt is
 *       finished. Only if the delivery is still DELIVERING under this attempt's lease does its
 *       state change; otherwise the lease expired, another worker took the delivery over, and only
 *       the attempt is recorded.
 * </ol>
 *
 * <p>A worker that stops between sending and recording leaves the delivery DELIVERING; once the
 * lease expires it is claimed and sent again. Delivery is therefore at least once, and receivers
 * deduplicate by event id.
 */
@Component
public class WebhookDispatcher {

  private static final Logger log = LoggerFactory.getLogger(WebhookDispatcher.class);

  /** The system principal recorded on changes the service makes by itself. */
  static final UUID SYSTEM_PRINCIPAL = new UUID(0, 0);

  private static final int MAX_SIGNING_SECRETS = 8;

  private final WebhookSettings settings;
  private final TransactionTemplate transactions;
  private final WebhookDeliveryRepository deliveries;
  private final WebhookEndpointRepository endpoints;
  private final WebhookSecretRepository secrets;
  private final SecretCipher cipher;
  private final WebhookSender sender;
  private final WebhookMetrics metrics;
  private final ObjectProvider<DispatchObserver> observers;
  private final RetrySchedule schedule;
  private final Set<String> allowlist;

  WebhookDispatcher(
      WebhookSettings settings,
      PlatformTransactionManager transactionManager,
      WebhookDeliveryRepository deliveries,
      WebhookEndpointRepository endpoints,
      WebhookSecretRepository secrets,
      SecretCipher cipher,
      WebhookSender sender,
      WebhookMetrics metrics,
      ObjectProvider<DispatchObserver> observers) {
    this.settings = settings;
    this.transactions = new TransactionTemplate(transactionManager);
    this.deliveries = deliveries;
    this.endpoints = endpoints;
    this.secrets = secrets;
    this.cipher = cipher;
    this.sender = sender;
    this.metrics = metrics;
    this.observers = observers;
    this.schedule = settings.retrySchedule();
    this.allowlist = settings.allowlistedHosts();
  }

  /** A claimed delivery with what its attempt needs. */
  record Claim(
      WebhookDelivery delivery,
      WebhookEndpoint endpoint,
      List<WebhookSecret> signingSecrets,
      Optional<UUID> attemptId) {}

  /**
   * Claims one batch of due deliveries and attempts each concurrently, waiting for all of them.
   *
   * @return how many deliveries were claimed
   */
  public int dispatchBatch() {
    List<Claim> claims = transactions.execute(tx -> claim());
    if (claims == null || claims.isEmpty()) {
      return 0;
    }
    try (ExecutorService executor = Executors.newVirtualThreadPerTaskExecutor()) {
      for (Claim claim : claims) {
        executor.submit(() -> attemptQuietly(claim));
      }
    }
    return claims.size();
  }

  private List<Claim> claim() {
    for (Exhausted exhausted : deliveries.failExhausted(settings.dispatcher().batchSize())) {
      metrics.exhaustedUnrecorded();
      metrics.completed(exhausted.attemptCount());
      log.error(
          "Webhook delivery {} failed without another request: its last attempt was sent but never"
              + " recorded and its attempt cycle is used up; it needs review",
          exhausted.id());
    }
    List<Claim> claims = new ArrayList<>();
    for (Claimed claimed : deliveries.claim(settings.dispatcher().batchSize(), settings.lease())) {
      WebhookDelivery delivery = claimed.delivery();
      if (claimed.leaseExpired()) {
        metrics.leaseExpired();
      }
      WebhookEndpoint endpoint = endpoints.find(delivery.endpointId()).orElseThrow();
      List<WebhookSecret> signing = secrets.signing(endpoint.id());
      if (signing.size() > MAX_SIGNING_SECRETS) {
        signing = signing.subList(0, MAX_SIGNING_SECRETS);
      }
      Optional<UUID> attemptId = Optional.empty();
      if (!signing.isEmpty()) {
        UUID id = UUID.randomUUID();
        deliveries.insertAttempt(id, delivery, signing.stream().map(WebhookSecret::id).toList());
        attemptId = Optional.of(id);
      }
      claims.add(new Claim(delivery, endpoint, List.copyOf(signing), attemptId));
    }
    return claims;
  }

  private void attemptQuietly(Claim claim) {
    try {
      attempt(claim);
    } catch (RuntimeException e) {
      log.warn(
          "Webhook delivery {} attempt was not recorded; it is retried when its lease expires: {}",
          claim.delivery().id(),
          e.getClass().getSimpleName());
    }
  }

  void attempt(Claim claim) {
    DispatchObserver observer = observers.getIfAvailable(() -> DispatchObserver.NONE);
    SendResult result = send(claim, observer);
    observer.afterSend(claim.delivery(), result);
    transactions.executeWithoutResult(tx -> record(claim, result));
  }

  private SendResult send(Claim claim, DispatchObserver observer) {
    if (claim.attemptId().isEmpty()) {
      return SendResult.error("NO_SIGNING_SECRET", 0);
    }
    WebhookUrl url;
    try {
      url = WebhookUrl.parse(claim.endpoint().url(), allowlist);
    } catch (RejectedUrlException e) {
      metrics.ssrfRejected("send", e.reason().name());
      return SendResult.error("URL_REJECTED", 0);
    }
    List<byte[]> keys = new ArrayList<>();
    try {
      for (WebhookSecret secret : claim.signingSecrets()) {
        keys.add(cipher.decrypt(secret));
      }
    } catch (IllegalStateException e) {
      log.error(
          "Webhook delivery {} cannot be signed: a signing secret does not decrypt",
          claim.delivery().id());
      return SendResult.error("SECRET_UNAVAILABLE", 0);
    }
    WebhookDelivery delivery = claim.delivery();
    byte[] body = delivery.payload().getBytes(StandardCharsets.UTF_8);
    Map<String, String> headers = new LinkedHashMap<>();
    headers.put("Content-Type", "application/json");
    headers.put("User-Agent", "Ledgerline-Webhooks/1");
    headers.put(WebhookSignature.HEADER, WebhookSignature.header(Instant.now(), body, keys));
    headers.put("Ledgerline-Event-Id", delivery.eventId().toString());
    headers.put("Ledgerline-Delivery-Id", delivery.id().toString());
    headers.put("Ledgerline-Event-Type", delivery.eventType().wireName());
    observer.beforeSend(delivery);
    SendResult result = sender.post(url, body, headers);
    if (result.redirect()) {
      metrics.redirect();
      log.info(
          "Webhook delivery {} received a redirect ({}), which is not followed",
          delivery.id(),
          result.httpStatus().orElseThrow());
    }
    return result;
  }

  private void record(Claim claim, SendResult result) {
    WebhookEndpoint endpoint = endpoints.lock(claim.endpoint().id()).orElseThrow();
    WebhookDelivery delivery = deliveries.lock(claim.delivery().id()).orElseThrow();
    claim.attemptId().ifPresent(id -> deliveries.finishAttempt(id, result));
    if (delivery.status() != DeliveryStatus.DELIVERING
        || !delivery.leaseId().equals(claim.delivery().leaseId())) {
      metrics.leaseLost();
      return;
    }
    boolean enabled = endpoint.status() == EndpointStatus.ENABLED;
    DeliveryOutcome outcome =
        DeliveryOutcome.decide(
            result,
            delivery.cycleAttempts(),
            delivery.maxAttempts(),
            enabled,
            schedule,
            () -> ThreadLocalRandom.current().nextDouble());
    deliveries.complete(
        delivery.id(),
        outcome.status(),
        outcome.retryAfter(),
        result.httpStatus(),
        result.errorClass());
    metrics.attempt(delivery.eventType(), outcomeName(outcome.status()), result);
    if (outcome.status() != DeliveryStatus.PENDING) {
      metrics.completed(delivery.attemptCount());
    }
    if (outcome.disableEndpoint()) {
      disable(endpoint, DisabledReason.GONE);
    } else if (outcome.status() == DeliveryStatus.FAILED && enabled && failing(endpoint)) {
      disable(endpoint, DisabledReason.FAILING);
    }
  }

  private boolean failing(WebhookEndpoint endpoint) {
    List<DeliveryStatus> recent =
        deliveries.recentCompleted(endpoint.id(), settings.autoDisableAfter());
    return recent.size() == settings.autoDisableAfter()
        && recent.stream().allMatch(s -> s == DeliveryStatus.FAILED)
        && !deliveries.succeededWithin(endpoint.id(), settings.autoDisablePeriod());
  }

  private void disable(WebhookEndpoint endpoint, DisabledReason reason) {
    endpoints.update(
        endpoint.id(),
        endpoint.url(),
        endpoint.enabledEvents(),
        EndpointStatus.DISABLED,
        Optional.of(reason),
        SYSTEM_PRINCIPAL);
    int canceled = deliveries.cancelPending(endpoint.id());
    metrics.disabled(reason);
    log.warn(
        "Webhook endpoint {} disabled ({}); {} pending deliveries canceled",
        endpoint.id(),
        reason,
        canceled);
  }

  /** Retires secrets past their overlap and cancels abandoned deliveries of disabled endpoints. */
  public void maintain() {
    transactions.executeWithoutResult(tx -> {
      secrets.retireDue();
      deliveries.cancelAbandoned();
    });
    WebhookDeliveryRepository.Backlog backlog = deliveries.backlog();
    metrics.backlog(backlog.due(), backlog.oldestDueAge().orElse(java.time.Duration.ZERO));
  }

  private static String outcomeName(DeliveryStatus status) {
    return switch (status) {
      case SUCCEEDED -> "succeeded";
      case PENDING -> "retry";
      case FAILED -> "failed";
      case CANCELED -> "canceled";
      case DELIVERING -> throw new IllegalStateException("an attempt never ends in DELIVERING");
    };
  }
}
