package com.ledgerline.payments.adapter;

import com.ledgerline.payments.application.PaymentSettings;
import com.ledgerline.payments.application.ProcessorClient;
import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorId;
import com.ledgerline.payments.domain.ProcessorResult;
import com.ledgerline.shared.money.CurrencyCode;
import io.github.resilience4j.circuitbreaker.CircuitBreaker;
import io.github.resilience4j.circuitbreaker.CircuitBreakerRegistry;
import io.github.resilience4j.micrometer.tagged.TaggedCircuitBreakerMetrics;
import io.micrometer.core.instrument.MeterRegistry;
import java.io.IOException;
import java.net.ConnectException;
import java.net.URI;
import java.net.URLEncoder;
import java.net.http.HttpClient;
import java.net.http.HttpConnectTimeoutException;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Map;
import java.util.Optional;
import java.util.concurrent.TimeUnit;
import tools.jackson.core.JacksonException;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * Processor requests over HTTP/1.1 with explicit connect and read timeouts, behind two circuit
 * breakers per processor: one for operations and one for status inquiries. An open operation
 * breaker keeps new requests away from a failing processor while inquiries about earlier requests
 * continue; an open inquiry breaker only defers resolution. Failures to reach a processor and
 * answers that leave the outcome unknown count as breaker failures; definite answers, declines,
 * rejections and "no record" count as successes.
 */
public class HttpProcessorClient implements ProcessorClient {

  private static final String INQUIRY_CONFIG = "inquiry";

  private final HttpClient http;
  private final Duration readTimeout;
  private final JsonMapper json;
  private final CircuitBreakerRegistry breakers;

  HttpProcessorClient(
      PaymentSettings settings,
      JsonMapper json,
      MeterRegistry meterRegistry,
      BreakerSettings operationBreaker,
      BreakerSettings inquiryBreaker) {
    this.http =
        HttpClient.newBuilder()
            .version(HttpClient.Version.HTTP_1_1)
            .connectTimeout(settings.connectTimeout())
            .followRedirects(HttpClient.Redirect.NEVER)
            .build();
    this.readTimeout = settings.readTimeout();
    this.json = json;
    this.breakers =
        CircuitBreakerRegistry.of(
            Map.of(
                "default", operationBreaker.toConfig(), INQUIRY_CONFIG, inquiryBreaker.toConfig()));
    TaggedCircuitBreakerMetrics.ofCircuitBreakerRegistry(breakers).bindTo(meterRegistry);
  }

  @Override
  public ProcessorResult authorize(
      Processor processor,
      String idempotencyKey,
      long amountMinor,
      CurrencyCode currency,
      String cardToken) {
    ObjectNode body = json.createObjectNode();
    body.put("amountMinor", amountMinor);
    body.put("currency", currency.value());
    body.put("cardToken", cardToken);
    return send(processor, "/authorizations", idempotencyKey, body, PaymentOperation.AUTHORIZE);
  }

  @Override
  public ProcessorResult capture(
      Processor processor, String idempotencyKey, String authorizationReference, long amountMinor) {
    ObjectNode body = json.createObjectNode();
    body.put("authorizationReference", authorizationReference);
    body.put("amountMinor", amountMinor);
    return send(processor, "/captures", idempotencyKey, body, PaymentOperation.CAPTURE);
  }

  @Override
  public ProcessorResult cancel(
      Processor processor, String idempotencyKey, String authorizationReference) {
    ObjectNode body = json.createObjectNode();
    body.put("authorizationReference", authorizationReference);
    return send(processor, "/cancels", idempotencyKey, body, PaymentOperation.CANCEL);
  }

  @Override
  public ProcessorResult refund(
      Processor processor, String idempotencyKey, String authorizationReference, long amountMinor) {
    ObjectNode body = json.createObjectNode();
    body.put("authorizationReference", authorizationReference);
    body.put("amountMinor", amountMinor);
    return send(processor, "/refunds", idempotencyKey, body, PaymentOperation.REFUND);
  }

  @Override
  public ProcessorResult fence(Processor processor, String idempotencyKey) {
    return send(
        processor, "/cancels", idempotencyKey, json.createObjectNode(), PaymentOperation.FENCE);
  }

  @Override
  public ProcessorResult inquire(
      Processor processor, String idempotencyKey, PaymentOperation operation) {
    HttpRequest request =
        HttpRequest.newBuilder(
                uri(
                    processor,
                    "/operations/" + URLEncoder.encode(idempotencyKey, StandardCharsets.UTF_8)))
            .timeout(readTimeout)
            .GET()
            .build();
    return exchange(
        inquiryBreaker(processor.id()), request, response -> classifyInquiry(operation, response));
  }

  @Override
  public boolean accepting(Processor processor) {
    return admits(breaker(processor.id()).getState());
  }

  @Override
  public boolean acceptingInquiries(Processor processor) {
    return admits(inquiryBreaker(processor.id()).getState());
  }

  /** The state of a processor's operation circuit breaker. */
  public CircuitBreaker.State circuitState(ProcessorId processor) {
    return breaker(processor).getState();
  }

  /** The state of a processor's inquiry circuit breaker. */
  public CircuitBreaker.State inquiryCircuitState(ProcessorId processor) {
    return inquiryBreaker(processor).getState();
  }

  private static boolean admits(CircuitBreaker.State state) {
    return state != CircuitBreaker.State.OPEN && state != CircuitBreaker.State.FORCED_OPEN;
  }

  private ProcessorResult send(
      Processor processor,
      String path,
      String idempotencyKey,
      ObjectNode body,
      PaymentOperation operation) {
    HttpRequest request =
        HttpRequest.newBuilder(uri(processor, path))
            .timeout(readTimeout)
            .header("Content-Type", "application/json")
            .header("Idempotency-Key", idempotencyKey)
            .POST(HttpRequest.BodyPublishers.ofString(json.writeValueAsString(body)))
            .build();
    return exchange(
        breaker(processor.id()),
        request,
        response -> classify(operation, response.statusCode(), response.body()));
  }

  private interface Classifier {
    ProcessorResult classify(HttpResponse<String> response);
  }

  private ProcessorResult exchange(
      CircuitBreaker breaker, HttpRequest request, Classifier classifier) {
    if (!breaker.tryAcquirePermission()) {
      return ProcessorResult.of(AttemptOutcome.FAILED_NOT_SENT, null, "CIRCUIT_OPEN");
    }
    long started = System.nanoTime();
    ProcessorResult result;
    try {
      result = classifier.classify(http.send(request, HttpResponse.BodyHandlers.ofString()));
    } catch (HttpConnectTimeoutException | ConnectException e) {
      result = ProcessorResult.of(AttemptOutcome.FAILED_NOT_SENT, null, "CONNECT_FAILED");
    } catch (HttpTimeoutException e) {
      result = ProcessorResult.of(AttemptOutcome.UNKNOWN, null, "READ_TIMEOUT");
    } catch (IOException e) {
      result = ProcessorResult.of(AttemptOutcome.UNKNOWN, null, "CONNECTION_LOST");
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      result = ProcessorResult.of(AttemptOutcome.UNKNOWN, null, "INTERRUPTED");
    }
    long elapsed = System.nanoTime() - started;
    if (result.outcome() == AttemptOutcome.UNKNOWN
        || result.outcome() == AttemptOutcome.FAILED_NOT_SENT) {
      breaker.onError(elapsed, TimeUnit.NANOSECONDS, new ProcessorUnavailable(result));
    } else {
      breaker.onSuccess(elapsed, TimeUnit.NANOSECONDS);
    }
    return result.withLatency(TimeUnit.NANOSECONDS.toMillis(elapsed));
  }

  /**
   * Classifies a processor's answer to an operation. 2xx answers must be well formed to count as
   * definite; 4xx answers are rejections without effect, except 408 (the processor gave up waiting,
   * possibly mid-request); 5xx and anything else leave the outcome unknown.
   */
  ProcessorResult classify(PaymentOperation operation, int status, String body) {
    if (status >= 200 && status < 300) {
      return classifySuccess(operation, status, parse(body));
    }
    if (status >= 400 && status < 500 && status != 408) {
      return ProcessorResult.of(AttemptOutcome.FAILED_DEFINITE, status, "HTTP_" + status);
    }
    return ProcessorResult.of(AttemptOutcome.UNKNOWN, status, "HTTP_" + status);
  }

  private ProcessorResult classifySuccess(
      PaymentOperation operation, int status, Optional<JsonNode> parsed) {
    if (parsed.isEmpty() || !parsed.get().isObject()) {
      return ProcessorResult.of(AttemptOutcome.UNKNOWN, status, "MALFORMED_RESPONSE");
    }
    JsonNode node = parsed.get();
    String state = text(node, "status").orElse("");
    Optional<String> reference = text(node, "reference");
    String expected =
        switch (operation) {
          case AUTHORIZE -> "AUTHORIZED";
          case CAPTURE -> "CAPTURED";
          case CANCEL, FENCE -> "CANCELED";
          case REFUND -> "REFUNDED";
        };
    if (state.equals(expected)
        && (operation != PaymentOperation.AUTHORIZE || reference.isPresent())) {
      return new ProcessorResult(
          AttemptOutcome.SUCCEEDED,
          Optional.of(status),
          Optional.empty(),
          reference,
          Optional.empty(),
          0);
    }
    if (operation == PaymentOperation.AUTHORIZE && state.equals("DECLINED")) {
      return new ProcessorResult(
          AttemptOutcome.DECLINED,
          Optional.of(status),
          Optional.empty(),
          reference,
          text(node, "declineCode"),
          0);
    }
    return ProcessorResult.of(AttemptOutcome.UNKNOWN, status, "MALFORMED_RESPONSE");
  }

  /**
   * An inquiry answer: the recorded result of the operation, classified as the original answer
   * would have been; NOT_FOUND if the processor has no record; otherwise inconclusive (UNKNOWN).
   */
  ProcessorResult classifyInquiry(PaymentOperation operation, HttpResponse<String> response) {
    int status = response.statusCode();
    Optional<JsonNode> parsed = parse(response.body());
    if (status == 404
        && parsed
            .flatMap(n -> text(n, "error"))
            .filter("operation_not_found"::equals)
            .isPresent()) {
      return ProcessorResult.of(AttemptOutcome.NOT_FOUND, status, null);
    }
    if (status != 200 || parsed.isEmpty() || !parsed.get().isObject()) {
      return ProcessorResult.of(AttemptOutcome.UNKNOWN, status, "INQUIRY_HTTP_" + status);
    }
    JsonNode node = parsed.get();
    if (!text(node, "operation").filter(operation.name()::equals).isPresent()
        || !node.path("httpStatus").isInt()
        || !node.path("response").isObject()) {
      return ProcessorResult.of(AttemptOutcome.UNKNOWN, status, "INQUIRY_MALFORMED");
    }
    ProcessorResult recorded =
        classify(operation, node.path("httpStatus").asInt(), node.path("response").toString());
    if (recorded.outcome() == AttemptOutcome.UNKNOWN) {
      return ProcessorResult.of(AttemptOutcome.UNKNOWN, status, "INQUIRY_RECORDED_UNKNOWN");
    }
    return recorded;
  }

  private Optional<JsonNode> parse(String body) {
    if (body == null || body.isBlank()) {
      return Optional.empty();
    }
    try {
      return Optional.ofNullable(json.readTree(body));
    } catch (JacksonException e) {
      return Optional.empty();
    }
  }

  private static Optional<String> text(JsonNode node, String field) {
    JsonNode value = node.path(field);
    return value.isString() && !value.asString().isBlank()
        ? Optional.of(value.asString())
        : Optional.empty();
  }

  private CircuitBreaker breaker(ProcessorId processor) {
    return breakers.circuitBreaker(processor.toString());
  }

  private CircuitBreaker inquiryBreaker(ProcessorId processor) {
    return breakers.circuitBreaker(processor + ":inquiry", INQUIRY_CONFIG);
  }

  private static URI uri(Processor processor, String path) {
    String base = processor.baseUrl();
    return URI.create(
        base.endsWith("/") ? base.substring(0, base.length() - 1) + path : base + path);
  }

  private static final class ProcessorUnavailable extends RuntimeException {
    private static final long serialVersionUID = 1L;

    ProcessorUnavailable(ProcessorResult result) {
      super(result.outcome() + " " + result.errorClass().orElse(""), null, false, false);
    }
  }
}
