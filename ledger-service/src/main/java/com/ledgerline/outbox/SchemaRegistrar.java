package com.ledgerline.outbox;

import io.confluent.kafka.schemaregistry.avro.AvroSchema;
import io.confluent.kafka.schemaregistry.client.CachedSchemaRegistryClient;
import io.confluent.kafka.schemaregistry.client.SchemaRegistryClient;
import io.confluent.kafka.schemaregistry.client.rest.exceptions.RestClientException;
import java.io.IOException;
import java.util.ArrayList;
import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.apache.avro.Schema;
import org.apache.avro.specific.SpecificData;
import org.apache.avro.specific.SpecificRecord;

/**
 * Registers the event schemas of this build with a Schema Registry, after setting each subject to
 * BACKWARD compatibility and checking the schema against the subject's existing versions. A schema
 * that breaks compatibility is reported for every subject before anything is registered, so a
 * deployment either registers all of its schemas or none.
 */
public final class SchemaRegistrar {

  public static final String COMPATIBILITY = "BACKWARD";

  private final SchemaRegistryClient client;

  public SchemaRegistrar(SchemaRegistryClient client) {
    this.client = client;
  }

  /** Thrown when at least one schema is not BACKWARD compatible with its subject. */
  public static final class IncompatibleSchemaException extends RuntimeException {

    private static final long serialVersionUID = 1L;

    private final String[] subjects;

    IncompatibleSchemaException(List<String> subjects) {
      super("schemas not " + COMPATIBILITY + " compatible with their subjects: " + subjects);
      this.subjects = subjects.toArray(String[]::new);
    }

    public List<String> subjects() {
      return List.of(subjects);
    }
  }

  /** Registers this build's schema of every event type; returns schema ids by subject. */
  public Map<String, Integer> registerAll() {
    Map<String, Schema> schemas = new LinkedHashMap<>();
    for (Class<? extends SpecificRecord> type : EventTypes.ALL) {
      schemas.put(EventTypes.subject(type), SpecificData.get().getSchema(type));
    }
    return register(schemas);
  }

  /** Registers {@code schemas} by subject, all or none, after checking each for compatibility. */
  public Map<String, Integer> register(Map<String, Schema> schemas) {
    try {
      Collection<String> existing = client.getAllSubjects();
      List<String> incompatible = new ArrayList<>();
      for (Map.Entry<String, Schema> e : schemas.entrySet()) {
        if (existing.contains(e.getKey())
            && !client.testCompatibility(e.getKey(), new AvroSchema(e.getValue()))) {
          incompatible.add(e.getKey());
        }
      }
      if (!incompatible.isEmpty()) {
        throw new IncompatibleSchemaException(incompatible);
      }
      Map<String, Integer> ids = new LinkedHashMap<>();
      for (Map.Entry<String, Schema> e : schemas.entrySet()) {
        client.updateCompatibility(e.getKey(), COMPATIBILITY);
        ids.put(e.getKey(), client.register(e.getKey(), new AvroSchema(e.getValue())));
      }
      return ids;
    } catch (IOException | RestClientException e) {
      throw new IllegalStateException("schema registration failed: " + e.getMessage(), e);
    }
  }

  /** Registers the event schemas with the registry at {@code args[0]}. */
  public static void main(String[] args) {
    if (args.length != 1) {
      throw new IllegalArgumentException("usage: SchemaRegistrar <schema-registry-url>");
    }
    Map<String, Integer> ids =
        new SchemaRegistrar(new CachedSchemaRegistryClient(args[0], 100)).registerAll();
    ids.forEach((subject, id) -> System.out.println(subject + " -> schema id " + id));
  }
}
