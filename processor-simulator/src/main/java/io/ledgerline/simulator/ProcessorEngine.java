package io.ledgerline.simulator;

import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.Deque;
import java.util.EnumMap;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.Random;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicLong;
import org.springframework.stereotype.Component;
import tools.jackson.core.JacksonException;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * The simulated processor: authorizations, captures, cancels and refunds, each idempotent by its
 * Idempotency-Key, plus status inquiry by key. All state is in memory. A captured authorization can
 * be refunded several times up to its captured amount. An authorization can be captured only within
 * its validity window; a later capture is refused with 409 {@code authorization_expired}.
 *
 * <p>A cancel without an authorization reference is a fence of its own key: it voids an
 * authorization created under that key, if any, and tombstones the key so that an authorization
 * arriving later under it is rejected without effect. A fence is idempotent.
 *
 * <p>A fault mode is chosen per request: a scripted fault queued through the admin API comes first,
 * then (when scenario selection is enabled) a fault named by the card token, then the configured
 * failure rates. A repeated key is answered from the recorded result without processing again,
 * unless duplicate protection is off; scripted faults still apply to repeats.
 *
 * <p>Every processed request, whatever the fault mode does to its answer, is reported through a
 * signed callback when callbacks are configured.
 */
@Component
public class ProcessorEngine {

  private static final String SCENARIO_PREFIX = "tok_sim_";

  private record Recorded(Operation operation, String requestSignature, int status, String body) {}

  private static final class Authorization {
    final long amountMinor;
    final String currency;
    final String cardToken;
    final Instant expiresAt;
    String state = "AUTHORIZED";
    long capturedMinor;
    long refundedMinor;

    Authorization(long amountMinor, String currency, String cardToken, Instant expiresAt) {
      this.amountMinor = amountMinor;
      this.currency = currency;
      this.cardToken = cardToken;
      this.expiresAt = expiresAt;
    }
  }

  private final JsonMapper json;
  private final SimulatorProperties properties;
  private final CallbackSender callbacks;
  private final Map<String, Object> keyLocks = new ConcurrentHashMap<>();
  private final Map<String, Recorded> recorded = new ConcurrentHashMap<>();
  private final Map<String, Authorization> authorizations = new ConcurrentHashMap<>();
  private final Map<String, AtomicLong> receivedByKey = new ConcurrentHashMap<>();
  private final Map<String, AtomicLong> submittedByKey = new ConcurrentHashMap<>();
  private final Map<String, AtomicLong> processedByKey = new ConcurrentHashMap<>();
  private final Map<Operation, AtomicLong> applied = new EnumMap<>(Operation.class);
  private final Set<String> fenced = ConcurrentHashMap.newKeySet();
  private final List<SettledOperation> settled = new CopyOnWriteArrayList<>();
  private final Map<String, SettlementTermsConfig> settlementTerms = new ConcurrentHashMap<>();
  private final AtomicLong fences = new AtomicLong();
  private final AtomicLong voidedByFence = new AtomicLong();
  private final AtomicLong rejectedAsFenced = new AtomicLong();
  private final Map<Operation, AtomicLong> received = new EnumMap<>(Operation.class);
  private final Map<Operation, AtomicLong> processed = new EnumMap<>(Operation.class);
  private final AtomicLong replays = new AtomicLong();
  private final Map<Operation, Deque<FaultMode>> scripted = new EnumMap<>(Operation.class);
  private volatile SimulatorSettings settings = SimulatorSettings.DEFAULT;
  private volatile Duration authorizationValidity;
  private Random random;
  private long generation;

  ProcessorEngine(JsonMapper json, SimulatorProperties properties, CallbackSender callbacks) {
    this.json = json;
    this.properties = properties;
    this.callbacks = callbacks;
    reset();
  }

  /** Clears all recorded operations, counters, scripted faults and settings. */
  public synchronized void reset() {
    recorded.clear();
    authorizations.clear();
    receivedByKey.clear();
    submittedByKey.clear();
    processedByKey.clear();
    fenced.clear();
    settled.clear();
    settlementTerms.clear();
    fences.set(0);
    voidedByFence.set(0);
    rejectedAsFenced.set(0);
    replays.set(0);
    for (Operation op : Operation.values()) {
      received.put(op, new AtomicLong());
      processed.put(op, new AtomicLong());
      applied.put(op, new AtomicLong());
      scripted.put(op, new ArrayDeque<>());
    }
    settings = SimulatorSettings.DEFAULT;
    authorizationValidity = properties.authorizationValidity();
    random = new Random(properties.seed());
    generation++;
    callbacks.reset();
  }

  public SimulatorSettings settings() {
    return settings;
  }

  public void configure(SimulatorSettings newSettings) {
    settings = newSettings;
  }

  public Duration authorizationValidity() {
    return authorizationValidity;
  }

  /** Sets the validity of authorizations created from now on, until the next reset. */
  public void authorizationValidity(Duration validity) {
    if (validity.isNegative() || validity.isZero()) {
      throw new IllegalArgumentException("authorization validity must be positive");
    }
    authorizationValidity = validity;
  }

  /** Applies {@code mode} to the next {@code count} requests of {@code operation}. */
  public synchronized void script(Operation operation, FaultMode mode, int count) {
    for (int i = 0; i < count; i++) {
      scripted.get(operation).addLast(mode);
    }
  }

  public long received(Operation operation) {
    return received.get(operation).get();
  }

  public long processed(Operation operation) {
    return processed.get(operation).get();
  }

  /**
   * How many operations of this kind changed processor state: authorizations created, captures,
   * cancels and refunds applied to an authorization. Rejections, declines and replays are not
   * counted.
   */
  public long applied(Operation operation) {
    return applied.get(operation).get();
  }

  public long replays() {
    return replays.get();
  }

  /** How many requests (of any operation, inquiries included) carried this idempotency key. */
  public long receivedWithKey(String key) {
    AtomicLong count = receivedByKey.get(key);
    return count == null ? 0 : count.get();
  }

  /** How many submitted requests (not inquiries) carried this key. */
  public long submittedWithKey(String key) {
    return count(submittedByKey, key);
  }

  /**
   * How many requests with this key reached processing rather than being answered from the record
   * or failing before processing. Above one only when duplicate protection is off and the key was
   * sent again.
   */
  public long processedWithKey(String key) {
    return count(processedByKey, key);
  }

  private static long count(Map<String, AtomicLong> counts, String key) {
    AtomicLong count = counts.get(key);
    return count == null ? 0 : count.get();
  }

  /** Whether a fence tombstoned this key. */
  public boolean isFenced(String key) {
    return fenced.contains(key);
  }

  /** Fences processed (repeats included). */
  public long fences() {
    return fences.get();
  }

  /** Authorizations voided because a fence arrived under their key after they were created. */
  public long voidedByFence() {
    return voidedByFence.get();
  }

  /** Authorizations rejected without effect because their key was fenced first. */
  public long rejectedAsFenced() {
    return rejectedAsFenced.get();
  }

  /** Authorizations currently in the AUTHORIZED state. */
  public long openAuthorizations() {
    return authorizations.values().stream().filter(a -> "AUTHORIZED".equals(a.state)).count();
  }

  public boolean hasRecord(String key) {
    return recorded.containsKey(key);
  }

  /** Handles an authorization, capture, cancel or refund request. */
  public Reply submit(Operation operation, String idempotencyKey, String body) {
    received.get(operation).incrementAndGet();
    if (idempotencyKey == null || idempotencyKey.isBlank()) {
      return error(400, "idempotency_key_required");
    }
    receivedByKey.computeIfAbsent(idempotencyKey, k -> new AtomicLong()).incrementAndGet();
    submittedByKey.computeIfAbsent(idempotencyKey, k -> new AtomicLong()).incrementAndGet();
    JsonNode request;
    try {
      request = json.readTree(body == null ? "" : body);
    } catch (JacksonException e) {
      return error(400, "malformed_request");
    }
    if (request == null || !request.isObject()) {
      return error(400, "malformed_request");
    }
    if (nextScriptedIs(operation, FaultMode.LATE_ARRIVAL)) {
      sleep(properties.lateArrivalDelay());
    }
    if (operation == Operation.CANCEL && !request.has("authorizationReference")) {
      return fence(idempotencyKey);
    }
    String signature = operation + ":" + canonical(request);
    synchronized (keyLocks.computeIfAbsent(idempotencyKey, k -> new Object())) {
      if (operation == Operation.AUTHORIZE && fenced.contains(idempotencyKey)) {
        rejectedAsFenced.incrementAndGet();
        return error(422, "authorization_fenced");
      }
      Recorded existing = recorded.get(idempotencyKey);
      if (existing != null && settings.duplicateProtection()) {
        if (existing.operation() != operation || !existing.requestSignature().equals(signature)) {
          return error(422, "idempotency_key_reused");
        }
        replays.incrementAndGet();
        FaultMode mode = nextScripted(operation).orElse(FaultMode.NONE);
        if (mode == FaultMode.ERROR_BEFORE) {
          return error(500, "internal_error");
        }
        return deliver(Reply.of(existing.status(), existing.body()), mode);
      }
      FaultMode mode = chooseMode(operation, request);
      pause();
      if (!mode.processes()) {
        return error(500, "internal_error");
      }
      processedByKey.computeIfAbsent(idempotencyKey, k -> new AtomicLong()).incrementAndGet();
      Reply result =
          mode == FaultMode.REJECT ? error(422, "rejected") : process(operation, request, mode);
      recorded.put(
          idempotencyKey, new Recorded(operation, signature, result.status(), result.body()));
      recordSettled(operation, idempotencyKey, request, result);
      processed.get(operation).incrementAndGet();
      callbacks.processed(operation, idempotencyKey, result);
      return deliver(result, mode);
    }
  }

  private Reply fence(String key) {
    synchronized (keyLocks.computeIfAbsent(key, k -> new Object())) {
      FaultMode mode = nextScripted(Operation.CANCEL).orElse(FaultMode.NONE);
      pause();
      if (!mode.processes()) {
        return error(500, "internal_error");
      }
      processedByKey.computeIfAbsent(key, k -> new AtomicLong()).incrementAndGet();
      fenced.add(key);
      fences.incrementAndGet();
      boolean voided = false;
      Recorded authorization = recorded.get(key);
      if (authorization != null && authorization.operation() == Operation.AUTHORIZE) {
        Authorization created =
            authorizations.get(json.readTree(authorization.body()).path("reference").asString(""));
        if (created != null) {
          synchronized (created) {
            if ("AUTHORIZED".equals(created.state)) {
              created.state = "VOIDED";
              voided = true;
              voidedByFence.incrementAndGet();
            }
          }
        }
      }
      ObjectNode body = json.createObjectNode();
      body.put("status", "CANCELED");
      body.put("fenced", true);
      body.put("voided", voided);
      return deliver(Reply.of(200, json.writeValueAsString(body)), mode);
    }
  }

  private void recordSettled(
      Operation operation, String idempotencyKey, JsonNode request, Reply result) {
    if ((operation != Operation.CAPTURE && operation != Operation.REFUND)
        || result.status() != 200) {
      return;
    }
    JsonNode body = json.readTree(result.body());
    settled.add(
        new SettledOperation(
            operation,
            idempotencyKey,
            request.path("authorizationReference").asString(""),
            body.path("reference").asString(""),
            body.path("amountMinor").asLong(),
            body.path("currency").asString(""),
            Instant.now().truncatedTo(ChronoUnit.MICROS)));
  }

  /**
   * Every authorization created since the last reset with the idempotency key it was created under
   * and its current state, ordered by key.
   */
  public List<AuthorizationState> authorizations() {
    List<AuthorizationState> states = new ArrayList<>();
    recorded.forEach((key, r) -> {
      if (r.operation() != Operation.AUTHORIZE || r.status() != 200) {
        return;
      }
      String reference = json.readTree(r.body()).path("reference").asString("");
      Authorization a = authorizations.get(reference);
      if (a == null) {
        return;
      }
      synchronized (a) {
        states.add(
            new AuthorizationState(
                key,
                reference,
                a.state,
                a.amountMinor,
                a.capturedMinor,
                a.refundedMinor,
                a.currency));
      }
    });
    states.sort(Comparator.comparing(AuthorizationState::idempotencyKey));
    return states;
  }

  /** Captures and refunds applied since the last reset, in the order they were applied. */
  public List<SettledOperation> settledOperations() {
    return List.copyOf(settled);
  }

  /** Sets the settlement terms and fee schedule of one currency, until the next reset. */
  public void configureSettlement(SettlementTermsConfig terms) {
    settlementTerms.put(terms.currency(), terms);
  }

  public Optional<SettlementTermsConfig> settlementTerms(String currency) {
    return Optional.ofNullable(settlementTerms.get(currency));
  }

  /** Answers a status inquiry: the recorded result of the operation sent with this key. */
  public Reply inquire(String idempotencyKey) {
    received.get(Operation.INQUIRY).incrementAndGet();
    receivedByKey.computeIfAbsent(idempotencyKey, k -> new AtomicLong()).incrementAndGet();
    FaultMode mode = nextScripted(Operation.INQUIRY).orElse(FaultMode.NONE);
    pause();
    if (mode == FaultMode.ERROR_BEFORE || mode == FaultMode.ERROR_AFTER) {
      return error(500, "internal_error");
    }
    Recorded found = recorded.get(idempotencyKey);
    if (found == null) {
      return deliver(error(404, "operation_not_found"), mode);
    }
    ObjectNode answer = json.createObjectNode();
    answer.put("idempotencyKey", idempotencyKey);
    answer.put("operation", found.operation().name());
    answer.put("httpStatus", found.status());
    answer.set("response", json.readTree(found.body()));
    return deliver(Reply.of(200, json.writeValueAsString(answer)), mode);
  }

  private Reply deliver(Reply result, FaultMode mode) {
    return switch (mode) {
      case ERROR_AFTER -> error(500, "internal_error");
      case TIMEOUT_AFTER -> result.delayed(properties.timeoutAfterDelay());
      case DROP_AFTER -> Reply.dropped();
      case MALFORMED_AFTER -> Reply.of(200, "{\"status\": \"AUTHOR");
      default -> result;
    };
  }

  private Reply process(Operation operation, JsonNode request, FaultMode mode) {
    return switch (operation) {
      case AUTHORIZE -> authorize(request, mode);
      case CAPTURE -> capture(request);
      case CANCEL -> cancel(request);
      case REFUND -> refund(request);
      case INQUIRY -> throw new IllegalArgumentException("inquiries are not submitted");
    };
  }

  private Reply authorize(JsonNode request, FaultMode mode) {
    long amount = request.path("amountMinor").asLong(0);
    String currency = request.path("currency").asString("");
    String token = request.path("cardToken").asString("");
    if (amount <= 0 || !currency.matches("[A-Z]{3}") || token.isBlank()) {
      return error(400, "invalid_authorization_request");
    }
    String reference = reference("auth");
    ObjectNode body = json.createObjectNode();
    body.put("reference", reference);
    if (mode == FaultMode.DECLINE || mode == FaultMode.INSUFFICIENT_FUNDS) {
      body.put("status", "DECLINED");
      body.put("declineCode", mode == FaultMode.DECLINE ? "do_not_honor" : "insufficient_funds");
      return Reply.of(200, json.writeValueAsString(body));
    }
    authorizations.put(
        reference,
        new Authorization(amount, currency, token, Instant.now().plus(authorizationValidity)));
    applied.get(Operation.AUTHORIZE).incrementAndGet();
    body.put("status", "AUTHORIZED");
    body.put("amountMinor", amount);
    body.put("currency", currency);
    return Reply.of(200, json.writeValueAsString(body));
  }

  private Reply capture(JsonNode request) {
    Authorization authorization =
        authorizations.get(request.path("authorizationReference").asString(""));
    long amount = request.path("amountMinor").asLong(0);
    if (authorization == null) {
      return error(404, "authorization_not_found");
    }
    synchronized (authorization) {
      if (!"AUTHORIZED".equals(authorization.state)) {
        return error(409, "authorization_not_capturable");
      }
      if (!Instant.now().isBefore(authorization.expiresAt)) {
        return error(409, "authorization_expired");
      }
      if (amount <= 0 || amount > authorization.amountMinor) {
        return error(422, "amount_exceeds_authorization");
      }
      authorization.state = "CAPTURED";
      authorization.capturedMinor = amount;
    }
    applied.get(Operation.CAPTURE).incrementAndGet();
    ObjectNode body = json.createObjectNode();
    body.put("reference", reference("cap"));
    body.put("status", "CAPTURED");
    body.put("amountMinor", amount);
    body.put("currency", authorization.currency);
    return Reply.of(200, json.writeValueAsString(body));
  }

  private Reply refund(JsonNode request) {
    Authorization authorization =
        authorizations.get(request.path("authorizationReference").asString(""));
    long amount = request.path("amountMinor").asLong(0);
    if (authorization == null) {
      return error(404, "authorization_not_found");
    }
    synchronized (authorization) {
      if (!"CAPTURED".equals(authorization.state)) {
        return error(409, "authorization_not_refundable");
      }
      if (amount <= 0 || amount > authorization.capturedMinor - authorization.refundedMinor) {
        return error(422, "amount_exceeds_refundable");
      }
      authorization.refundedMinor += amount;
    }
    applied.get(Operation.REFUND).incrementAndGet();
    ObjectNode body = json.createObjectNode();
    body.put("reference", reference("ref"));
    body.put("status", "REFUNDED");
    body.put("amountMinor", amount);
    body.put("currency", authorization.currency);
    return Reply.of(200, json.writeValueAsString(body));
  }

  /** The total refunded from the authorization with this reference, or 0 if there is none. */
  public long refundedFrom(String authorizationReference) {
    Authorization a = authorizations.get(authorizationReference);
    if (a == null) {
      return 0;
    }
    synchronized (a) {
      return a.refundedMinor;
    }
  }

  private Reply cancel(JsonNode request) {
    Authorization authorization =
        authorizations.get(request.path("authorizationReference").asString(""));
    if (authorization == null) {
      return error(404, "authorization_not_found");
    }
    synchronized (authorization) {
      if (!"AUTHORIZED".equals(authorization.state)) {
        return error(409, "authorization_not_cancelable");
      }
      authorization.state = "CANCELED";
    }
    applied.get(Operation.CANCEL).incrementAndGet();
    ObjectNode body = json.createObjectNode();
    body.put("reference", reference("can"));
    body.put("status", "CANCELED");
    return Reply.of(200, json.writeValueAsString(body));
  }

  private FaultMode chooseMode(Operation operation, JsonNode request) {
    Optional<FaultMode> queued = nextScripted(operation);
    if (queued.isPresent()) {
      return queued.get();
    }
    if (properties.scenarioSelection()) {
      Optional<FaultMode> fromToken = scenario(operation, request);
      if (fromToken.isPresent()) {
        return fromToken.get();
      }
    }
    SimulatorSettings s = settings;
    double draw = draw();
    double[] rates = {
      operation == Operation.AUTHORIZE ? s.declineRate() : 0,
      operation == Operation.AUTHORIZE ? s.insufficientFundsRate() : 0,
      s.errorBeforeRate(),
      s.errorAfterRate(),
      s.timeoutAfterRate(),
      s.dropAfterRate()
    };
    FaultMode[] modes = {
      FaultMode.DECLINE,
      FaultMode.INSUFFICIENT_FUNDS,
      FaultMode.ERROR_BEFORE,
      FaultMode.ERROR_AFTER,
      FaultMode.TIMEOUT_AFTER,
      FaultMode.DROP_AFTER
    };
    double cumulative = 0;
    for (int i = 0; i < rates.length; i++) {
      cumulative += rates[i];
      if (draw < cumulative) {
        return modes[i];
      }
    }
    return FaultMode.NONE;
  }

  /**
   * A fault named by a card token {@code tok_sim_<operation>_<mode>}, for example {@code
   * tok_sim_capture_timeout_after}. Captures and cancels use the token of their authorization.
   */
  private Optional<FaultMode> scenario(Operation operation, JsonNode request) {
    String token =
        switch (operation) {
          case AUTHORIZE -> request.path("cardToken").asString("");
          case CAPTURE, CANCEL, REFUND -> {
            Authorization a =
                authorizations.get(request.path("authorizationReference").asString(""));
            yield a == null ? "" : a.cardToken;
          }
          case INQUIRY -> "";
        };
    String prefix = SCENARIO_PREFIX + operation.name().toLowerCase(Locale.ROOT) + "_";
    if (!token.startsWith(prefix)) {
      return Optional.empty();
    }
    try {
      return Optional.of(
          FaultMode.valueOf(token.substring(prefix.length()).toUpperCase(Locale.ROOT)));
    } catch (IllegalArgumentException e) {
      return Optional.empty();
    }
  }

  /** Consumes the next scripted fault of {@code operation} if it is {@code mode}. */
  private synchronized boolean nextScriptedIs(Operation operation, FaultMode mode) {
    if (scripted.get(operation).peekFirst() == mode) {
      scripted.get(operation).pollFirst();
      return true;
    }
    return false;
  }

  private synchronized Optional<FaultMode> nextScripted(Operation operation) {
    return Optional.ofNullable(scripted.get(operation).pollFirst());
  }

  private synchronized double draw() {
    return random.nextDouble();
  }

  /**
   * A reference that is reproducible for a seed but never repeats across resets, as a real
   * processor never hands out a reference twice: a request still naming a reference from before a
   * reset finds nothing rather than an unrelated new authorization.
   */
  private synchronized String reference(String prefix) {
    return prefix
        + "_"
        + generation
        + "_"
        + new UUID(random.nextLong(), random.nextLong()).toString().replace("-", "");
  }

  private void pause() {
    SimulatorSettings s = settings;
    long millis = s.latencyMinMillis();
    if (s.latencyMaxMillis() > s.latencyMinMillis()) {
      synchronized (this) {
        millis += (long) (random.nextDouble() * (s.latencyMaxMillis() - s.latencyMinMillis()));
      }
    }
    if (millis > 0) {
      sleep(Duration.ofMillis(millis));
    }
  }

  private static void sleep(Duration duration) {
    try {
      Thread.sleep(duration);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
    }
  }

  private String canonical(JsonNode request) {
    Map<String, String> fields = new HashMap<>();
    request.properties().forEach(p -> fields.put(p.getKey(), p.getValue().toString()));
    return new java.util.TreeMap<>(fields).toString();
  }

  private Reply error(int status, String code) {
    ObjectNode body = json.createObjectNode();
    body.put("error", code);
    return Reply.of(status, json.writeValueAsString(body));
  }
}
