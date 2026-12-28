package io.ledgerline.simulator;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.io.UncheckedIOException;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.DateTimeException;
import java.time.Duration;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.springframework.context.SmartLifecycle;
import org.springframework.stereotype.Component;
import tools.jackson.core.JacksonException;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * Serves the processor API and a separate admin API on the loopback interface, using the JDK HTTP
 * server, which can close a connection without answering: closing an exchange before sending
 * response headers drops the connection, which is how {@link FaultMode#DROP_AFTER} is simulated.
 *
 * <p>Processor API: {@code POST /authorizations}, {@code POST /captures}, {@code POST /cancels},
 * {@code POST /refunds} (each with an Idempotency-Key header) and {@code GET
 * /operations/{idempotencyKey}}.
 *
 * <p>Admin API: {@code GET|PUT /admin/settings}, {@code POST /admin/faults}, {@code POST
 * /admin/refuse}, {@code POST /admin/reset}, {@code GET /admin/stats}, {@code GET
 * /admin/keys/{idempotencyKey}}, {@code GET|PUT /admin/callbacks}, {@code POST
 * /admin/callbacks/script}, {@code POST /admin/callbacks/release} and {@code GET|PUT
 * /admin/authorization-validity} (body {@code {"millis": n}}), {@code PUT /admin/settlement-terms},
 * {@code GET /admin/settled-operations}, {@code GET /admin/authorizations}, {@code POST
 * /admin/settlement-reports} and {@code POST /admin/payout-files} (body {@code {"file": "<payout
 * instruction file>", "seed": n, "rates": {...}}}), which answers with the simulated bank's payout
 * status file and its labels, and {@code POST /admin/bank-statements} (body {@code {"account",
 * "currency", "date", "openingMinor", "integrationCode", "paidPayouts": [{"payoutId",
 * "amountMinor"}], "fee": {"descriptionPrefix", "amountMinor"}, "seed", "rates", "format"}}), which
 * answers with the bank statement of that date in the requested format ({@code LLBANKSTMT-1}, the
 * default, or {@code camt.053.001.08}), crediting this simulator's deposits under its settlement
 * terms and debiting the given paid payouts, and its labels.
 */
@Component
public class SimulatorHttpServer implements SmartLifecycle {

  private final ProcessorEngine engine;
  private final CallbackSender callbacks;
  private final JsonMapper json;
  private final SimulatorProperties properties;
  private final ExecutorService executor = Executors.newVirtualThreadPerTaskExecutor();
  private HttpServer api;
  private HttpServer admin;
  private int apiPort;
  private volatile boolean running;

  SimulatorHttpServer(
      ProcessorEngine engine,
      CallbackSender callbacks,
      JsonMapper json,
      SimulatorProperties properties) {
    this.engine = engine;
    this.callbacks = callbacks;
    this.json = json;
    this.properties = properties;
  }

  public int apiPort() {
    return apiPort;
  }

  public int adminPort() {
    return admin.getAddress().getPort();
  }

  @Override
  public synchronized void start() {
    startApi(properties.port());
    admin = bind(properties.adminPort());
    admin.createContext("/admin/", this::handleAdmin);
    admin.start();
    running = true;
  }

  @Override
  public synchronized void stop() {
    running = false;
    if (api != null) {
      api.stop(0);
    }
    if (admin != null) {
      admin.stop(0);
    }
    executor.shutdownNow();
  }

  @Override
  public boolean isRunning() {
    return running;
  }

  /**
   * Stops or resumes listening on the API port. While refusing, connection attempts to the API port
   * fail; the admin API stays available.
   */
  public synchronized void refuseConnections(boolean refuse) {
    if (refuse && api != null) {
      api.stop(0);
      api = null;
    } else if (!refuse && api == null) {
      startApi(apiPort);
    }
  }

  public synchronized boolean refusingConnections() {
    return api == null;
  }

  private void startApi(int port) {
    api = bind(port);
    api.createContext("/", this::handleApi);
    api.start();
    apiPort = api.getAddress().getPort();
  }

  private HttpServer bind(int port) {
    try {
      HttpServer server =
          HttpServer.create(new InetSocketAddress(properties.bindAddress(), port), 64);
      server.setExecutor(executor);
      return server;
    } catch (IOException e) {
      throw new UncheckedIOException("Cannot listen on port " + port, e);
    }
  }

  private void handleApi(HttpExchange exchange) throws IOException {
    try (exchange) {
      String method = exchange.getRequestMethod();
      String path = exchange.getRequestURI().getPath();
      String key = exchange.getRequestHeaders().getFirst("Idempotency-Key");
      Reply reply;
      if ("POST".equals(method) && "/authorizations".equals(path)) {
        reply = engine.submit(Operation.AUTHORIZE, key, body(exchange));
      } else if ("POST".equals(method) && "/captures".equals(path)) {
        reply = engine.submit(Operation.CAPTURE, key, body(exchange));
      } else if ("POST".equals(method) && "/cancels".equals(path)) {
        reply = engine.submit(Operation.CANCEL, key, body(exchange));
      } else if ("POST".equals(method) && "/refunds".equals(path)) {
        reply = engine.submit(Operation.REFUND, key, body(exchange));
      } else if ("GET".equals(method) && path.startsWith("/operations/")) {
        reply = engine.inquire(path.substring("/operations/".length()));
      } else {
        reply = Reply.of(404, "{\"error\":\"not_found\"}");
      }
      send(exchange, reply);
    }
  }

  private void handleAdmin(HttpExchange exchange) throws IOException {
    try (exchange) {
      String method = exchange.getRequestMethod();
      String path = exchange.getRequestURI().getPath();
      try {
        send(exchange, Reply.of(200, admin(method, path, body(exchange))));
      } catch (IllegalArgumentException | DateTimeException | JacksonException e) {
        send(exchange, Reply.of(400, "{\"error\":\"invalid_admin_request\"}"));
      }
    }
  }

  private String admin(String method, String path, String body) {
    switch (method + " " + path) {
      case "GET /admin/settings" -> {
        return json.writeValueAsString(engine.settings());
      }
      case "PUT /admin/settings" -> {
        engine.configure(json.readValue(body, SimulatorSettings.class));
        return json.writeValueAsString(engine.settings());
      }
      case "GET /admin/authorization-validity" -> {
        return "{\"millis\":" + engine.authorizationValidity().toMillis() + "}";
      }
      case "PUT /admin/authorization-validity" -> {
        engine.authorizationValidity(
            Duration.ofMillis(json.readTree(body).path("millis").asLong(0)));
        return "{\"millis\":" + engine.authorizationValidity().toMillis() + "}";
      }
      case "POST /admin/faults" -> {
        JsonNode fault = json.readTree(body);
        engine.script(
            Operation.valueOf(fault.path("operation").asString("")),
            FaultMode.valueOf(fault.path("mode").asString("")),
            fault.path("count").asInt(1));
        return "{}";
      }
      case "GET /admin/callbacks" -> {
        return json.writeValueAsString(callbacks.settings());
      }
      case "PUT /admin/callbacks" -> {
        callbacks.configure(json.readValue(body, CallbackSender.Settings.class));
        return json.writeValueAsString(callbacks.settings());
      }
      case "POST /admin/callbacks/script" -> {
        JsonNode script = json.readTree(body);
        callbacks.script(
            CallbackMode.valueOf(script.path("mode").asString("")), script.path("count").asInt(1));
        return "{}";
      }
      case "POST /admin/callbacks/release" -> {
        callbacks.releaseHeld();
        return "{}";
      }
      case "PUT /admin/settlement-terms" -> {
        JsonNode terms = json.readTree(body);
        List<LocalDate> holidays = new ArrayList<>();
        terms.path("holidays").forEach(h -> holidays.add(LocalDate.parse(h.asString())));
        engine.configureSettlement(
            new SettlementTermsConfig(
                terms.path("currency").asString(""),
                ZoneId.of(terms.path("timeZone").asString("")),
                Set.copyOf(holidays),
                LocalTime.parse(terms.path("cutoffLocalTime").asString("")),
                terms.path("lagBusinessDays").asInt(-1),
                terms.path("feeBps").asInt(-1),
                terms.path("feeFixedMinor").asLong(-1),
                terms.path("chargeRefunds").asBoolean(false)));
        return "{}";
      }
      case "GET /admin/authorizations" -> {
        return json.writeValueAsString(engine.authorizations());
      }
      case "GET /admin/settled-operations" -> {
        return json.writeValueAsString(engine.settledOperations());
      }
      case "POST /admin/settlement-reports" -> {
        return settlementReport(json.readTree(body));
      }
      case "POST /admin/payout-files" -> {
        return payoutStatus(json.readTree(body));
      }
      case "POST /admin/bank-statements" -> {
        return bankStatement(json.readTree(body));
      }
      case "POST /admin/refuse" -> {
        refuseConnections(json.readTree(body).path("refusing").asBoolean(false));
        return "{\"refusing\":" + refusingConnections() + "}";
      }
      case "POST /admin/reset" -> {
        engine.reset();
        refuseConnections(false);
        return "{}";
      }
      case "GET /admin/stats" -> {
        ObjectNode stats = json.createObjectNode();
        ObjectNode received = stats.putObject("received");
        ObjectNode processed = stats.putObject("processed");
        ObjectNode applied = stats.putObject("applied");
        for (Operation op : Operation.values()) {
          received.put(op.name(), engine.received(op));
          processed.put(op.name(), engine.processed(op));
          applied.put(op.name(), engine.applied(op));
        }
        stats.put("replays", engine.replays());
        stats.put("fences", engine.fences());
        stats.put("voidedByFence", engine.voidedByFence());
        stats.put("rejectedAsFenced", engine.rejectedAsFenced());
        ObjectNode sentCallbacks = stats.putObject("callbacks");
        sentCallbacks.put("sent", callbacks.sent());
        sentCallbacks.put("delivered", callbacks.delivered());
        sentCallbacks.put("held", callbacks.heldCount());
        sentCallbacks.put("inFlight", callbacks.inFlight());
        return json.writeValueAsString(stats);
      }
      default -> {
        if ("GET".equals(method) && path.startsWith("/admin/keys/")) {
          String key = path.substring("/admin/keys/".length());
          return json.writeValueAsString(
              Map.of(
                  "received",
                  engine.receivedWithKey(key),
                  "submitted",
                  engine.submittedWithKey(key),
                  "processed",
                  engine.processedWithKey(key),
                  "recorded",
                  engine.hasRecord(key)));
        }
        throw new IllegalArgumentException("unknown admin request");
      }
    }
  }

  private String payoutStatus(JsonNode request) {
    Map<PayoutOutcome, Double> rates = new EnumMap<>(PayoutOutcome.class);
    request
        .path("rates")
        .properties()
        .forEach(e -> rates.put(PayoutOutcome.valueOf(e.getKey()), e.getValue().asDouble()));
    PayoutBank.StatusFile status =
        new PayoutBank()
            .process(request.path("file").asString(""), request.path("seed").asLong(0), rates);
    ObjectNode answer = json.createObjectNode();
    answer.put("lines", status.lines());
    answer.put("statusFileName", status.fileName() + ".csv");
    answer.put("labelsFileName", status.fileName() + ".labels.jsonl");
    answer.put("status", status.csv());
    answer.put("labels", status.labels());
    Path directory = properties.payoutStatusDirectory();
    if (directory != null) {
      try {
        Files.createDirectories(directory);
        Files.writeString(directory.resolve(status.fileName() + ".csv"), status.csv());
        Files.writeString(directory.resolve(status.fileName() + ".labels.jsonl"), status.labels());
      } catch (IOException e) {
        throw new UncheckedIOException("cannot write the payout status file", e);
      }
    }
    return json.writeValueAsString(answer);
  }

  private String bankStatement(JsonNode request) {
    String currency = request.path("currency").asString("");
    LocalDate date = LocalDate.parse(request.path("date").asString(""));
    SettlementTermsConfig terms =
        engine
            .settlementTerms(currency)
            .orElseThrow(() -> new IllegalArgumentException("no settlement terms for " + currency));
    List<BankStatementGenerator.PaidPayout> paid = new ArrayList<>();
    request
        .path("paidPayouts")
        .forEach(p ->
            paid.add(
                new BankStatementGenerator.PaidPayout(
                    UUID.fromString(p.path("payoutId").asString("")),
                    p.path("amountMinor").asLong())));
    JsonNode fee = request.path("fee");
    Map<BankDiscrepancy, Double> rates = new EnumMap<>(BankDiscrepancy.class);
    request
        .path("rates")
        .properties()
        .forEach(e -> rates.put(BankDiscrepancy.valueOf(e.getKey()), e.getValue().asDouble()));
    BankStatementGenerator.Statement statement =
        new BankStatementGenerator()
            .generate(
                request.path("account").asString("SIMBANK-001"),
                currency,
                date,
                request.path("openingMinor").asLong(0),
                BankStatementGenerator.deposits(
                    request.path("integrationCode").asString(""),
                    engine.settledOperations(),
                    terms),
                paid,
                new BankStatementGenerator.AgreedFee(
                    fee.path("descriptionPrefix").asString(""), fee.path("amountMinor").asLong(0)),
                terms,
                request.path("seed").asLong(0),
                rates,
                degradation(request));
    ObjectNode answer = json.createObjectNode();
    answer.put("lines", statement.lines());
    answer.put("closingMinor", statement.closingMinor());
    StatementFormat format = StatementFormat.parse(request.path("format").asString("LLBANKSTMT-1"));
    answer.put("format", format == StatementFormat.CAMT_053 ? "camt.053.001.08" : "LLBANKSTMT-1");
    answer.put(
        "statementFileName",
        statement.fileName() + (format == StatementFormat.CAMT_053 ? ".xml" : ".csv"));
    answer.put("labelsFileName", statement.fileName() + ".labels.jsonl");
    answer.put("statement", statement.content(format));
    answer.put("labels", statement.labels());
    answer.put("degradationLabels", statement.degradations());
    return json.writeValueAsString(answer);
  }

  private static Map<ReferenceDegradation, Double> degradation(JsonNode request) {
    Map<ReferenceDegradation, Double> rates = new EnumMap<>(ReferenceDegradation.class);
    request
        .path("degradation")
        .properties()
        .forEach(e -> rates.put(ReferenceDegradation.valueOf(e.getKey()), e.getValue().asDouble()));
    return rates;
  }

  private String settlementReport(JsonNode request) {
    String currency = request.path("currency").asString("");
    LocalDate date = LocalDate.parse(request.path("settlementDate").asString(""));
    SettlementTermsConfig terms =
        engine
            .settlementTerms(currency)
            .orElseThrow(() -> new IllegalArgumentException("no settlement terms for " + currency));
    String batchReference =
        request
            .path("batchReference")
            .asString("SIM-" + currency + "-" + date.toString().replace("-", ""));
    Map<Discrepancy, Double> rates = new EnumMap<>(Discrepancy.class);
    request
        .path("rates")
        .properties()
        .forEach(e -> rates.put(Discrepancy.valueOf(e.getKey()), e.getValue().asDouble()));
    SettlementReportGenerator.Report report =
        new SettlementReportGenerator()
            .generate(
                engine.settledOperations(),
                terms,
                date,
                batchReference,
                request.path("seed").asLong(0),
                rates,
                degradation(request));
    String baseName = "settlement-" + batchReference;
    ObjectNode answer = json.createObjectNode();
    answer.put("batchReference", report.batchReference());
    answer.put("rows", report.rows());
    answer.put("reportFileName", baseName + ".csv");
    answer.put("labelsFileName", baseName + ".labels.jsonl");
    answer.put("report", report.csv());
    answer.put("labels", report.labels());
    answer.put("degradationLabels", report.degradations());
    Path directory = properties.settlementReportDirectory();
    if (directory != null) {
      try {
        Files.createDirectories(directory);
        Files.writeString(directory.resolve(baseName + ".csv"), report.csv());
        Files.writeString(directory.resolve(baseName + ".labels.jsonl"), report.labels());
        Files.writeString(
            directory.resolve(baseName + ".degradations.jsonl"), report.degradations());
      } catch (IOException e) {
        throw new UncheckedIOException("cannot write the settlement report", e);
      }
      answer.put("writtenTo", directory.toAbsolutePath().toString());
    }
    return json.writeValueAsString(answer);
  }

  private static String body(HttpExchange exchange) throws IOException {
    return new String(exchange.getRequestBody().readAllBytes(), StandardCharsets.UTF_8);
  }

  private static void send(HttpExchange exchange, Reply reply) throws IOException {
    if (reply.drop()) {
      return;
    }
    if (!reply.delay().isZero()) {
      try {
        Thread.sleep(reply.delay());
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        return;
      }
    }
    byte[] bytes = reply.body().getBytes(StandardCharsets.UTF_8);
    exchange.getResponseHeaders().set("Content-Type", "application/json");
    exchange.sendResponseHeaders(reply.status(), bytes.length == 0 ? -1 : bytes.length);
    try (OutputStream out = exchange.getResponseBody()) {
      out.write(bytes);
    }
  }
}
