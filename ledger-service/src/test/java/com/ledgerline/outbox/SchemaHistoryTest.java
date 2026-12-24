package com.ledgerline.outbox;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.stream.Stream;
import org.apache.avro.Schema;
import org.apache.avro.SchemaCompatibility;
import org.apache.avro.specific.SpecificData;
import org.apache.avro.specific.SpecificRecord;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.MethodSource;

/**
 * Every published schema has a committed history, one file per released version. The schema of this
 * build must read every historical version, and every historical version must read it
 * (FULL_TRANSITIVE compatibility, the rule the Schema Registry enforces per subject). A changed
 * schema fails here until it is recorded as a new version with {@code -PupdateSchemaHistory=true};
 * an incompatible one fails either way.
 */
class SchemaHistoryTest {

  private static final Path HISTORY = Path.of(requiredProperty("ledgerline.schema-history.dir"));
  private static final boolean UPDATE =
      Boolean.parseBoolean(System.getProperty("ledgerline.schema-history.update", "false"));

  static Stream<Class<? extends SpecificRecord>> eventTypes() {
    return EventTypes.ALL.stream();
  }

  @ParameterizedTest
  @MethodSource("eventTypes")
  void theCurrentSchemaIsTheLatestRecordedVersion(Class<? extends SpecificRecord> type)
      throws IOException {
    Schema current = SpecificData.get().getSchema(type);
    List<Path> versions = versions(type);
    boolean recorded =
        !versions.isEmpty() && parse(versions.get(versions.size() - 1)).equals(current);
    if (!recorded && UPDATE) {
      Path dir = HISTORY.resolve(EventTypes.subject(type));
      Files.createDirectories(dir);
      Files.writeString(
          dir.resolve("v" + (versions.size() + 1) + ".avsc"),
          current.toString(true) + "\n",
          StandardCharsets.UTF_8);
      recorded = true;
    }
    assertThat(recorded)
        .as(
            "%s differs from its latest recorded version; record it with"
                + " -PupdateSchemaHistory=true and commit the new file",
            EventTypes.subject(type))
        .isTrue();
  }

  @ParameterizedTest
  @MethodSource("eventTypes")
  void theCurrentSchemaReadsEveryRecordedVersion(Class<? extends SpecificRecord> type)
      throws IOException {
    Schema current = SpecificData.get().getSchema(type);
    for (Path version : versions(type)) {
      SchemaCompatibility.SchemaPairCompatibility result =
          SchemaCompatibility.checkReaderWriterCompatibility(current, parse(version));
      assertThat(result.getType())
          .as("%s reading %s: %s", EventTypes.subject(type), version.getFileName(), result)
          .isEqualTo(SchemaCompatibility.SchemaCompatibilityType.COMPATIBLE);
    }
  }

  @ParameterizedTest
  @MethodSource("eventTypes")
  void everyRecordedVersionReadsTheCurrentSchema(Class<? extends SpecificRecord> type)
      throws IOException {
    Schema current = SpecificData.get().getSchema(type);
    for (Path version : versions(type)) {
      SchemaCompatibility.SchemaPairCompatibility result =
          SchemaCompatibility.checkReaderWriterCompatibility(parse(version), current);
      assertThat(result.getType())
          .as("%s as read by %s: %s", EventTypes.subject(type), version.getFileName(), result)
          .isEqualTo(SchemaCompatibility.SchemaCompatibilityType.COMPATIBLE);
    }
  }

  static List<Path> versions(Class<? extends SpecificRecord> type) throws IOException {
    Path dir = HISTORY.resolve(EventTypes.subject(type));
    if (!Files.isDirectory(dir)) {
      return List.of();
    }
    try (Stream<Path> files = Files.list(dir)) {
      List<Path> sorted =
          new ArrayList<>(files.filter(p -> p.toString().endsWith(".avsc")).toList());
      sorted.sort(Comparator.comparingInt(SchemaHistoryTest::number));
      return sorted;
    }
  }

  private static int number(Path file) {
    String name = file.getFileName().toString();
    return Integer.parseInt(name.substring(1, name.length() - ".avsc".length()));
  }

  private static Schema parse(Path file) throws IOException {
    return new Schema.Parser().parse(Files.readString(file, StandardCharsets.UTF_8));
  }

  private static String requiredProperty(String name) {
    String value = System.getProperty(name);
    if (value == null || value.isBlank()) {
      throw new IllegalStateException(
          "System property '" + name + "' is not set; run through Gradle");
    }
    return value;
  }
}
