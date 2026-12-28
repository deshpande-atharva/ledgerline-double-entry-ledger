package io.ledgerline.simulator;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.net.ConnectException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.BlockingQueue;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.context.ConfigurableApplicationContext;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

class ProcessorSimulatorTest {

  private static final JsonMapper JSON = JsonMapper.builder().build();

  private final List<ConfigurableApplicationContext> started = new ArrayList<>();
  private final HttpClient client =
      HttpClient.newBuilder()
          .version(HttpClient.Version.HTTP_1_1)
          .connectTimeout(Duration.ofSeconds(2))
          .build();

  @AfterEach
  void stop() {
    started.forEach(ConfigurableApplicationContext::close);
  }

  private Simulator start(String... extra) {
    List<String> args =
        new ArrayList<>(
            List.of(
                "--simulator.port=0",
                "--simulator.admin-port=0",
                "--simulator.timeout-after-delay=1500ms"));
    args.addAll(List.of(extra));
    ConfigurableApplicationContext context =
        ProcessorSimulatorApplication.startEmbedded(args.toArray(String[]::new));
    started.add(context);
    return new Simulator(
        context.getBean(ProcessorEngine.class),
        context.getBean(SimulatorHttpServer.class),
        context.getBean(CallbackSender.class));
  }

  private record Simulator(
      ProcessorEngine engine, SimulatorHttpServer server, CallbackSender callbacks) {}

  private record Delivery(String timestamp, String signature, JsonNode body, String raw) {}

  /** A local receiver of callbacks that answers each delivery with {@code status}. */
  private static final class Receiver implements AutoCloseable {
    final BlockingQueue<Delivery> deliveries = new LinkedBlockingQueue<>();
    final HttpServer server;
    volatile int status = 200;

    Receiver() throws IOException {
      server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 16);
      server.createContext(
          "/callbacks",
          exchange -> {
            try (exchange) {
              String raw =
                  new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
              deliveries.add(
                  new Delivery(
                      exchange.getRequestHeaders().getFirst("Processor-Timestamp"),
                      exchange.getRequestHeaders().getFirst("Processor-Signature"),
                      JSON.readTree(raw),
                      raw));
              exchange.sendResponseHeaders(status, -1);
            }
          });
      server.start();
    }

    String url() {
      return "http://127.0.0.1:" + server.getAddress().getPort() + "/callbacks";
    }

    Delivery next() throws InterruptedException {
      Delivery d = deliveries.poll(5, TimeUnit.SECONDS);
      assertThat(d).as("a callback delivery").isNotNull();
      return d;
    }

    @Override
    public void close() {
      server.stop(0);
    }
  }

  private static final String SECRET = "callback-secret-for-tests";

  private record Answer(int status, JsonNode body) {}

  private Answer post(Simulator sim, String path, String key, String body) throws Exception {
    return post(sim, path, key, body, Duration.ofSeconds(5));
  }

  private Answer post(Simulator sim, String path, String key, String body, Duration timeout)
      throws Exception {
    HttpRequest.Builder request =
        HttpRequest.newBuilder(URI.create("http://127.0.0.1:" + sim.server().apiPort() + path))
            .timeout(timeout)
            .header("Content-Type", "application/json")
            .POST(HttpRequest.BodyPublishers.ofString(body));
    if (key != null) {
      request.header("Idempotency-Key", key);
    }
    HttpResponse<String> response =
        client.send(request.build(), HttpResponse.BodyHandlers.ofString());
    return new Answer(response.statusCode(), parse(response.body()));
  }

  private Answer inquire(Simulator sim, String key) throws Exception {
    HttpResponse<String> response =
        client.send(
            HttpRequest.newBuilder(
                    URI.create("http://127.0.0.1:" + sim.server().apiPort() + "/operations/" + key))
                .timeout(Duration.ofSeconds(5))
                .GET()
                .build(),
            HttpResponse.BodyHandlers.ofString());
    return new Answer(response.statusCode(), parse(response.body()));
  }

  private Answer admin(Simulator sim, String method, String path, String body) throws Exception {
    HttpResponse<String> response =
        client.send(
            HttpRequest.newBuilder(
                    URI.create("http://127.0.0.1:" + sim.server().adminPort() + path))
                .timeout(Duration.ofSeconds(5))
                .method(
                    method,
                    body == null
                        ? HttpRequest.BodyPublishers.noBody()
                        : HttpRequest.BodyPublishers.ofString(body))
                .build(),
            HttpResponse.BodyHandlers.ofString());
    return new Answer(response.statusCode(), parse(response.body()));
  }

  private static JsonNode parse(String body) {
    try {
      return JSON.readTree(body);
    } catch (RuntimeException e) {
      return JSON.missingNode();
    }
  }

  private static String authorization(long amount, String token) {
    return "{\"amountMinor\":" + amount + ",\"currency\":\"USD\",\"cardToken\":\"" + token + "\"}";
  }

  private static String capture(String reference, long amount) {
    return "{\"authorizationReference\":\"" + reference + "\",\"amountMinor\":" + amount + "}";
  }

  private static String key() {
    return "k-" + UUID.randomUUID();
  }

  @Test
  void repeatedKeyReturnsTheRecordedResultWithoutProcessingAgain() throws Exception {
    Simulator sim = start();
    String key = key();

    Answer first = post(sim, "/authorizations", key, authorization(1_000, "tok_visa"));
    Answer second = post(sim, "/authorizations", key, authorization(1_000, "tok_visa"));

    assertThat(first.status()).isEqualTo(200);
    assertThat(first.body().path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(second.body()).isEqualTo(first.body());
    assertThat(sim.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(sim.engine().replays()).isEqualTo(1);
  }

  @Test
  void repeatedKeyWithADifferentRequestIsRejected() throws Exception {
    Simulator sim = start();
    String key = key();
    post(sim, "/authorizations", key, authorization(1_000, "tok_visa"));

    Answer reused = post(sim, "/authorizations", key, authorization(2_000, "tok_visa"));

    assertThat(reused.status()).isEqualTo(422);
    assertThat(reused.body().path("error").asString()).isEqualTo("idempotency_key_reused");
  }

  @Test
  void missingIdempotencyKeyIsRejected() throws Exception {
    Simulator sim = start();

    assertThat(post(sim, "/authorizations", null, authorization(1, "tok")).status()).isEqualTo(400);
  }

  @Test
  void captureAndCancelFollowTheAuthorizationState() throws Exception {
    Simulator sim = start();
    String reference =
        post(sim, "/authorizations", key(), authorization(1_000, "tok_visa"))
            .body()
            .path("reference")
            .asString();

    assertThat(post(sim, "/captures", key(), capture(reference, 1_001)).status()).isEqualTo(422);
    Answer captured = post(sim, "/captures", key(), capture(reference, 600));
    Answer again = post(sim, "/captures", key(), capture(reference, 100));
    Answer cancel =
        post(sim, "/cancels", key(), "{\"authorizationReference\":\"" + reference + "\"}");

    assertThat(captured.status()).isEqualTo(200);
    assertThat(captured.body().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(captured.body().path("amountMinor").asLong()).isEqualTo(600);
    assertThat(again.status()).isEqualTo(409);
    assertThat(cancel.status()).isEqualTo(409);
    assertThat(post(sim, "/captures", key(), capture("auth_missing", 1)).status()).isEqualTo(404);
  }

  @Test
  void inquiryReturnsTheRecordedOperationOrNotFound() throws Exception {
    Simulator sim = start();
    String key = key();
    Answer authorized = post(sim, "/authorizations", key, authorization(500, "tok"));

    Answer found = inquire(sim, key);
    Answer missing = inquire(sim, key());

    assertThat(found.status()).isEqualTo(200);
    assertThat(found.body().path("operation").asString()).isEqualTo("AUTHORIZE");
    assertThat(found.body().path("httpStatus").asInt()).isEqualTo(200);
    assertThat(found.body().path("response")).isEqualTo(authorized.body());
    assertThat(missing.status()).isEqualTo(404);
  }

  @Test
  void errorBeforeProcessingRecordsNothing() throws Exception {
    Simulator sim = start();
    sim.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_BEFORE, 1);
    String key = key();

    Answer failed = post(sim, "/authorizations", key, authorization(100, "tok"));

    assertThat(failed.status()).isEqualTo(500);
    assertThat(sim.engine().hasRecord(key)).isFalse();
    assertThat(inquire(sim, key).status()).isEqualTo(404);
    assertThat(post(sim, "/authorizations", key, authorization(100, "tok")).status())
        .isEqualTo(200);
    assertThat(sim.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
  }

  @Test
  void errorAfterProcessingRecordsTheResult() throws Exception {
    Simulator sim = start();
    sim.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_AFTER, 1);
    String key = key();

    Answer failed = post(sim, "/authorizations", key, authorization(100, "tok"));
    Answer retried = post(sim, "/authorizations", key, authorization(100, "tok"));

    assertThat(failed.status()).isEqualTo(500);
    assertThat(inquire(sim, key).body().path("response").path("status").asString())
        .isEqualTo("AUTHORIZED");
    assertThat(retried.status()).isEqualTo(200);
    assertThat(sim.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
  }

  @Test
  void timeoutAfterProcessingAnswersOnlyAfterTheClientGaveUp() throws Exception {
    Simulator sim = start();
    sim.engine().script(Operation.AUTHORIZE, FaultMode.TIMEOUT_AFTER, 1);
    String key = key();

    assertThatThrownBy(() ->
            post(sim, "/authorizations", key, authorization(100, "tok"), Duration.ofMillis(300)))
        .isInstanceOf(HttpTimeoutException.class);

    assertThat(sim.engine().hasRecord(key)).isTrue();
    assertThat(sim.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
  }

  @Test
  void dropAfterProcessingClosesTheConnectionWithoutAnswering() throws Exception {
    Simulator sim = start();
    sim.engine().script(Operation.AUTHORIZE, FaultMode.DROP_AFTER, 1);
    String key = key();

    assertThatThrownBy(() -> post(sim, "/authorizations", key, authorization(100, "tok")))
        .isInstanceOf(IOException.class)
        .isNotInstanceOf(HttpTimeoutException.class);

    assertThat(sim.engine().hasRecord(key)).isTrue();
  }

  @Test
  void malformedAfterProcessingAnswersWithInvalidJson() throws Exception {
    Simulator sim = start();
    sim.engine().script(Operation.AUTHORIZE, FaultMode.MALFORMED_AFTER, 1);
    String key = key();

    Answer answer = post(sim, "/authorizations", key, authorization(100, "tok"));

    assertThat(answer.status()).isEqualTo(200);
    assertThat(answer.body().isMissingNode()).isTrue();
    assertThat(sim.engine().hasRecord(key)).isTrue();
  }

  @Test
  void rejectRecordsADefiniteRejectionWithoutEffect() throws Exception {
    Simulator sim = start();
    sim.engine().script(Operation.AUTHORIZE, FaultMode.REJECT, 1);
    String key = key();

    Answer rejected = post(sim, "/authorizations", key, authorization(100, "tok"));

    assertThat(rejected.status()).isEqualTo(422);
    assertThat(inquire(sim, key).body().path("httpStatus").asInt()).isEqualTo(422);
  }

  @Test
  void refusingConnectionsFailsToConnectUntilResumed() throws Exception {
    Simulator sim = start();
    int port = sim.server().apiPort();
    assertThat(admin(sim, "POST", "/admin/refuse", "{\"refusing\":true}").status()).isEqualTo(200);

    assertThatThrownBy(() -> post(sim, "/authorizations", key(), authorization(1, "tok")))
        .isInstanceOf(ConnectException.class);

    admin(sim, "POST", "/admin/refuse", "{\"refusing\":false}");
    assertThat(sim.server().apiPort()).isEqualTo(port);
    assertThat(post(sim, "/authorizations", key(), authorization(1, "tok")).status())
        .isEqualTo(200);
  }

  @Test
  void declineRatesAreReproducibleForTheSameSeed() throws Exception {
    List<String> firstRun = declines(start("--simulator.seed=42"));
    List<String> secondRun = declines(start("--simulator.seed=42"));

    assertThat(firstRun).isEqualTo(secondRun);
    assertThat(firstRun).contains("AUTHORIZED", "DECLINED");
  }

  private List<String> declines(Simulator sim) throws Exception {
    admin(
        sim,
        "PUT",
        "/admin/settings",
        JSON.writeValueAsString(new SimulatorSettings(0.3, 0.2, 0, 0, 0, 0, 0, 0, true)));
    List<String> outcomes = new ArrayList<>();
    for (int i = 0; i < 30; i++) {
      JsonNode body = post(sim, "/authorizations", "seeded-" + i, authorization(10, "tok")).body();
      outcomes.add(body.path("status").asString() + ":" + body.path("declineCode").asString(""));
    }
    return outcomes.stream().map(o -> o.substring(0, o.indexOf(':'))).toList();
  }

  @Test
  void withoutDuplicateProtectionARepeatedKeyIsProcessedAgain() throws Exception {
    Simulator sim = start();
    sim.engine().configure(SimulatorSettings.DEFAULT.withDuplicateProtection(false));
    String key = key();

    Answer first = post(sim, "/authorizations", key, authorization(100, "tok"));
    Answer second = post(sim, "/authorizations", key, authorization(100, "tok"));

    assertThat(sim.engine().processed(Operation.AUTHORIZE)).isEqualTo(2);
    assertThat(second.body().path("reference").asString())
        .isNotEqualTo(first.body().path("reference").asString());
    assertThat(sim.engine().applied(Operation.AUTHORIZE)).isEqualTo(2);
    assertThat(sim.engine().submittedWithKey(key)).isEqualTo(2);
    assertThat(sim.engine().processedWithKey(key)).isEqualTo(2);
  }

  @Test
  void appliedCountsOnlyStateChangesAndPerKeyCountsSeparateSendsFromProcessing() throws Exception {
    Simulator sim = start();
    String authKey = key();
    String reference =
        post(sim, "/authorizations", authKey, authorization(100, "tok"))
            .body()
            .path("reference")
            .asString();
    post(sim, "/authorizations", authKey, authorization(100, "tok"));
    sim.engine().script(Operation.CAPTURE, FaultMode.ERROR_BEFORE, 1);
    String captureKey = key();
    Answer failed = post(sim, "/captures", captureKey, capture(reference, 60));
    Answer captured = post(sim, "/captures", captureKey, capture(reference, 60));
    Answer again = post(sim, "/captures", key(), capture(reference, 60));
    inquire(sim, captureKey);

    assertThat(failed.status()).isEqualTo(500);
    assertThat(captured.body().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(again.status()).isEqualTo(409);
    assertThat(sim.engine().applied(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(sim.engine().applied(Operation.CAPTURE)).isEqualTo(1);
    assertThat(sim.engine().submittedWithKey(authKey)).isEqualTo(2);
    assertThat(sim.engine().processedWithKey(authKey)).isEqualTo(1);
    assertThat(sim.engine().submittedWithKey(captureKey)).isEqualTo(2);
    assertThat(sim.engine().processedWithKey(captureKey)).isEqualTo(1);
    assertThat(sim.engine().receivedWithKey(captureKey)).isEqualTo(3);
  }

  @Test
  void cardTokensSelectAScenarioOnlyWhenEnabled() throws Exception {
    Simulator enabled = start("--simulator.scenario-selection=true");
    Simulator disabled = start();

    Answer declined =
        post(enabled, "/authorizations", key(), authorization(10, "tok_sim_authorize_decline"));
    Answer ignored =
        post(disabled, "/authorizations", key(), authorization(10, "tok_sim_authorize_decline"));
    String reference =
        post(enabled, "/authorizations", key(), authorization(10, "tok_sim_capture_error_before"))
            .body()
            .path("reference")
            .asString();
    Answer captureFailed = post(enabled, "/captures", key(), capture(reference, 10));

    assertThat(declined.body().path("status").asString()).isEqualTo("DECLINED");
    assertThat(declined.body().path("declineCode").asString()).isEqualTo("do_not_honor");
    assertThat(ignored.body().path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(captureFailed.status()).isEqualTo(500);
  }

  @Test
  void adminApiQueuesFaultsAndReportsStatistics() throws Exception {
    Simulator sim = start();
    admin(
        sim,
        "POST",
        "/admin/faults",
        "{\"operation\":\"CAPTURE\",\"mode\":\"REJECT\",\"count\":2}");
    String key = key();
    post(sim, "/authorizations", key, authorization(10, "tok"));

    JsonNode stats = admin(sim, "GET", "/admin/stats", null).body();
    JsonNode perKey = admin(sim, "GET", "/admin/keys/" + key, null).body();

    assertThat(stats.path("processed").path("AUTHORIZE").asLong()).isEqualTo(1);
    assertThat(perKey.path("received").asLong()).isEqualTo(1);
    assertThat(perKey.path("recorded").asBoolean()).isTrue();
    assertThat(admin(sim, "POST", "/admin/faults", "{\"operation\":\"NOPE\"}").status())
        .isEqualTo(400);
  }

  @Test
  void latencyDelaysEveryAnswer() throws Exception {
    Simulator sim = start();
    sim.engine().configure(new SimulatorSettings(0, 0, 0, 0, 0, 0, 200, 250, true));

    long started = System.nanoTime();
    post(sim, "/authorizations", key(), authorization(10, "tok"));

    assertThat(Duration.ofNanos(System.nanoTime() - started)).isGreaterThan(Duration.ofMillis(190));
  }

  @Test
  void aFenceOfAnUnknownKeyTombstonesItAndALaterAuthorizationIsRejected() throws Exception {
    Simulator sim = start();
    String key = key();

    Answer fence = post(sim, "/cancels", key, "{}");
    Answer again = post(sim, "/cancels", key, "{}");
    Answer late = post(sim, "/authorizations", key, authorization(100, "tok"));

    assertThat(fence.status()).isEqualTo(200);
    assertThat(fence.body().path("status").asString()).isEqualTo("CANCELED");
    assertThat(fence.body().path("voided").asBoolean()).isFalse();
    assertThat(again.status()).isEqualTo(200);
    assertThat(late.status()).isEqualTo(422);
    assertThat(late.body().path("error").asString()).isEqualTo("authorization_fenced");
    assertThat(sim.engine().isFenced(key)).isTrue();
    assertThat(sim.engine().applied(Operation.AUTHORIZE)).isZero();
    assertThat(sim.engine().rejectedAsFenced()).isEqualTo(1);
    assertThat(sim.engine().fences()).isEqualTo(2);
  }

  @Test
  void aFenceVoidsAnAuthorizationAlreadyCreatedUnderItsKey() throws Exception {
    Simulator sim = start();
    String key = key();
    String reference =
        post(sim, "/authorizations", key, authorization(100, "tok"))
            .body()
            .path("reference")
            .asString();

    Answer fence = post(sim, "/cancels", key, "{}");
    Answer capture = post(sim, "/captures", key(), capture(reference, 100));
    Answer replay = post(sim, "/authorizations", key, authorization(100, "tok"));

    assertThat(fence.body().path("voided").asBoolean()).isTrue();
    assertThat(capture.status()).isEqualTo(409);
    assertThat(replay.status()).isEqualTo(422);
    assertThat(sim.engine().voidedByFence()).isEqualTo(1);
    assertThat(sim.engine().openAuthorizations()).isZero();
  }

  @Test
  void aCaptureAfterTheAuthorizationValidityIsRefused() throws Exception {
    Simulator sim = start("--simulator.authorization-validity=300ms");
    String valid =
        post(sim, "/authorizations", key(), authorization(100, "tok"))
            .body()
            .path("reference")
            .asString();
    String expired =
        post(sim, "/authorizations", key(), authorization(100, "tok"))
            .body()
            .path("reference")
            .asString();

    Answer inTime = post(sim, "/captures", key(), capture(valid, 100));
    Thread.sleep(400);
    Answer late = post(sim, "/captures", key(), capture(expired, 100));

    assertThat(inTime.status()).isEqualTo(200);
    assertThat(late.status()).isEqualTo(409);
    assertThat(late.body().path("error").asString()).isEqualTo("authorization_expired");
    assertThat(sim.engine().applied(Operation.CAPTURE)).isEqualTo(1);
    assertThat(sim.engine().authorizationValidity()).isEqualTo(Duration.ofMillis(300));
  }

  @Test
  void aLateArrivalIsHeldBeforeProcessing() throws Exception {
    Simulator sim = start("--simulator.late-arrival-delay=300ms");
    sim.engine().script(Operation.AUTHORIZE, FaultMode.LATE_ARRIVAL, 1);

    long started = System.nanoTime();
    Answer answer = post(sim, "/authorizations", key(), authorization(100, "tok"));

    assertThat(Duration.ofNanos(System.nanoTime() - started))
        .isGreaterThanOrEqualTo(Duration.ofMillis(300));
    assertThat(answer.body().path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(sim.engine().applied(Operation.AUTHORIZE)).isEqualTo(1);
  }

  @Test
  void processedOperationsAreReportedBySignedCallbacks() throws Exception {
    Simulator sim = start();
    try (Receiver receiver = new Receiver()) {
      sim.callbacks().configure(new CallbackSender.Settings(true, receiver.url(), SECRET, 0));
      String key = key();
      String reference =
          post(sim, "/authorizations", key, authorization(700, "tok"))
              .body()
              .path("reference")
              .asString();
      post(sim, "/captures", key(), capture(reference, 9_999));

      Delivery one = receiver.next();
      Delivery two = receiver.next();
      boolean authorizeFirst = one.body().path("operation").asString().equals("AUTHORIZE");
      Delivery authorized = authorizeFirst ? one : two;
      Delivery rejected = authorizeFirst ? two : one;
      assertThat(authorized.signature())
          .isEqualTo(CallbackSender.sign(SECRET, authorized.timestamp(), authorized.raw()));
      assertThat(Long.parseLong(authorized.timestamp()))
          .isCloseTo(
              java.time.Instant.now().getEpochSecond(), org.assertj.core.data.Offset.offset(5L));
      assertThat(authorized.body().path("operation").asString()).isEqualTo("AUTHORIZE");
      assertThat(authorized.body().path("idempotencyKey").asString()).isEqualTo(key);
      assertThat(authorized.body().path("outcome").asString()).isEqualTo("SUCCEEDED");
      assertThat(authorized.body().path("reference").asString()).isEqualTo(reference);
      assertThat(authorized.body().path("amountMinor").asLong()).isEqualTo(700);
      assertThat(authorized.body().path("eventId").asString()).startsWith("evt_");
      assertThat(rejected.body().path("operation").asString()).isEqualTo("CAPTURE");
      assertThat(rejected.body().path("outcome").asString()).isEqualTo("FAILED");
    }
  }

  @Test
  void callbacksAreSentEvenWhenTheAnswerIsLost() throws Exception {
    Simulator sim = start();
    try (Receiver receiver = new Receiver()) {
      sim.callbacks().configure(new CallbackSender.Settings(true, receiver.url(), SECRET, 0));
      sim.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_AFTER, 1);

      assertThat(post(sim, "/authorizations", key(), authorization(100, "tok")).status())
          .isEqualTo(500);

      assertThat(receiver.next().body().path("outcome").asString()).isEqualTo("SUCCEEDED");
    }
  }

  @Test
  void scriptedCallbackModesDuplicateHoldConflictAndSuppress() throws Exception {
    Simulator sim = start();
    try (Receiver receiver = new Receiver()) {
      sim.callbacks().configure(new CallbackSender.Settings(true, receiver.url(), SECRET, 0));
      admin(sim, "POST", "/admin/callbacks/script", "{\"mode\":\"HELD\",\"count\":1}");
      sim.callbacks().script(CallbackMode.DUPLICATE, 1);
      sim.callbacks().script(CallbackMode.CONFLICTING, 1);
      sim.callbacks().script(CallbackMode.SUPPRESSED, 1);

      String held = key();
      post(sim, "/authorizations", held, authorization(100, "tok"));
      String duplicated = key();
      post(sim, "/authorizations", duplicated, authorization(100, "tok"));
      Delivery first = receiver.next();
      Delivery second = receiver.next();
      assertThat(first.body().path("idempotencyKey").asString()).isEqualTo(duplicated);
      assertThat(second.body().path("eventId").asString())
          .isEqualTo(first.body().path("eventId").asString());

      post(sim, "/authorizations", key(), authorization(100, "tok"));
      assertThat(receiver.next().body().path("outcome").asString()).isEqualTo("FAILED");
      post(sim, "/authorizations", key(), authorization(100, "tok"));

      assertThat(sim.callbacks().heldCount()).isEqualTo(1);
      admin(sim, "POST", "/admin/callbacks/release", "{}");
      assertThat(receiver.next().body().path("idempotencyKey").asString()).isEqualTo(held);
      assertThat(receiver.deliveries.poll(300, TimeUnit.MILLISECONDS)).isNull();
      assertThat(
              admin(sim, "GET", "/admin/stats", null)
                  .body()
                  .path("callbacks")
                  .path("delivered")
                  .asLong())
          .isEqualTo(4);
    }
  }

  @Test
  void aFailedDeliveryIsRetried() throws Exception {
    Simulator sim = start();
    try (Receiver receiver = new Receiver()) {
      receiver.status = 503;
      sim.callbacks().configure(new CallbackSender.Settings(true, receiver.url(), SECRET, 0));
      post(sim, "/authorizations", key(), authorization(100, "tok"));

      String eventId = receiver.next().body().path("eventId").asString();
      receiver.status = 200;

      assertThat(receiver.next().body().path("eventId").asString()).isEqualTo(eventId);
      assertThat(sim.callbacks().sent()).isEqualTo(2);
    }
  }

  @Test
  void appliedCapturesAndRefundsAreReportedForTheirSettlementDateAndWrittenToFiles(
      @org.junit.jupiter.api.io.TempDir java.nio.file.Path directory) throws Exception {
    Simulator sim = start("--simulator.settlement-report-directory=" + directory);
    Answer terms =
        admin(
            sim,
            "PUT",
            "/admin/settlement-terms",
            "{\"currency\":\"USD\",\"timeZone\":\"UTC\",\"holidays\":[],"
                + "\"cutoffLocalTime\":\"23:59\",\"lagBusinessDays\":0,\"feeBps\":100,"
                + "\"feeFixedMinor\":5,\"chargeRefunds\":false}");
    assertThat(terms.status()).isEqualTo(200);
    String reference =
        post(sim, "/authorizations", key(), authorization(10_000, "tok_visa"))
            .body()
            .path("reference")
            .asString();
    assertThat(post(sim, "/captures", key(), capture(reference, 10_000)).status()).isEqualTo(200);
    assertThat(post(sim, "/refunds", key(), capture(reference, 2_500)).status()).isEqualTo(200);
    assertThat(post(sim, "/refunds", key(), capture(reference, 99_999)).status()).isEqualTo(422);

    List<SettledOperation> settled = sim.engine().settledOperations();
    assertThat(settled)
        .extracting(SettledOperation::operation, SettledOperation::amountMinor)
        .containsExactly(
            org.assertj.core.groups.Tuple.tuple(Operation.CAPTURE, 10_000L),
            org.assertj.core.groups.Tuple.tuple(Operation.REFUND, 2_500L));
    assertThat(admin(sim, "GET", "/admin/settled-operations", null).body().size()).isEqualTo(2);
    java.time.LocalDate date =
        sim.engine()
            .settlementTerms("USD")
            .orElseThrow()
            .settlementDate(settled.get(0).appliedAt());

    Answer report =
        admin(
            sim,
            "POST",
            "/admin/settlement-reports",
            "{\"currency\":\"USD\",\"settlementDate\":\"" + date + "\",\"seed\":3}");

    assertThat(report.status()).isEqualTo(200);
    assertThat(report.body().path("rows").asInt()).isEqualTo(2);
    String csv = report.body().path("report").asString();
    assertThat(csv).contains(",CAPTURE,10000,105,9895,USD,").contains(",REFUND,-2500,0,-2500,USD,");
    assertThat(csv.strip().lines().reduce((a, b) -> b).orElseThrow())
        .isEqualTo("T,2,7500,105,7395");
    assertThat(
            java.nio.file.Files.readString(
                directory.resolve(report.body().path("reportFileName").asString())))
        .isEqualTo(csv);
    assertThat(
            java.nio.file.Files.readString(
                directory.resolve(report.body().path("labelsFileName").asString())))
        .isEmpty();
    assertThat(
            admin(
                    sim,
                    "POST",
                    "/admin/settlement-reports",
                    "{\"currency\":\"EUR\",\"settlementDate\":\"" + date + "\"}")
                .status())
        .isEqualTo(400);
  }

  @Test
  void theBankAnswersAPayoutFileWithAStatusFileAndLabelsAndWritesThem(
      @org.junit.jupiter.api.io.TempDir java.nio.file.Path directory) throws Exception {
    Simulator sim = start("--simulator.payout-status-directory=" + directory);
    String body =
        "H,LLPAYOUT-1,0f0f0f0f-0000-4000-8000-000000000002,2027-01-04,JPY\n"
            + "D,0f0f0f0f-0000-4000-8000-0000000000aa,M-A,dtok_"
            + "abcdefghijklmnopqrstuvwx,6789,1500\n";
    String file =
        body
            + "T,1,1500,"
            + PayoutBank.sha256(body.getBytes(java.nio.charset.StandardCharsets.US_ASCII))
            + "\n";
    tools.jackson.databind.node.ObjectNode request = JSON.createObjectNode();
    request.put("file", file);
    request.put("seed", 5);
    request.putObject("rates").put("RETURNED_ACCOUNT_CLOSED", 1.0);

    Answer answer = admin(sim, "POST", "/admin/payout-files", JSON.writeValueAsString(request));

    assertThat(answer.status()).isEqualTo(200);
    assertThat(answer.body().path("lines").asInt()).isEqualTo(1);
    String status = answer.body().path("status").asString();
    assertThat(status)
        .contains("D,0f0f0f0f-0000-4000-8000-0000000000aa,RETURNED,1500,ACCOUNT_CLOSED\n");
    assertThat(
            java.nio.file.Files.readString(
                directory.resolve(answer.body().path("statusFileName").asString())))
        .isEqualTo(status);
    assertThat(
            java.nio.file.Files.readString(
                directory.resolve(answer.body().path("labelsFileName").asString())))
        .contains("\"outcome\":\"RETURNED_ACCOUNT_CLOSED\"");
    request.put("file", file.replace("1500\n", "1501\n"));
    assertThat(admin(sim, "POST", "/admin/payout-files", JSON.writeValueAsString(request)).status())
        .isEqualTo(400);
  }

  @Test
  void authorizationsAreListedWithTheirKeyAndCurrentState() throws Exception {
    Simulator sim = start();
    String capturedKey = "a-" + key();
    String fencedKey = "b-" + key();
    String reference =
        post(sim, "/authorizations", capturedKey, authorization(10_000, "tok"))
            .body()
            .path("reference")
            .asString();
    post(sim, "/captures", key(), capture(reference, 8_000));
    post(sim, "/refunds", key(), capture(reference, 1_000));
    post(sim, "/authorizations", fencedKey, authorization(500, "tok"));
    post(sim, "/cancels", fencedKey, "{}");

    Answer listed = admin(sim, "GET", "/admin/authorizations", null);

    assertThat(listed.status()).isEqualTo(200);
    assertThat(sim.engine().authorizations())
        .extracting(
            AuthorizationState::idempotencyKey,
            AuthorizationState::state,
            AuthorizationState::amountMinor,
            AuthorizationState::capturedMinor,
            AuthorizationState::refundedMinor)
        .containsExactly(
            org.assertj.core.groups.Tuple.tuple(capturedKey, "CAPTURED", 10_000L, 8_000L, 1_000L),
            org.assertj.core.groups.Tuple.tuple(fencedKey, "VOIDED", 500L, 0L, 0L));
    assertThat(listed.body().size()).isEqualTo(2);
    assertThat(listed.body().get(0).path("reference").asString()).isEqualTo(reference);
  }
}
