package com.ledgerline.chaos.env;

import com.ledgerline.outbox.SchemaRegistrar;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.SecureRandom;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Base64;
import java.util.HexFormat;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import tools.jackson.databind.json.JsonMapper;

/**
 * The fault-injection topology: the base Compose file plus the chaos overlay, run under its own
 * project name with its own volumes and host ports. Passwords and keys are generated for each
 * topology and handed to {@code docker compose} as process environment, never written to disk.
 */
public final class ChaosEnvironment {

  public static final String PROJECT = "ledgerline-chaos";
  public static final String RESTORE_CONTAINER = PROJECT + "-restore";
  public static final String APP_1 = "app-1";
  public static final String APP_2 = "app-2";
  public static final String APP_RESTORE = "app-restore";
  public static final String POSTGRES = "postgres";
  public static final String KAFKA = "kafka";
  public static final String SCHEMA_REGISTRY = "schema-registry";
  public static final String SIMULATOR_A = "simulator-a";
  public static final String SIMULATOR_B = "simulator-b";
  public static final String RECEIVER = "webhook-receiver";

  private static final long MIN_DOCKER_MEMORY = 6L * 1024 * 1024 * 1024;
  private static final int MIN_DOCKER_CPUS = 4;
  private static final Duration HEALTHY_TIMEOUT = Duration.ofMinutes(5);
  private static final Pattern TOKEN =
      Pattern.compile("(?m)^Token \\(shown once, store it now\\): (\\S+)");
  private static ChaosEnvironment shared;

  private final Path root;
  private final Map<String, String> ports;
  private final Map<String, String> secrets = new LinkedHashMap<>();
  private final String callbackSecret;
  private boolean started;
  private boolean dirty;

  private ChaosEnvironment(Path root) {
    this.root = root;
    this.ports = readPorts(root.resolve("docker/chaos/chaos.env"));
    SecureRandom random = new SecureRandom();
    secrets.put("POSTGRES_SUPERUSER_PASSWORD", hex(random));
    secrets.put("LEDGERLINE_OWNER_PASSWORD", hex(random));
    secrets.put("LEDGERLINE_APP_PASSWORD", hex(random));
    byte[] key = new byte[32];
    random.nextBytes(key);
    callbackSecret = hex(random);
    secrets.put("CHAOS_APPLICATION_JSON", applicationJson(Base64.getEncoder().encodeToString(key)));
    secrets.put(
        "CHAOS_RESTORE_APPLICATION_JSON",
        restoreApplicationJson(Base64.getEncoder().encodeToString(key)));
  }

  /**
   * The topology shared by every scenario of this JVM, started on first use and removed with its
   * volumes when the JVM exits.
   */
  public static synchronized ChaosEnvironment shared() {
    if (shared == null) {
      ChaosEnvironment environment = new ChaosEnvironment(repositoryRoot());
      Runtime.getRuntime()
          .addShutdownHook(new Thread(environment::destroy, "chaos-topology-removal"));
      shared = environment;
    }
    if (shared.dirty) {
      shared.destroy();
      shared.dirty = false;
    }
    if (!shared.started) {
      shared.start();
    }
    return shared;
  }

  /** Marks the topology unusable for later scenarios, for example after deliberate corruption. */
  public void markDirty() {
    dirty = true;
  }

  public static Path repositoryRoot() {
    String configured = System.getProperty("ledgerline.repository.root");
    Path start = Path.of(configured != null ? configured : "").toAbsolutePath();
    for (Path p = start; p != null; p = p.getParent()) {
      if (Files.exists(p.resolve("docker/chaos/compose.chaos.yaml"))) {
        return p;
      }
    }
    throw new IllegalStateException("cannot find the repository root from " + start);
  }

  /** Fails with an explanation when Docker is missing or has too little memory or CPU. */
  public static void checkResources() {
    Processes.Result info;
    try {
      info =
          Processes.run(
              Path.of("").toAbsolutePath(),
              Map.of(),
              Duration.ofSeconds(30),
              List.of("docker", "info", "--format", "{{.MemTotal}} {{.NCPU}}"));
    } catch (RuntimeException e) {
      throw new IllegalStateException(
          "The fault-injection suite needs Docker with Compose v2; `docker info` could not run: "
              + e.getMessage(),
          e);
    }
    if (info.exitCode() != 0) {
      throw new IllegalStateException(
          "The fault-injection suite needs a running Docker daemon; `docker info` failed:\n"
              + info.output());
    }
    String[] parts = info.output().trim().split("\\s+");
    long memory = Long.parseLong(parts[0]);
    int cpus = Integer.parseInt(parts[1]);
    if (memory < MIN_DOCKER_MEMORY || cpus < MIN_DOCKER_CPUS) {
      throw new IllegalStateException(
          "Insufficient Docker resources for the fault-injection suite: %.1f GiB and %d CPUs available, at least %.1f GiB and %d CPUs required. Raise the Docker memory/CPU allocation and close other containers."
              .formatted(
                  memory / (1024.0 * 1024 * 1024),
                  cpus,
                  MIN_DOCKER_MEMORY / (1024.0 * 1024 * 1024),
                  MIN_DOCKER_CPUS));
    }
  }

  private synchronized void start() {
    checkResources();
    log("starting topology " + PROJECT);
    removeEverything();
    compose(Duration.ofMinutes(20), "build", APP_1, SIMULATOR_A);
    compose(Duration.ofMinutes(5), "up", "-d", "--wait", SCHEMA_REGISTRY);
    registerSchemas();
    compose(Duration.ofMinutes(8), "up", "-d", "--wait");
    started = true;
    log("topology healthy");
  }

  /**
   * Registers the event schemas, retrying for a while: the registry reports healthy before its
   * schemas topic accepts writes, and a registration then times out (error 50002).
   */
  private void registerSchemas() {
    Instant deadline = Instant.now().plus(Duration.ofMinutes(2));
    while (true) {
      try {
        SchemaRegistrar.main(new String[] {schemaRegistryUrl()});
        return;
      } catch (IllegalStateException e) {
        if (Instant.now().isAfter(deadline)) {
          throw e;
        }
        log("schema registration not accepted yet, retrying: " + e.getMessage());
        sleep(Duration.ofSeconds(5));
      }
    }
  }

  /** Stops and removes every container and volume of the topology. */
  public synchronized void destroy() {
    removeEverything();
    started = false;
  }

  /**
   * Removes the project's containers and volumes, including a restore container of the backup drill
   * that would otherwise keep the archive volumes in use, and fails if any volume survives: a WAL
   * archive left from an earlier cluster makes archiving of the new one fail.
   */
  private void removeEverything() {
    docker(Duration.ofMinutes(1), "rm", "-f", "-v", RESTORE_CONTAINER);
    compose(
        Duration.ofMinutes(5),
        "--profile",
        "chaos-ha",
        "--profile",
        "chaos-restore",
        "down",
        "-v",
        "--remove-orphans");
    String left =
        docker(
                Duration.ofMinutes(1),
                "volume",
                "ls",
                "-q",
                "--filter",
                "label=com.docker.compose.project=" + PROJECT)
            .output()
            .trim();
    if (!left.isEmpty()) {
      throw new IllegalStateException(
          "volumes of " + PROJECT + " could not be removed (still in use?): " + left);
    }
  }

  /** Starts the second application instance and waits until it is healthy. */
  public void startSecondInstance() {
    compose(
        Duration.ofMinutes(5),
        "--profile",
        "chaos-ha",
        "up",
        "-d",
        "--wait",
        "--no-recreate",
        APP_2);
  }

  /**
   * Starts an application instance against the restore container of the backup drill, with no
   * relay, consumer, dispatcher or scheduled job, and returns how long it took to become healthy.
   */
  public Duration startRestoredInstance() {
    Instant begin = Instant.now();
    compose(
        Duration.ofMinutes(5),
        "--profile",
        "chaos-restore",
        "up",
        "-d",
        "--wait",
        "--no-deps",
        "--force-recreate",
        APP_RESTORE);
    return Duration.between(begin, Instant.now());
  }

  public void removeRestoredInstance() {
    compose(Duration.ofMinutes(2), "--profile", "chaos-restore", "rm", "-s", "-f", APP_RESTORE);
  }

  public Processes.Result compose(Duration timeout, String... args) {
    List<String> command = new ArrayList<>(List.of("docker", "compose", "-p", PROJECT));
    command.addAll(List.of("-f", "docker/compose.yaml", "-f", "docker/chaos/compose.chaos.yaml"));
    command.addAll(List.of("--env-file", "docker/chaos/chaos.env", "--profile", "chaos"));
    command.addAll(List.of(args));
    return Processes.run(root, secrets, timeout, command).requireSuccess(command);
  }

  public Processes.Result docker(Duration timeout, String... args) {
    List<String> command = new ArrayList<>(List.of("docker"));
    command.addAll(List.of(args));
    return Processes.run(root, Map.of(), timeout, command);
  }

  public static String container(String service) {
    return PROJECT + "-" + service + "-1";
  }

  /** Sends SIGKILL to a service's container: no shutdown hooks, no graceful close. */
  public void kill(String service) {
    log("SIGKILL " + service);
    List<String> command = List.of("docker", "kill", "--signal=KILL", container(service));
    Processes.run(root, Map.of(), Duration.ofSeconds(60), command).requireSuccess(command);
  }

  /** Stops a service with SIGTERM and a grace period. */
  public void stopGracefully(String service) {
    log("graceful stop " + service);
    List<String> command = List.of("docker", "stop", "--time", "30", container(service));
    Processes.run(root, Map.of(), Duration.ofSeconds(90), command).requireSuccess(command);
  }

  /** Starts a stopped or killed service's container again and waits until it is healthy. */
  public Duration restart(String service) {
    Instant begin = Instant.now();
    log("start " + service);
    List<String> command = List.of("docker", "start", container(service));
    Processes.run(root, Map.of(), Duration.ofSeconds(60), command).requireSuccess(command);
    awaitHealthy(service);
    Duration took = Duration.between(begin, Instant.now());
    log(service + " healthy after " + took.toMillis() + " ms");
    return took;
  }

  public void awaitHealthy(String service) {
    Instant deadline = Instant.now().plus(HEALTHY_TIMEOUT);
    while (Instant.now().isBefore(deadline)) {
      Processes.Result state =
          docker(
              Duration.ofSeconds(30),
              "inspect",
              "-f",
              "{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}",
              container(service));
      String s = state.output().trim();
      if (s.endsWith("healthy") && !s.endsWith("unhealthy") || s.equals("running none")) {
        return;
      }
      if (s.startsWith("exited") || s.startsWith("dead")) {
        throw new IllegalStateException(
            service
                + " exited while starting:\n"
                + docker(Duration.ofSeconds(30), "logs", "--tail", "60", container(service))
                    .output());
      }
      sleep(Duration.ofSeconds(2));
    }
    throw new IllegalStateException(service + " not healthy within " + HEALTHY_TIMEOUT);
  }

  /** Every API token the instance printed at its starts, oldest first. */
  public List<String> tokens(String service) {
    String logs = docker(Duration.ofSeconds(30), "logs", container(service)).output();
    List<String> tokens = new ArrayList<>();
    Matcher m = TOKEN.matcher(logs);
    while (m.find()) {
      tokens.add(m.group(1));
    }
    return tokens;
  }

  /**
   * Waits until the instance has printed at least {@code count} tokens and returns them. The token
   * is printed by a startup runner that may finish after the health check first passes.
   */
  public List<String> awaitTokens(String service, int count) {
    Instant deadline = Instant.now().plus(Duration.ofSeconds(90));
    List<String> tokens = tokens(service);
    while (tokens.size() < count && Instant.now().isBefore(deadline)) {
      sleep(Duration.ofSeconds(1));
      tokens = tokens(service);
    }
    if (tokens.size() < count) {
      throw new IllegalStateException(
          service + " printed " + tokens.size() + " API tokens, expected " + count);
    }
    return tokens;
  }

  public String appUrl(String service) {
    return "http://localhost:"
        + ports.get(
            switch (service) {
              case APP_2 -> "APP_2_HOST_PORT";
              case APP_RESTORE -> "APP_RESTORE_HOST_PORT";
              default -> "APP_1_HOST_PORT";
            });
  }

  public String simulatorAdminUrl(String service) {
    return "http://localhost:"
        + ports.get(
            SIMULATOR_B.equals(service)
                ? "SIMULATOR_B_ADMIN_HOST_PORT"
                : "SIMULATOR_A_ADMIN_HOST_PORT");
  }

  public String receiverUrl() {
    return "http://localhost:" + ports.get("WEBHOOK_RECEIVER_HOST_PORT");
  }

  public String toxiproxyUrl() {
    return "http://localhost:" + ports.get("TOXIPROXY_API_HOST_PORT");
  }

  public String kafkaBootstrap() {
    return "localhost:" + ports.get("KAFKA_HOST_PORT");
  }

  public String schemaRegistryUrl() {
    return "http://localhost:" + ports.get("SCHEMA_REGISTRY_HOST_PORT");
  }

  public String jdbcUrl() {
    return "jdbc:postgresql://localhost:" + ports.get("POSTGRES_HOST_PORT") + "/ledgerline";
  }

  public String superuserPassword() {
    return secrets.get("POSTGRES_SUPERUSER_PASSWORD");
  }

  public String callbackSecret() {
    return callbackSecret;
  }

  public Path root() {
    return root;
  }

  public Path reportDirectory() {
    Path dir = root.resolve("ledger-service/build/chaos-reports");
    try {
      Files.createDirectories(dir);
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
    return dir;
  }

  /**
   * Configuration of an instance started against a restored database: it serves the API and the
   * verifier but runs no relay, consumer, dispatcher or scheduled job, so it neither publishes,
   * consumes (which would move the shared consumer offsets) nor changes the restored state.
   */
  private String restoreApplicationJson(String webhookKey) {
    Map<String, Object> ledgerline = applicationSettings(webhookKey);
    Map<String, Object> off = Map.of("enabled", false);
    ledgerline.put("events", Map.of("relay", off, "consumers", off));
    ledgerline.put(
        "webhooks",
        new LinkedHashMap<>(
            Map.of(
                "encryption-keys",
                Map.of("chaos", webhookKey),
                "active-key-id",
                "chaos",
                "dispatcher",
                off)));
    ledgerline.put(
        "payments",
        Map.of(
            "jobs",
            off,
            "callbacks",
            Map.of("secrets", Map.of("SIM-A", callbackSecret, "SIM-B", callbackSecret))));
    ledgerline.put("holds", Map.of("expiry", off));
    ledgerline.put("approvals", Map.of("expiry", off));
    ledgerline.put("verification", Map.of("schedule", off));
    ledgerline.put("reconciliation", Map.of("poller", off));
    return JsonMapper.builder().build().writeValueAsString(Map.of("ledgerline", ledgerline));
  }

  private String applicationJson(String webhookKey) {
    return JsonMapper.builder()
        .build()
        .writeValueAsString(Map.of("ledgerline", applicationSettings(webhookKey)));
  }

  private Map<String, Object> applicationSettings(String webhookKey) {
    Map<String, Object> webhooks = new LinkedHashMap<>();
    webhooks.put("encryption-keys", Map.of("chaos", webhookKey));
    webhooks.put("active-key-id", "chaos");
    webhooks.put("http-allowlist", List.of("toxiproxy"));
    webhooks.put("retry-delays", List.of("2s", "4s", "8s", "15s", "30s", "60s", "60s", "60s"));
    webhooks.put("retry-jitter", 0.0);
    webhooks.put("lease", "20s");
    webhooks.put("connect-timeout", "2s");
    webhooks.put("request-timeout", "6s");
    Map<String, Object> ledgerline = new LinkedHashMap<>();
    ledgerline.put("webhooks", webhooks);
    ledgerline.put(
        "payments",
        Map.of(
            "callbacks",
            Map.of("secrets", Map.of("SIM-A", callbackSecret, "SIM-B", callbackSecret))));
    ledgerline.put("settlement", Map.of("scheduler", Map.of("enabled", false)));
    ledgerline.put("payouts", Map.of("scheduler", Map.of("enabled", false)));
    return ledgerline;
  }

  private static Map<String, String> readPorts(Path file) {
    try {
      Map<String, String> ports = new LinkedHashMap<>();
      for (String line : Files.readAllLines(file)) {
        String t = line.strip();
        if (!t.isEmpty() && !t.startsWith("#") && t.contains("=")) {
          ports.put(t.substring(0, t.indexOf('=')), t.substring(t.indexOf('=') + 1));
        }
      }
      return ports;
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }

  private static String hex(SecureRandom random) {
    byte[] b = new byte[16];
    random.nextBytes(b);
    return HexFormat.of().formatHex(b);
  }

  public static void sleep(Duration d) {
    try {
      Thread.sleep(d.toMillis());
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IllegalStateException(e);
    }
  }

  public static void log(String message) {
    System.out.println("[chaos " + Instant.now() + "] " + message);
  }
}
