package com.ledgerline.webhooks.application;

import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.webhooks.application.WebhookPayloads.PublicEvent;
import com.ledgerline.webhooks.domain.AddressPolicy;
import com.ledgerline.webhooks.domain.DeliveryAttempt;
import com.ledgerline.webhooks.domain.DeliveryCursor;
import com.ledgerline.webhooks.domain.DeliveryStatus;
import com.ledgerline.webhooks.domain.DisabledReason;
import com.ledgerline.webhooks.domain.EndpointStatus;
import com.ledgerline.webhooks.domain.WebhookDelivery;
import com.ledgerline.webhooks.domain.WebhookEndpoint;
import com.ledgerline.webhooks.domain.WebhookErrorCode;
import com.ledgerline.webhooks.domain.WebhookEventType;
import com.ledgerline.webhooks.domain.WebhookException;
import com.ledgerline.webhooks.domain.WebhookSecret;
import com.ledgerline.webhooks.domain.WebhookUrl;
import com.ledgerline.webhooks.domain.WebhookUrl.RejectedUrlException;
import com.ledgerline.webhooks.persistence.WebhookDeliveryRepository;
import com.ledgerline.webhooks.persistence.WebhookEndpointRepository;
import com.ledgerline.webhooks.persistence.WebhookIdempotencyRepository;
import com.ledgerline.webhooks.persistence.WebhookIdempotencyRepository.StoredKey;
import com.ledgerline.webhooks.persistence.WebhookSecretRepository;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.security.MessageDigest;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import java.util.function.Function;
import java.util.function.Supplier;
import org.springframework.dao.PessimisticLockingFailureException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Administration of merchant webhook endpoints: registration, changes, secret rotation, test pings,
 * redelivery, and the delivery history.
 *
 * <p>Creating an endpoint, rotating its secret and redelivering are idempotent: the key is claimed
 * in the operation's transaction and completed with the response before it commits. The stored
 * response never contains a signing secret; the plaintext is part of the first response only, and a
 * replay returns the stored response without it.
 */
@Service
public class WebhookAdminService {

  public static final String CREATE_ENDPOINT = "CREATE_ENDPOINT";
  public static final String ROTATE_SECRET = "ROTATE_SECRET";
  public static final String REDELIVER = "REDELIVER";

  /** A response as stored for replays: status, Location, the resource and the body. */
  public record Rendered(int status, String location, UUID resourceId, String body) {}

  /** The outcome of an idempotent operation: a new result, or the stored response of a replay. */
  public record Submission<T>(boolean replayed, Rendered response, Optional<T> result) {}

  /** A new endpoint with its first signing secret, in plaintext this once. */
  public record NewEndpoint(
      WebhookEndpoint endpoint, WebhookSecret secret, String plaintextSecret) {}

  /** A rotation: the endpoint, its new secret in plaintext this once, and the retiring secrets. */
  public record Rotation(
      WebhookEndpoint endpoint,
      WebhookSecret secret,
      String plaintextSecret,
      List<WebhookSecret> secrets) {}

  /** A requested endpoint change; empty fields stay as they are. */
  public record EndpointChange(
      Optional<String> url,
      Optional<List<String>> enabledEvents,
      Optional<EndpointStatus> status) {}

  private final WebhookSettings settings;
  private final TransactionTemplate transactions;
  private final PaymentAdminService merchants;
  private final WebhookEndpointRepository endpoints;
  private final WebhookSecretRepository secrets;
  private final WebhookDeliveryRepository deliveries;
  private final WebhookIdempotencyRepository idempotency;
  private final SecretCipher cipher;
  private final HostResolver resolver;
  private final WebhookPayloads payloads;
  private final WebhookMetrics metrics;
  private final Set<String> allowlist;

  WebhookAdminService(
      WebhookSettings settings,
      PlatformTransactionManager transactionManager,
      PaymentAdminService merchants,
      WebhookEndpointRepository endpoints,
      WebhookSecretRepository secrets,
      WebhookDeliveryRepository deliveries,
      WebhookIdempotencyRepository idempotency,
      SecretCipher cipher,
      HostResolver resolver,
      WebhookPayloads payloads,
      WebhookMetrics metrics) {
    this.settings = settings;
    this.transactions = new TransactionTemplate(transactionManager);
    this.merchants = merchants;
    this.endpoints = endpoints;
    this.secrets = secrets;
    this.deliveries = deliveries;
    this.idempotency = idempotency;
    this.cipher = cipher;
    this.resolver = resolver;
    this.payloads = payloads;
    this.metrics = metrics;
    this.allowlist = settings.allowlistedHosts();
  }

  /** The ledger of a merchant, for access checks. */
  public Optional<UUID> merchantLedger(UUID merchantId) {
    return merchants.merchant(MerchantId.of(merchantId)).map(m -> m.ledgerId().value());
  }

  public Submission<NewEndpoint> createEndpoint(
      UUID principal,
      String key,
      byte[] fingerprint,
      UUID merchantId,
      String url,
      List<String> enabledEvents,
      Function<NewEndpoint, Rendered> render) {
    WebhookUrl checked = validateUrl(url);
    List<WebhookEventType> events = eventTypes(enabledEvents);
    if (!cipher.configured()) {
      throw new WebhookException(
          WebhookErrorCode.WEBHOOK_ENCRYPTION_NOT_CONFIGURED,
          "webhook secret encryption is not configured");
    }
    return idempotent(
        principal,
        key,
        CREATE_ENDPOINT,
        fingerprint,
        () -> {
          Merchant merchant =
              merchants
                  .merchant(MerchantId.of(merchantId))
                  .orElseThrow(() ->
                      new WebhookException(
                          WebhookErrorCode.MERCHANT_NOT_FOUND, "merchant not found"));
          WebhookEndpoint endpoint =
              endpoints.insert(
                  UUID.randomUUID(),
                  merchant.ledgerId().value(),
                  merchantId,
                  checked.uri().toString(),
                  events,
                  principal);
          String plaintext = SecretGenerator.generate();
          WebhookSecret secret = storeSecret(endpoint.id(), plaintext, principal);
          return new NewEndpoint(endpoint, secret, plaintext);
        },
        render);
  }

  public Submission<Rotation> rotateSecret(
      UUID principal,
      String key,
      byte[] fingerprint,
      UUID endpointId,
      Function<Rotation, Rendered> render) {
    return idempotent(
        principal,
        key,
        ROTATE_SECRET,
        fingerprint,
        () -> {
          WebhookEndpoint endpoint = endpoints.lock(endpointId).orElseThrow(this::endpointNotFound);
          secrets.retireActive(endpointId, settings.rotationOverlap());
          String plaintext = SecretGenerator.generate();
          WebhookSecret secret = storeSecret(endpointId, plaintext, principal);
          return new Rotation(endpoint, secret, plaintext, secrets.forEndpoint(endpointId));
        },
        render);
  }

  public Submission<WebhookDelivery> redeliver(
      UUID principal,
      String key,
      byte[] fingerprint,
      UUID deliveryId,
      Function<WebhookDelivery, Rendered> render) {
    return idempotent(
        principal,
        key,
        REDELIVER,
        fingerprint,
        () -> {
          WebhookDelivery found = deliveries.find(deliveryId).orElseThrow(this::deliveryNotFound);
          WebhookEndpoint endpoint =
              endpoints.share(found.endpointId()).orElseThrow(this::endpointNotFound);
          requireEnabled(endpoint);
          WebhookDelivery delivery = deliveries.lock(deliveryId).orElseThrow();
          if (!deliveries.redeliver(delivery.id(), settings.retrySchedule().maxAttempts())) {
            throw new WebhookException(
                WebhookErrorCode.WEBHOOK_DELIVERY_NOT_REDELIVERABLE,
                "only a failed or canceled delivery can be redelivered; this one is "
                    + delivery.status());
          }
          return deliveries.find(deliveryId).orElseThrow();
        },
        render);
  }

  /** Queues a {@code webhook.ping} delivery to an enabled endpoint. */
  public WebhookDelivery sendTest(UUID endpointId) {
    return transactions.execute(tx -> {
      WebhookEndpoint endpoint = endpoints.share(endpointId).orElseThrow(this::endpointNotFound);
      requireEnabled(endpoint);
      UUID eventId = UUID.randomUUID();
      PublicEvent ping =
          payloads.ping(
              eventId, endpoint.id(), endpoint.merchantId(), endpoint.ledgerId(), Instant.now());
      UUID deliveryId = UUID.randomUUID();
      deliveries.insertIfAbsent(
          deliveryId,
          endpoint.id(),
          eventId,
          ping.type(),
          ping.body(),
          settings.retrySchedule().maxAttempts());
      metrics.created(ping.type());
      return deliveries.find(deliveryId).orElseThrow();
    });
  }

  public WebhookEndpoint updateEndpoint(UUID principal, UUID endpointId, EndpointChange change) {
    Optional<WebhookUrl> url = change.url().map(this::validateUrl);
    Optional<List<WebhookEventType>> events = change.enabledEvents().map(this::eventTypes);
    return transactions.execute(tx -> {
      WebhookEndpoint endpoint = endpoints.lock(endpointId).orElseThrow(this::endpointNotFound);
      EndpointStatus status = change.status().orElse(endpoint.status());
      Optional<DisabledReason> reason = endpoint.disabledReason();
      if (status == EndpointStatus.ENABLED) {
        reason = Optional.empty();
      } else if (endpoint.status() == EndpointStatus.ENABLED) {
        reason = Optional.of(DisabledReason.MANUAL);
      }
      WebhookEndpoint updated =
          endpoints.update(
              endpointId,
              url.map(u -> u.uri().toString()).orElse(endpoint.url()),
              events.orElse(endpoint.enabledEvents()),
              status,
              reason,
              principal);
      if (endpoint.status() == EndpointStatus.ENABLED && status == EndpointStatus.DISABLED) {
        deliveries.cancelPending(endpointId);
        metrics.disabled(DisabledReason.MANUAL);
      }
      return updated;
    });
  }

  public Optional<WebhookEndpoint> endpoint(UUID endpointId) {
    return endpoints.find(endpointId);
  }

  public List<WebhookEndpoint> endpoints(UUID merchantId) {
    return endpoints.forMerchant(merchantId);
  }

  /** The endpoint's secrets as metadata; ciphertexts are never returned to callers. */
  public List<WebhookSecret> secrets(UUID endpointId) {
    return secrets.forEndpoint(endpointId);
  }

  public Optional<WebhookDelivery> delivery(UUID deliveryId) {
    return deliveries.find(deliveryId);
  }

  public List<DeliveryAttempt> attempts(UUID deliveryId) {
    return deliveries.attempts(deliveryId);
  }

  public List<WebhookDelivery> deliveries(
      UUID merchantId,
      Optional<DeliveryStatus> status,
      Optional<WebhookEventType> type,
      Optional<DeliveryCursor> after,
      int limit) {
    return deliveries.page(merchantId, status, type, after, limit);
  }

  /** The ledger an endpoint belongs to, for access checks. */
  public Optional<UUID> endpointLedger(UUID endpointId) {
    return endpoints.find(endpointId).map(WebhookEndpoint::ledgerId);
  }

  /** The ledger a delivery belongs to, for access checks. */
  public Optional<UUID> deliveryLedger(UUID deliveryId) {
    return deliveries.find(deliveryId).flatMap(d -> endpointLedger(d.endpointId()));
  }

  /**
   * Checks a URL at registration: its form, and that every address its host resolves to now may
   * receive webhooks. The check is repeated on every send, since DNS answers can change.
   */
  WebhookUrl validateUrl(String url) {
    WebhookUrl checked;
    try {
      checked = WebhookUrl.parse(url, allowlist);
    } catch (RejectedUrlException e) {
      metrics.ssrfRejected("registration", e.reason().name());
      throw new WebhookException(WebhookErrorCode.INVALID_WEBHOOK_URL, e.getMessage());
    }
    if (checked.allowlisted()) {
      return checked;
    }
    List<InetAddress> addresses;
    try {
      addresses = resolver.resolve(checked.host());
    } catch (UnknownHostException e) {
      metrics.ssrfRejected("registration", "unresolvable");
      throw new WebhookException(
          WebhookErrorCode.WEBHOOK_URL_NOT_ALLOWED, "the URL's host does not resolve");
    }
    Optional<AddressPolicy.Blocked> blocked = checked.check(addresses);
    if (addresses.isEmpty() || blocked.isPresent()) {
      String reason = blocked.map(Enum::name).orElse("unresolvable");
      metrics.ssrfRejected("registration", reason);
      throw new WebhookException(
          WebhookErrorCode.WEBHOOK_URL_NOT_ALLOWED,
          "the URL's host resolves to an address that cannot receive webhooks");
    }
    return checked;
  }

  private List<WebhookEventType> eventTypes(List<String> names) {
    if (names == null || names.isEmpty()) {
      throw invalidEvents("at least one event type is required");
    }
    Set<WebhookEventType> types = new LinkedHashSet<>();
    List<String> unknown = new ArrayList<>();
    for (String name : names) {
      Optional<WebhookEventType> type =
          Optional.ofNullable(name)
              .flatMap(WebhookEventType::fromWireName)
              .filter(WebhookEventType::subscribable);
      if (type.isEmpty()) {
        unknown.add(String.valueOf(name));
      } else if (!types.add(type.get())) {
        throw invalidEvents("event type " + name + " is listed twice");
      }
    }
    if (!unknown.isEmpty()) {
      throw invalidEvents("unknown or unsubscribable event types: " + String.join(", ", unknown));
    }
    return List.copyOf(types);
  }

  private static WebhookException invalidEvents(String message) {
    return new WebhookException(WebhookErrorCode.INVALID_WEBHOOK_EVENT_TYPES, message);
  }

  private WebhookSecret storeSecret(UUID endpointId, String plaintext, UUID principal) {
    UUID secretId = UUID.randomUUID();
    SecretCipher.Encrypted encrypted = cipher.encrypt(endpointId, secretId, plaintext);
    secrets.insert(
        secretId,
        endpointId,
        encrypted.keyId(),
        encrypted.nonce(),
        encrypted.ciphertext(),
        principal);
    return secrets.forEndpoint(endpointId).stream()
        .filter(s -> s.id().equals(secretId))
        .findFirst()
        .orElseThrow();
  }

  private static void requireEnabled(WebhookEndpoint endpoint) {
    if (endpoint.status() != EndpointStatus.ENABLED) {
      throw new WebhookException(
          WebhookErrorCode.WEBHOOK_ENDPOINT_DISABLED, "the webhook endpoint is disabled");
    }
  }

  private WebhookException endpointNotFound() {
    return new WebhookException(
        WebhookErrorCode.WEBHOOK_ENDPOINT_NOT_FOUND, "webhook endpoint not found");
  }

  private WebhookException deliveryNotFound() {
    return new WebhookException(
        WebhookErrorCode.WEBHOOK_DELIVERY_NOT_FOUND, "webhook delivery not found");
  }

  private <T> Submission<T> idempotent(
      UUID principal,
      String key,
      String operation,
      byte[] fingerprint,
      Supplier<T> action,
      Function<T, Rendered> render) {
    try {
      return transactions.execute(tx -> {
        idempotency.setLockTimeout(settings.idempotencyLockTimeout());
        if (!idempotency.claim(principal, key, operation, fingerprint)) {
          StoredKey stored =
              idempotency
                  .find(principal, key)
                  .orElseThrow(() -> new IllegalStateException("claimed key has no response"));
          if (!stored.operation().equals(operation)
              || !MessageDigest.isEqual(stored.fingerprint(), fingerprint)) {
            throw new WebhookException(
                WebhookErrorCode.IDEMPOTENCY_KEY_REUSED,
                "the Idempotency-Key was already used for a different request");
          }
          return new Submission<T>(
              true,
              new Rendered(stored.status(), stored.location(), null, stored.body()),
              Optional.empty());
        }
        T result = action.get();
        Rendered rendered = render.apply(result);
        idempotency.complete(
            principal,
            key,
            rendered.resourceId(),
            rendered.status(),
            rendered.body(),
            rendered.location());
        return new Submission<>(false, rendered, Optional.of(result));
      });
    } catch (PessimisticLockingFailureException e) {
      throw new WebhookException(
          WebhookErrorCode.IDEMPOTENCY_KEY_IN_USE,
          "another request with this Idempotency-Key is still in progress");
    }
  }
}
