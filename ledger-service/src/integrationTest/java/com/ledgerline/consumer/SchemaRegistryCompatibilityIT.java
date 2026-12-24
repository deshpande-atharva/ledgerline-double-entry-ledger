package com.ledgerline.consumer;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import com.ledgerline.events.EventInfrastructure;
import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.RefundsSummary;
import com.ledgerline.outbox.EventSettings;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.outbox.EventTypes;
import com.ledgerline.outbox.SchemaRegistrar;
import io.confluent.kafka.schemaregistry.avro.AvroSchema;
import io.confluent.kafka.schemaregistry.client.SchemaRegistryClient;
import java.io.ByteArrayOutputStream;
import java.nio.ByteBuffer;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.stream.Stream;
import org.apache.avro.Schema;
import org.apache.avro.generic.GenericData;
import org.apache.avro.generic.GenericDatumReader;
import org.apache.avro.generic.GenericDatumWriter;
import org.apache.avro.generic.GenericRecord;
import org.apache.avro.io.BinaryEncoder;
import org.apache.avro.io.DecoderFactory;
import org.apache.avro.io.EncoderFactory;
import org.apache.avro.specific.SpecificData;
import org.apache.avro.specific.SpecificDatumWriter;
import org.apache.avro.specific.SpecificRecord;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.ObjectMapper;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ArrayNode;
import tools.jackson.databind.node.ObjectNode;

@Tag("kafka")
class SchemaRegistryCompatibilityIT extends PostgresTestSupport {

  private static final ObjectMapper JSON = JsonMapper.builder().build();
  private static final Schema PAYMENT = SpecificData.get().getSchema(PaymentStatusChanged.class);
  private static final String PAYMENT_SUBJECT = EventTypes.subject(PaymentStatusChanged.class);

  private final SchemaRegistryClient client = registry();

  private static SchemaRegistryClient registry() {
    EventInfrastructure.start();
    return EventInfrastructure.registryClient();
  }

  @Test
  void everySubjectHasFullTransitiveCompatibilityAndThisBuildsSchemaAsItsLatestVersion()
      throws Exception {
    for (Class<? extends SpecificRecord> type : EventTypes.ALL) {
      String subject = EventTypes.subject(type);
      assertThat(client.getCompatibility(subject)).isEqualTo("FULL_TRANSITIVE");
      Schema latest =
          new Schema.Parser().parse(client.getLatestSchemaMetadata(subject).getSchema());
      assertThat(latest).isEqualTo(SpecificData.get().getSchema(type));
    }
  }

  @Test
  void theRecordedHistoryFollowedByThisBuildRegistersUnderFullTransitiveCompatibility()
      throws Exception {
    String prefix = "history-check-" + UUID.randomUUID() + ".";
    Path history = Path.of(System.getProperty("ledgerline.schema-history.dir"));
    for (Class<? extends SpecificRecord> type : EventTypes.ALL) {
      String subject = prefix + EventTypes.subject(type);
      List<Path> versions;
      try (Stream<Path> files = Files.list(history.resolve(EventTypes.subject(type)))) {
        versions = files.sorted().toList();
      }
      assertThat(versions).isNotEmpty();
      SchemaRegistrar registrar = new SchemaRegistrar(client);
      for (Path version : versions) {
        registrar.register(Map.of(subject, new Schema.Parser().parse(Files.readString(version))));
      }
      registrar.register(Map.of(subject, SpecificData.get().getSchema(type)));
      assertThat(client.getCompatibility(subject)).isEqualTo("FULL_TRANSITIVE");
    }
  }

  @Test
  void anIncompatibleChangeIsRejectedBeforeAnythingIsRegistered() throws Exception {
    int versionsBefore = client.getAllVersions(PAYMENT_SUBJECT).size();
    Schema requiredAddition = withField(PAYMENT, field("risk_score", "\"long\"", false));
    Schema typeChange = retyped(PAYMENT, "amount_minor", "\"string\"");

    for (Schema incompatible : List.of(requiredAddition, typeChange)) {
      assertThat(client.testCompatibility(PAYMENT_SUBJECT, new AvroSchema(incompatible))).isFalse();
      Map<String, Schema> batch = new LinkedHashMap<>();
      batch.put(EventTypes.subject(EventEnvelope.class), EventEnvelope.getClassSchema());
      batch.put(PAYMENT_SUBJECT, incompatible);
      assertThatThrownBy(() -> new SchemaRegistrar(client).register(batch))
          .isInstanceOf(SchemaRegistrar.IncompatibleSchemaException.class)
          .hasMessageContaining(PAYMENT_SUBJECT);
    }
    assertThat(client.getAllVersions(PAYMENT_SUBJECT)).hasSize(versionsBefore);
    assertThat(client.getAllSubjects()).doesNotContain(EventTypes.subject(EventEnvelope.class));
  }

  @Test
  void removingAFieldWithoutADefaultIsRejected() throws Exception {
    Schema removed = without(PAYMENT, "amount_minor");
    assertThat(client.testCompatibility(PAYMENT_SUBJECT, new AvroSchema(removed))).isFalse();
    assertRejectedByTheRegistrar(removed);
  }

  @Test
  void removingAFieldWithADefaultIsAccepted() throws Exception {
    Schema removed = without(PAYMENT, "attempt_id");
    assertThat(client.testCompatibility(PAYMENT_SUBJECT, new AvroSchema(removed))).isTrue();
    String subject = "removal-check-" + UUID.randomUUID() + "." + PAYMENT_SUBJECT;
    SchemaRegistrar registrar = new SchemaRegistrar(client);
    registrar.register(Map.of(subject, PAYMENT));
    registrar.register(Map.of(subject, removed));
    assertThat(client.getAllVersions(subject)).hasSize(2);
  }

  @Test
  void addingAFieldWithoutADefaultIsRejected() throws Exception {
    Schema added = withField(PAYMENT, field("risk_score", "\"long\"", false));
    assertThat(client.testCompatibility(PAYMENT_SUBJECT, new AvroSchema(added))).isFalse();
    assertRejectedByTheRegistrar(added);
  }

  @Test
  void aSchemaIncompatibleOnlyWithAnOlderVersionIsRejected() throws Exception {
    String subject = "transitive-check-" + UUID.randomUUID() + "." + PAYMENT_SUBJECT;
    Schema channelRequired = withField(PAYMENT, field("channel", "\"string\"", false));
    Schema channelOptional = withField(PAYMENT, field("channel", "[\"null\", \"string\"]", true));
    SchemaRegistrar registrar = new SchemaRegistrar(client);
    registrar.register(Map.of(subject, channelRequired));
    client.updateCompatibility(subject, "NONE");
    client.register(subject, new AvroSchema(channelOptional));
    client.updateCompatibility(subject, SchemaRegistrar.COMPATIBILITY);
    assertThat(client.getAllVersions(subject)).hasSize(2);

    assertThat(SchemaRegistrar.mutuallyCompatible(PAYMENT, channelOptional)).isTrue();
    assertThat(SchemaRegistrar.mutuallyCompatible(PAYMENT, channelRequired)).isFalse();
    assertThatThrownBy(() -> registrar.register(Map.of(subject, PAYMENT)))
        .isInstanceOf(SchemaRegistrar.IncompatibleSchemaException.class)
        .hasMessageContaining(subject);
    assertThat(client.getAllVersions(subject)).hasSize(2);
  }

  private void assertRejectedByTheRegistrar(Schema incompatible) throws Exception {
    int versionsBefore = client.getAllVersions(PAYMENT_SUBJECT).size();
    assertThatThrownBy(
            () -> new SchemaRegistrar(client).register(Map.of(PAYMENT_SUBJECT, incompatible)))
        .isInstanceOf(SchemaRegistrar.IncompatibleSchemaException.class)
        .hasMessageContaining(PAYMENT_SUBJECT);
    assertThat(client.getAllVersions(PAYMENT_SUBJECT)).hasSize(versionsBefore);
  }

  @Test
  void anOptionalAdditionIsAcceptedAndAConsumerOfThisBuildReadsTheNewerEvents() throws Exception {
    String subject = "evolution-check-" + UUID.randomUUID() + "." + PAYMENT_SUBJECT;
    Schema newer = withField(PAYMENT, field("channel", "[\"null\", \"string\"]", true));
    SchemaRegistrar registrar = new SchemaRegistrar(client);
    registrar.register(Map.of(subject, PAYMENT));
    int newerId = registrar.register(Map.of(subject, newer)).get(subject);

    PaymentStatusChanged event = sample();
    GenericRecord upgraded = readAs(binary(event), PAYMENT, newer);
    upgraded.put("channel", "web");
    byte[] wire = wireFormat(newerId, upgraded, newer);

    EventDeserializer olderConsumer =
        new EventDeserializer(
            new EventSettings(
                EventInfrastructure.bootstrapServers(),
                EventInfrastructure.registryUrl(),
                false,
                200,
                Duration.ofMillis(200),
                Duration.ofSeconds(2),
                Duration.ofSeconds(30),
                Duration.ofSeconds(30)));
    SpecificRecord read = olderConsumer.read(EventTopics.PAYMENTS, wire);
    assertThat(read).isInstanceOf(PaymentStatusChanged.class).isEqualTo(event);
  }

  private static PaymentStatusChanged sample() {
    return PaymentStatusChanged.newBuilder()
        .setEnvelope(
            EventEnvelope.newBuilder()
                .setEventId(UUID.randomUUID().toString())
                .setEventType("PaymentStatusChanged")
                .setSchemaVersion(1)
                .setOccurredAt(Instant.parse("2026-12-01T10:00:00.123456Z"))
                .setRecordedAt(Instant.parse("2026-12-01T10:00:01Z"))
                .setAggregateType("PAYMENT")
                .setAggregateId(UUID.randomUUID().toString())
                .setAggregateVersion(3)
                .setLedgerId(UUID.randomUUID().toString())
                .setCorrelationId("corr-evolution")
                .setProducer("ledger-service")
                .build())
        .setPaymentId(UUID.randomUUID().toString())
        .setLedgerId(UUID.randomUUID().toString())
        .setMerchantId(UUID.randomUUID().toString())
        .setMethod("WALLET")
        .setFromStatus("AUTHORIZED")
        .setToStatus("CAPTURED")
        .setCause("CAPTURE_REQUESTED")
        .setAmountMinor(1234)
        .setCurrency("USD")
        .setCapturedAmountMinor(1234L)
        .setFeeMinor(36L)
        .setProcessorIntegrationCode(null)
        .setAttemptId(null)
        .setPrincipal(UUID.randomUUID().toString())
        .setRefunds(
            RefundsSummary.newBuilder()
                .setCount(0)
                .setSucceededMinor(0)
                .setReservedMinor(0)
                .build())
        .build();
  }

  private static ObjectNode field(String name, String typeJson, boolean optional) {
    ObjectNode f = JSON.createObjectNode();
    f.put("name", name);
    f.set("type", JSON.readTree(typeJson));
    if (optional) {
      f.putNull("default");
    }
    return f;
  }

  private static Schema withField(Schema schema, ObjectNode field) {
    ObjectNode json = (ObjectNode) JSON.readTree(schema.toString());
    ((ArrayNode) json.get("fields")).add(field);
    return new Schema.Parser().parse(json.toString());
  }

  private static Schema retyped(Schema schema, String name, String typeJson) {
    ObjectNode json = (ObjectNode) JSON.readTree(schema.toString());
    json.get("fields")
        .forEach(f -> {
          if (name.equals(f.get("name").asString())) {
            ((ObjectNode) f).set("type", JSON.readTree(typeJson));
          }
        });
    return new Schema.Parser().parse(json.toString());
  }

  private static Schema without(Schema schema, String name) {
    ObjectNode json = (ObjectNode) JSON.readTree(schema.toString());
    ArrayNode kept = JSON.createArrayNode();
    json.get("fields")
        .forEach(f -> {
          if (!name.equals(f.get("name").asString())) {
            kept.add(f);
          }
        });
    json.set("fields", kept);
    return new Schema.Parser().parse(json.toString());
  }

  private static byte[] binary(PaymentStatusChanged event) throws Exception {
    ByteArrayOutputStream out = new ByteArrayOutputStream();
    BinaryEncoder encoder = EncoderFactory.get().binaryEncoder(out, null);
    new SpecificDatumWriter<PaymentStatusChanged>(PAYMENT).write(event, encoder);
    encoder.flush();
    return out.toByteArray();
  }

  private static GenericRecord readAs(byte[] data, Schema writer, Schema reader) throws Exception {
    return new GenericDatumReader<GenericRecord>(writer, reader, GenericData.get())
        .read(null, DecoderFactory.get().binaryDecoder(data, null));
  }

  private static byte[] wireFormat(int schemaId, GenericRecord record, Schema schema)
      throws Exception {
    ByteArrayOutputStream out = new ByteArrayOutputStream();
    out.write(0);
    out.write(ByteBuffer.allocate(4).putInt(schemaId).array());
    BinaryEncoder encoder = EncoderFactory.get().binaryEncoder(out, null);
    new GenericDatumWriter<GenericRecord>(schema).write(record, encoder);
    encoder.flush();
    return out.toByteArray();
  }
}
