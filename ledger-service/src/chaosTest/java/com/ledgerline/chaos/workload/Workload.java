package com.ledgerline.chaos.workload;

import com.ledgerline.chaos.api.HttpJson;
import com.ledgerline.chaos.api.HttpJson.Response;
import com.ledgerline.chaos.api.LedgerlineClient;
import com.ledgerline.chaos.env.ChaosEnvironment;
import java.nio.charset.StandardCharsets;
import java.time.DayOfWeek;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.time.ZonedDateTime;
import java.time.format.DateTimeFormatter;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.TreeMap;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import tools.jackson.databind.JsonNode;

/**
 * Seeded workload across the platform: postings, card payments with automatic and manual capture,
 * cancels, wallet payments, partial refunds, FX conversions and holds, followed on demand by a
 * settlement, payout and reconciliation cycle. Every financially effective request carries an
 * idempotency key derived from the seed and is retried with that key until its outcome is definite.
 */
public final class Workload {

  public static final String CURRENCY = "USD";
  public static final String[] INTEGRATIONS = {"SIM-A", "SIM-B"};
  private static final Map<String, String> PROCESSOR_URLS =
      Map.of("SIM-A", "http://toxiproxy:18090", "SIM-B", "http://toxiproxy:18092");
  private static final List<String> WEBHOOK_EVENTS =
      List.of(
          "payment.authorized",
          "payment.captured",
          "payment.canceled",
          "payment.refunded",
          "payment.partially_refunded",
          "refund.succeeded",
          "payout.created",
          "payout.paid");

  private final LedgerlineClient client;
  private final Map<String, HttpJson> simulators;
  private final String callbackSecret;
  private final long seed;
  private final String run;
  private final Random random;
  private final AtomicInteger sequence = new AtomicInteger();
  private final List<Operation> operations = Collections.synchronizedList(new ArrayList<>());
  private final ConcurrentLinkedQueue<CapturedPayment> captured = new ConcurrentLinkedQueue<>();
  private Fixture fixture;
  private volatile Mix mix = Mix.DEFAULT;

  /** The ledger and resources one workload runs against. */
  public record Fixture(
      String ledgerId,
      Map<String, String> accounts,
      String merchantId,
      String webhookEndpointId,
      String calendarCode,
      ZoneId zone) {}

  /** A captured card payment that later operations may refund. */
  public record CapturedPayment(String paymentId, long capturedMinor) {}

  /** Relative weights of the operation kinds a step chooses from. */
  public record Mix(
      int postings,
      int automaticCardPayments,
      int manualCardPayments,
      int walletPayments,
      int refunds,
      int fxConversions,
      int holds) {

    public static final Mix DEFAULT = new Mix(15, 25, 15, 10, 15, 8, 12);

    public Mix {
      if (postings < 0
          || automaticCardPayments < 0
          || manualCardPayments < 0
          || walletPayments < 0
          || refunds < 0
          || fxConversions < 0
          || holds < 0) {
        throw new IllegalArgumentException("weights must not be negative");
      }
      if (postings
              + automaticCardPayments
              + manualCardPayments
              + walletPayments
              + refunds
              + fxConversions
              + holds
          == 0) {
        throw new IllegalArgumentException("at least one weight must be positive");
      }
    }

    int total() {
      return postings
          + automaticCardPayments
          + manualCardPayments
          + walletPayments
          + refunds
          + fxConversions
          + holds;
    }
  }

  /** What one settlement, payout and reconciliation cycle did. */
  public record CycleResult(
      LocalDate settlementDate,
      Map<String, Integer> settlementJobStatus,
      List<String> inboundFiles,
      String payoutFileId,
      List<String> notes) {}

  public Workload(
      LedgerlineClient client, Map<String, HttpJson> simulators, String callbackSecret, long seed) {
    this.client = client;
    this.simulators = simulators;
    this.callbackSecret = callbackSecret;
    this.seed = seed;
    this.run = Long.toHexString(seed) + "-" + Long.toHexString(System.nanoTime() & 0xffffffL);
    this.random = new Random(seed);
  }

  public Fixture fixture() {
    return fixture;
  }

  /** Sets the operation mix for later steps; {@link Mix#DEFAULT} until changed. */
  public Workload withMix(Mix newMix) {
    this.mix = newMix;
    return this;
  }

  /**
   * Sets how long each processor simulator waits before sending a callback. A delay longer than the
   * response latency keeps attempts in flight, because otherwise the callback, which does not pass
   * through Toxiproxy, records the outcome before the delayed response arrives.
   */
  public void callbackDelay(long millis) {
    for (String code : INTEGRATIONS) {
      configureCallbacks(code, millis);
    }
  }

  /** The processor idempotency keys among {@code keys} that some simulator has processed. */
  public List<String> processedByAProcessor(List<String> keys) {
    List<String> processed = new ArrayList<>();
    for (String key : keys) {
      for (HttpJson simulator : simulators.values()) {
        Response r = simulator.get("/admin/keys/" + key);
        if (r.ok() && r.path("processed").asLong() > 0) {
          processed.add(key);
          break;
        }
      }
    }
    return processed;
  }

  private void configureCallbacks(String code, long delayMillis) {
    simulators
        .get(code)
        .put(
            "/admin/callbacks",
            Map.of(
                "enabled",
                true,
                "url",
                "http://app-1:8080/v1/processor-callbacks/" + code,
                "secret",
                callbackSecret,
                "delayMillis",
                delayMillis))
        .require(200);
  }

  public List<Operation> operations() {
    synchronized (operations) {
      return List.copyOf(operations);
    }
  }

  /** Creates the ledger, processors, merchant, webhook endpoint, calendar and settlement terms. */
  public Fixture setUp() {
    Response ledger =
        client
            .post("/v1/ledgers", Map.of("name", "chaos-" + run, "currency", CURRENCY))
            .require(201);
    String ledgerId = ledger.path("id").asString();
    Map<String, String> accounts = new TreeMap<>();
    ledger
        .path("accounts")
        .forEach(a -> accounts.put(a.path("code").asString(), a.path("id").asString()));
    accounts.put(
        "FX_POSITION_EUR",
        account(ledgerId, "FX_POSITION_EUR", "ASSET", "DEBIT", "EUR", true, "FX_POSITION"));
    accounts.put(
        "WALLET_EUR", account(ledgerId, "WALLET_EUR", "LIABILITY", "CREDIT", "EUR", false, null));
    for (int i = 0; i < INTEGRATIONS.length; i++) {
      String code = INTEGRATIONS[i];
      client
          .post(
              "/v1/processor-integrations",
              Map.of("code", code, "baseUrl", PROCESSOR_URLS.get(code), "enabled", true))
          .require(201, 409);
      client
          .post(
              "/v1/ledgers/" + ledgerId + "/processors",
              Map.of("integrationCode", code, "currency", CURRENCY, "priority", i, "enabled", true))
          .require(201);
      configureCallbacks(code, 0);
    }
    String merchantId =
        client
            .post(
                "/v1/ledgers/" + ledgerId + "/merchants",
                Map.of(
                    "code",
                    "M-" + run.toUpperCase(),
                    "name",
                    "Chaos merchant",
                    "currency",
                    CURRENCY,
                    "feeBps",
                    250,
                    "feeFixed",
                    money(30)))
            .require(201)
            .path("id")
            .asString();
    String endpointId =
        client
            .postKeyed(
                "/v1/merchants/" + merchantId + "/webhook-endpoints",
                Map.of("url", "http://toxiproxy:19000/hooks", "enabledEvents", WEBHOOK_EVENTS),
                key("endpoint"))
            .require(201)
            .path("endpoint")
            .path("id")
            .asString();
    ZoneId zone = businessDayZone(Instant.now());
    String calendarCode = "CHAOS-" + run.toUpperCase().replaceAll("[^A-Z0-9]", "");
    client
        .post("/v1/business-calendars", Map.of("code", calendarCode, "timeZone", zone.getId()))
        .require(201);
    fixture = new Fixture(ledgerId, accounts, merchantId, endpointId, calendarCode, zone);
    configureSettlement(LocalTime.of(23, 59));
    client
        .put(
            "/v1/merchants/" + merchantId + "/payout-settings",
            Map.of(
                "schedule",
                "DAILY",
                "calendarCode",
                calendarCode,
                "payoutLagBusinessDays",
                0,
                "minimumPayout",
                money(100),
                "destinationToken",
                "dtok_chaos"
                    + String.format("%019d", Math.floorMod(seed, 1_000_000_000_000_000_000L)),
                "destinationLast4",
                "4242",
                "payoutsEnabled",
                true,
                "walletHoldBusinessDays",
                0))
        .require(200);
    post(
        "FUNDING",
        "/v1/ledgers/" + ledgerId + "/transactions",
        transfer("BANK_CASH", "CUSTOMER_WALLETS", 5_000_000, "wallet funding"));
    ChaosEnvironment.log(
        "fixture ledger=" + ledgerId + " zone=" + zone + " calendar=" + calendarCode);
    return fixture;
  }

  /**
   * Runs {@code count} randomly chosen operations on {@code threads} threads. Operations whose
   * outcome stays unknown after a few tries are left for {@link #drain}.
   */
  public void run(int count, int threads) {
    List<Long> seeds = new ArrayList<>();
    for (int i = 0; i < count; i++) {
      seeds.add(random.nextLong());
    }
    ExecutorService pool = Executors.newFixedThreadPool(threads);
    try {
      List<Future<?>> futures = new ArrayList<>();
      for (long s : seeds) {
        futures.add(pool.submit(() -> step(new Random(s))));
      }
      for (Future<?> f : futures) {
        f.get();
      }
    } catch (Exception e) {
      throw new IllegalStateException("workload failed", e);
    } finally {
      pool.shutdownNow();
    }
  }

  /** Runs operations on {@code threads} threads until {@code stop} returns true. */
  public int runUntil(java.util.function.BooleanSupplier stop, int threads) {
    AtomicInteger done = new AtomicInteger();
    ExecutorService pool = Executors.newFixedThreadPool(threads);
    try {
      List<Future<?>> futures = new ArrayList<>();
      for (int t = 0; t < threads; t++) {
        long s = random.nextLong();
        futures.add(
            pool.submit(() -> {
              Random r = new Random(s);
              while (!stop.getAsBoolean()) {
                step(new Random(r.nextLong()));
                done.incrementAndGet();
              }
            }));
      }
      for (Future<?> f : futures) {
        f.get();
      }
    } catch (Exception e) {
      throw new IllegalStateException("workload failed", e);
    } finally {
      pool.shutdownNow();
    }
    return done.get();
  }

  /**
   * Starts operations at {@code perSecond} for {@code duration}, on at most {@code threads}
   * threads. Each operation has a start slot; when all threads are busy, slots are taken late
   * rather than skipped.
   *
   * @return the number of operations run
   */
  public int runAtRate(double perSecond, Duration duration, int threads) {
    if (perSecond <= 0) {
      throw new IllegalArgumentException("rate must be positive");
    }
    long intervalNanos = (long) (1_000_000_000L / perSecond);
    long start = System.nanoTime();
    long end = start + duration.toNanos();
    AtomicLong slots = new AtomicLong();
    AtomicInteger done = new AtomicInteger();
    ExecutorService pool = Executors.newFixedThreadPool(threads);
    try {
      List<Future<?>> futures = new ArrayList<>();
      for (int t = 0; t < threads; t++) {
        long s = random.nextLong();
        futures.add(
            pool.submit(() -> {
              Random r = new Random(s);
              while (true) {
                long slot = start + slots.getAndIncrement() * intervalNanos;
                if (slot >= end) {
                  return;
                }
                long wait = slot - System.nanoTime();
                if (wait > 0) {
                  ChaosEnvironment.sleep(Duration.ofNanos(wait));
                }
                step(new Random(r.nextLong()));
                done.incrementAndGet();
              }
            }));
      }
      for (Future<?> f : futures) {
        f.get();
      }
    } catch (Exception e) {
      throw new IllegalStateException("workload failed", e);
    } finally {
      pool.shutdownNow();
    }
    return done.get();
  }

  /**
   * Re-sends every operation whose outcome is unknown, with its original key, until all are
   * definite or the timeout passes.
   *
   * @return the operations still not definite
   */
  public List<Operation> drain(Duration timeout) {
    Instant deadline = Instant.now().plus(timeout);
    List<Operation> pending = pending();
    while (!pending.isEmpty() && Instant.now().isBefore(deadline)) {
      for (Operation op : pending) {
        op.execute(client, 1, Duration.ZERO);
      }
      pending = pending();
      if (!pending.isEmpty()) {
        ChaosEnvironment.sleep(Duration.ofSeconds(2));
      }
    }
    return pending;
  }

  public List<Operation> pending() {
    return operations().stream().filter(op -> !op.definite()).toList();
  }

  private void step(Random r) {
    Mix m = mix;
    int pick = r.nextInt(m.total());
    int bound = m.postings();
    if (pick < bound) {
      posting(r);
    } else if (pick < (bound += m.automaticCardPayments())) {
      cardPayment(r, "AUTOMATIC");
    } else if (pick < (bound += m.manualCardPayments())) {
      cardPayment(r, "MANUAL");
    } else if (pick < (bound += m.walletPayments())) {
      walletPayment(r);
    } else if (pick < (bound += m.refunds())) {
      refund(r);
    } else if (pick < bound + m.fxConversions()) {
      fx(r);
    } else {
      hold(r);
    }
  }

  public void posting(Random r) {
    post(
        "POSTING",
        "/v1/ledgers/" + fixture.ledgerId() + "/transactions",
        transfer("BANK_CASH", "SUSPENSE", 100 + r.nextInt(50_000), "chaos transfer"));
  }

  public String cardPayment(Random r, String captureMode) {
    long amount = 500 + r.nextInt(19_500);
    Operation create =
        post(
            "PAYMENT_CARD_" + captureMode,
            "/v1/payments",
            Map.of(
                "merchantId",
                fixture.merchantId(),
                "amount",
                money(amount),
                "method",
                "CARD",
                "cardToken",
                "tok_chaos_" + Integer.toHexString(r.nextInt()),
                "captureMode",
                captureMode));
    if (!create.succeeded()) {
      return null;
    }
    JsonNode payment = create.last().body();
    String id = payment.path("id").asString();
    String status = payment.path("status").asString();
    if ("CAPTURED".equals(status)) {
      captured.add(new CapturedPayment(id, amount));
    } else if ("MANUAL".equals(captureMode) && "AUTHORIZED".equals(status)) {
      if (r.nextInt(5) == 0) {
        post("PAYMENT_CANCEL", "/v1/payments/" + id + "/cancel", null);
      } else {
        long capture =
            r.nextBoolean() ? amount : Math.max(1, amount - r.nextInt((int) amount / 2 + 1));
        Operation op =
            post(
                "PAYMENT_CAPTURE",
                "/v1/payments/" + id + "/capture",
                Map.of("amount", money(capture)));
        if (op.succeeded() && "CAPTURED".equals(op.last().path("status").asString())) {
          captured.add(new CapturedPayment(id, capture));
        }
      }
    }
    return id;
  }

  public void walletPayment(Random r) {
    post(
        "PAYMENT_WALLET",
        "/v1/payments",
        Map.of(
            "merchantId", fixture.merchantId(),
            "amount", money(100 + r.nextInt(5_000)),
            "method", "WALLET",
            "walletAccountId", fixture.accounts().get("CUSTOMER_WALLETS"),
            "captureMode", "AUTOMATIC"));
  }

  public void refund(Random r) {
    CapturedPayment p = captured.poll();
    if (p == null) {
      posting(r);
      return;
    }
    long amount = Math.max(1, p.capturedMinor() * (5 + r.nextInt(25)) / 100);
    post(
        "REFUND",
        "/v1/payments/" + p.paymentId() + "/refunds",
        Map.of("amount", money(amount), "reason", "chaos refund"));
    if (r.nextBoolean()) {
      captured.add(p);
    }
  }

  public void fx(Random r) {
    post(
        "FX",
        "/v1/ledgers/" + fixture.ledgerId() + "/fx-conversions",
        Map.of(
            "sourceAccountId",
            fixture.accounts().get("CUSTOMER_WALLETS"),
            "targetAccountId",
            fixture.accounts().get("WALLET_EUR"),
            "sourceAmount",
            money(100 + r.nextInt(2_000)),
            "rate",
            "0.9234",
            "rateSource",
            "chaos",
            "quoteReference",
            "q-" + Integer.toHexString(r.nextInt())));
  }

  public void hold(Random r) {
    long amount = 100 + r.nextInt(3_000);
    Operation create =
        post(
            "HOLD",
            "/v1/ledgers/" + fixture.ledgerId() + "/holds",
            Map.of(
                "sourceAccountId", fixture.accounts().get("CUSTOMER_WALLETS"),
                "destinationAccountId", fixture.accounts().get("MERCHANT_PAYABLE"),
                "amount", money(amount),
                "expiresAt",
                    Instant.now()
                        .plus(Duration.ofHours(1))
                        .truncatedTo(ChronoUnit.SECONDS)
                        .toString()));
    if (!create.succeeded()) {
      return;
    }
    String id = create.last().path("id").asString();
    if (r.nextInt(3) == 0) {
      post("HOLD_RELEASE", "/v1/holds/" + id + "/release", Map.of());
    } else {
      post(
          "HOLD_CAPTURE",
          "/v1/holds/" + id + "/capture",
          Map.of("amount", money(Math.max(1, amount / 2))));
    }
  }

  /**
   * Moves the cutoff to the next minute, waits until it passes, then runs settlement for both
   * integrations, ingests the simulated settlement reports, assembles and files payouts, applies
   * the simulated bank's payout status file and ingests a bank statement.
   */
  public CycleResult settlementCycle() {
    LocalDate date = closeTradeDay();
    Map<String, Integer> jobs = new LinkedHashMap<>();
    List<String> files = new ArrayList<>();
    List<String> notes = new ArrayList<>();
    for (String code : INTEGRATIONS) {
      jobs.put(code, settle(code, date).status());
    }
    for (String code : INTEGRATIONS) {
      Response report =
          simulators
              .get(code)
              .post(
                  "/admin/settlement-reports",
                  Map.of(
                      "currency",
                      CURRENCY,
                      "settlementDate",
                      date.toString(),
                      "seed",
                      seed,
                      "rates",
                      Map.of()))
              .require(200);
      files.add(
          ingest(
              "SETTLEMENT_REPORT",
              code,
              report.path("reportFileName").asString(),
              report.path("report").asString()));
    }
    String payoutFileId = payouts(notes, files, date);
    return new CycleResult(date, jobs, files, payoutFileId, notes);
  }

  /** Sets the cutoff to the next whole minute, waits until it has passed, and returns the date. */
  public LocalDate closeTradeDay() {
    ZonedDateTime local = ZonedDateTime.now(fixture.zone());
    ZonedDateTime cutoff = local.truncatedTo(ChronoUnit.MINUTES).plusMinutes(2);
    if (!cutoff.toLocalDate().equals(local.toLocalDate())) {
      throw new IllegalStateException("cutoff would pass midnight in " + fixture.zone());
    }
    configureSettlement(cutoff.toLocalTime());
    Duration wait = Duration.between(Instant.now(), cutoff.toInstant()).plusSeconds(2);
    ChaosEnvironment.log("waiting " + wait.toSeconds() + " s for the settlement cutoff " + cutoff);
    ChaosEnvironment.sleep(wait);
    return local.toLocalDate();
  }

  /** Launches the settlement job of one integration and the fixture's ledger. */
  public Response settle(String integration, LocalDate date) {
    return client.post(
        "/v1/settlement-jobs",
        Map.of(
            "integration",
            integration,
            "ledgerId",
            fixture.ledgerId(),
            "currency",
            CURRENCY,
            "settlementDate",
            date.toString()));
  }

  private String payouts(List<String> notes, List<String> files, LocalDate settlementDate) {
    LocalDate payoutDate = LocalDate.now(ZoneOffset.UTC);
    Response assembly = payoutJob("ASSEMBLY", payoutDate);
    notes.add("payout assembly " + payoutDate + " -> " + outcome(assembly));
    Response file = payoutJob("FILE", payoutDate);
    notes.add("payout file -> " + outcome(file));
    List<Map<String, Object>> paid = new ArrayList<>();
    String payoutFileId = null;
    if (file.ok()
        && !file.path("payoutFileId").isNull()
        && !file.path("payoutFileId").isMissingNode()) {
      payoutFileId = file.path("payoutFileId").asString();
      String instructions = client.getText("/v1/payout-files/" + payoutFileId);
      Response status =
          simulators
              .get("SIM-A")
              .post(
                  "/admin/payout-files",
                  Map.of("file", instructions, "seed", seed, "rates", Map.of()))
              .require(200);
      files.add(
          ingest(
              "PAYOUT_STATUS",
              "SIMBANK",
              status.path("statusFileName").asString(),
              status.path("status").asString()));
      Response list =
          client
              .get("/v1/ledgers/" + fixture.ledgerId() + "/payouts?status=PAID&limit=200")
              .require(200);
      list.path("payouts")
          .forEach(p ->
              paid.add(
                  Map.of(
                      "payoutId", p.path("id").asString(),
                      "amountMinor", minor(p.path("amount").path("amount").asString()))));
    }
    Response statement =
        simulators
            .get("SIM-A")
            .post(
                "/admin/bank-statements",
                Map.of(
                    "account",
                    "SIMBANK-001",
                    "currency",
                    CURRENCY,
                    "date",
                    settlementDate.toString(),
                    "openingMinor",
                    0,
                    "integrationCode",
                    "SIM-A",
                    "paidPayouts",
                    paid,
                    "fee",
                    Map.of("descriptionPrefix", "", "amountMinor", 0),
                    "seed",
                    seed,
                    "rates",
                    Map.of(),
                    "format",
                    "LLBANKSTMT-1"))
            .require(200);
    files.add(
        ingest(
            "BANK_STATEMENT",
            "SIMBANK",
            statement.path("statementFileName").asString(),
            statement.path("statement").asString()));
    return payoutFileId;
  }

  public Response payoutJob(String job, LocalDate payoutDate) {
    return client.post(
        "/v1/payout-jobs",
        Map.of(
            "job",
            job,
            "ledgerId",
            fixture.ledgerId(),
            "currency",
            CURRENCY,
            "payoutDate",
            payoutDate.toString()));
  }

  /** Uploads one inbound file and returns its id and final status. */
  public String ingest(String kind, String source, String fileName, String content) {
    Response r =
        client.upload(
            fixture.ledgerId(), kind, source, fileName, content.getBytes(StandardCharsets.UTF_8));
    r.require(200, 201);
    return r.path("id").asString() + ":" + kind + ":" + r.path("status").asString();
  }

  private void configureSettlement(LocalTime cutoff) {
    String time = cutoff.format(DateTimeFormatter.ofPattern("HH:mm"));
    for (String code : INTEGRATIONS) {
      client
          .put(
              "/v1/processor-integrations/" + code + "/settlement-terms/" + CURRENCY,
              Map.of(
                  "calendar",
                  fixture.calendarCode(),
                  "cutoffLocalTime",
                  time,
                  "settlementLagBusinessDays",
                  0))
          .require(200);
      client
          .put(
              "/v1/processor-integrations/" + code + "/fee-schedules/" + CURRENCY,
              Map.of("feeBps", 200, "feeFixed", money(10), "refundFeePolicy", "NONE"))
          .require(200);
      Map<String, Object> terms = new LinkedHashMap<>();
      terms.put("currency", CURRENCY);
      terms.put("timeZone", fixture.zone().getId());
      terms.put("holidays", List.of());
      terms.put("cutoffLocalTime", time);
      terms.put("lagBusinessDays", 0);
      terms.put("feeBps", 200);
      terms.put("feeFixedMinor", 10);
      terms.put("chargeRefunds", false);
      simulators.get(code).put("/admin/settlement-terms", terms).require(200);
    }
  }

  /**
   * A fixed-offset region zone (Etc/GMT-N, which PostgreSQL also knows) in which it is now a
   * weekday between 01:00 and 20:00, so that a cutoff minutes ahead stays on the same business day.
   */
  static ZoneId businessDayZone(Instant now) {
    for (int distance = 0; distance <= 14; distance++) {
      for (int sign : new int[] {1, -1}) {
        int hours = sign * distance;
        if (hours < -12 || hours > 14) {
          continue;
        }
        ZoneId offset =
            ZoneId.of(
                hours == 0 ? "Etc/UTC" : "Etc/GMT" + (hours > 0 ? "-" : "+") + Math.abs(hours));
        ZonedDateTime local = now.atZone(offset);
        boolean weekday =
            local.getDayOfWeek() != DayOfWeek.SATURDAY && local.getDayOfWeek() != DayOfWeek.SUNDAY;
        if (weekday && local.getHour() >= 1 && local.getHour() < 20) {
          return offset;
        }
      }
    }
    throw new IllegalStateException("no zone has a business day at " + now);
  }

  private String account(
      String ledgerId,
      String code,
      String type,
      String normal,
      String currency,
      boolean negative,
      String role) {
    Map<String, Object> body = new LinkedHashMap<>();
    body.put("code", code);
    body.put("name", code);
    body.put("type", type);
    body.put("normalBalance", normal);
    body.put("currency", currency);
    body.put("allowNegative", negative);
    body.put("systemRole", role);
    return client
        .post("/v1/ledgers/" + ledgerId + "/accounts", body)
        .require(201)
        .path("id")
        .asString();
  }

  private Map<String, Object> transfer(
      String debit, String credit, long amount, String description) {
    return Map.of(
        "description",
        description,
        "entries",
        List.of(
            Map.of(
                "accountId",
                fixture.accounts().get(debit),
                "direction",
                "DEBIT",
                "amount",
                money(amount)),
            Map.of(
                "accountId",
                fixture.accounts().get(credit),
                "direction",
                "CREDIT",
                "amount",
                money(amount))));
  }

  private Operation post(String kind, String path, Object body) {
    Operation op = new Operation(kind, "POST", path, body, key(kind.toLowerCase()));
    operations.add(op);
    op.execute(client, 3, Duration.ofMillis(700));
    return op;
  }

  private String key(String kind) {
    return "chaos-" + run + "-" + kind + "-" + sequence.incrementAndGet();
  }

  public static Map<String, String> money(long minor) {
    return Map.of("amount", "%d.%02d".formatted(minor / 100, minor % 100), "currency", CURRENCY);
  }

  static long minor(String decimal) {
    return new java.math.BigDecimal(decimal).movePointRight(2).longValueExact();
  }

  private static String outcome(Response r) {
    String detail =
        r.ok()
            ? r.path("status").asString("")
            : r.path("code").asString("") + ": " + r.path("detail").asString("");
    return r.status() + " " + detail;
  }

  /** Counts of operations by kind and outcome, for reports. */
  public Map<String, Map<String, Integer>> summary() {
    Map<String, Map<String, Integer>> out = new TreeMap<>();
    for (Operation op : operations()) {
      String outcome =
          !op.definite()
              ? "unknown"
              : op.last().status() == 0 ? "no-response" : String.valueOf(op.last().status());
      out.computeIfAbsent(op.kind(), k -> new TreeMap<>()).merge(outcome, 1, Integer::sum);
    }
    return out;
  }

  /** How many operations needed more than one attempt before their outcome was definite. */
  public long retried() {
    return operations().stream().filter(op -> op.attempts() > 1).count();
  }
}
