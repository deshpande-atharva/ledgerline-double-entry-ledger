package com.ledgerline.events;

import com.github.dockerjava.api.DockerClient;
import com.ledgerline.outbox.SchemaRegistrar;
import io.confluent.kafka.schemaregistry.client.CachedSchemaRegistryClient;
import io.confluent.kafka.schemaregistry.client.SchemaRegistryClient;
import java.time.Duration;
import org.testcontainers.DockerClientFactory;
import org.testcontainers.containers.GenericContainer;
import org.testcontainers.containers.Network;
import org.testcontainers.containers.wait.strategy.Wait;
import org.testcontainers.kafka.KafkaContainer;
import org.testcontainers.utility.DockerImageName;

/**
 * One Kafka broker (KRaft) and one Schema Registry per test JVM, on a private Docker network, with
 * bounded heaps and memory limits. Started on first use, after which this build's event schemas are
 * registered with FULL_TRANSITIVE compatibility, as a deployment registers them.
 */
public final class EventInfrastructure {

  static final long KAFKA_MEMORY_BYTES = 1024L * 1024 * 1024;
  static final long REGISTRY_MEMORY_BYTES = 640L * 1024 * 1024;

  private static final Network NETWORK = Network.newNetwork();

  @SuppressWarnings("resource")
  private static final KafkaContainer KAFKA =
      new KafkaContainer(DockerImageName.parse(requiredProperty("ledgerline.kafka.image")))
          .withNetwork(NETWORK)
          .withNetworkAliases("kafka")
          .withListener("kafka:19092")
          .withEnv("KAFKA_HEAP_OPTS", "-Xms256m -Xmx512m")
          .withEnv("KAFKA_AUTO_CREATE_TOPICS_ENABLE", "false")
          .withCreateContainerCmdModifier(
              cmd -> cmd.getHostConfig().withMemory(KAFKA_MEMORY_BYTES));

  @SuppressWarnings("resource")
  private static final GenericContainer<?> REGISTRY =
      new GenericContainer<>(
              DockerImageName.parse(requiredProperty("ledgerline.schema-registry.image")))
          .withNetwork(NETWORK)
          .withNetworkAliases("schema-registry")
          .withExposedPorts(8081)
          .withEnv("SCHEMA_REGISTRY_HOST_NAME", "schema-registry")
          .withEnv("SCHEMA_REGISTRY_LISTENERS", "http://0.0.0.0:8081")
          .withEnv("SCHEMA_REGISTRY_KAFKASTORE_BOOTSTRAP_SERVERS", "PLAINTEXT://kafka:19092")
          .withEnv("SCHEMA_REGISTRY_SCHEMA_COMPATIBILITY_LEVEL", "full_transitive")
          .withEnv("SCHEMA_REGISTRY_HEAP_OPTS", "-Xms128m -Xmx256m")
          .withCreateContainerCmdModifier(
              cmd -> cmd.getHostConfig().withMemory(REGISTRY_MEMORY_BYTES))
          .dependsOn(KAFKA)
          .waitingFor(
              Wait.forHttp("/subjects")
                  .forStatusCode(200)
                  .withStartupTimeout(Duration.ofMinutes(2)));

  private static boolean started;

  private EventInfrastructure() {}

  public static synchronized void start() {
    if (started) {
      return;
    }
    KAFKA.start();
    REGISTRY.start();
    new SchemaRegistrar(registryClient()).registerAll();
    started = true;
  }

  public static String bootstrapServers() {
    start();
    return KAFKA.getBootstrapServers();
  }

  public static String registryUrl() {
    start();
    return "http://" + REGISTRY.getHost() + ":" + REGISTRY.getMappedPort(8081);
  }

  public static SchemaRegistryClient registryClient() {
    return new CachedSchemaRegistryClient(
        "http://" + REGISTRY.getHost() + ":" + REGISTRY.getMappedPort(8081), 100);
  }

  /** Freezes the broker's processes: clients see an unreachable broker until it is resumed. */
  public static void pauseKafka() {
    docker().pauseContainerCmd(KAFKA.getContainerId()).exec();
  }

  /** Resumes the broker if it is paused. */
  public static void resumeKafka() {
    resume(KAFKA);
  }

  public static void pauseRegistry() {
    docker().pauseContainerCmd(REGISTRY.getContainerId()).exec();
  }

  /** Resumes the registry if it is paused. */
  public static void resumeRegistry() {
    resume(REGISTRY);
  }

  private static void resume(GenericContainer<?> container) {
    Boolean paused =
        docker().inspectContainerCmd(container.getContainerId()).exec().getState().getPaused();
    if (Boolean.TRUE.equals(paused)) {
      docker().unpauseContainerCmd(container.getContainerId()).exec();
    }
  }

  private static DockerClient docker() {
    return DockerClientFactory.instance().client();
  }

  private static String requiredProperty(String name) {
    String value = System.getProperty(name);
    if (value == null || value.isBlank()) {
      throw new IllegalStateException(
          "System property '" + name + "' is not set; run integration tests through Gradle");
    }
    return value;
  }
}
