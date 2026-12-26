package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;

import com.networknt.schema.InputFormat;
import com.networknt.schema.Schema;
import com.networknt.schema.SchemaRegistry;
import com.networknt.schema.SpecificationVersion;
import java.io.IOException;
import java.io.InputStream;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/** Checks webhook bodies against the published JSON Schemas. */
public final class WebhookContract {

  private static final Map<String, Schema> SCHEMAS = load();

  private WebhookContract() {}

  private static Map<String, Schema> load() {
    Path dir = Path.of(System.getProperty("ledgerline.webhook.schemas"));
    SchemaRegistry registry = SchemaRegistry.withDefaultDialect(SpecificationVersion.DRAFT_2020_12);
    Map<String, Schema> schemas = new HashMap<>();
    for (String name : List.of("payment-event", "refund-event", "payout-event", "ping-event")) {
      try (InputStream in = Files.newInputStream(dir.resolve(name + ".schema.json"))) {
        schemas.put(name, registry.getSchema(in));
      } catch (IOException e) {
        throw new UncheckedIOException(e);
      }
    }
    return schemas;
  }

  public static void assertValid(String type, String body) {
    String schema =
        type.startsWith("refund.")
            ? "refund-event"
            : type.startsWith("payout.")
                ? "payout-event"
                : type.equals("webhook.ping") ? "ping-event" : "payment-event";
    assertThat(SCHEMAS.get(schema).validate(body, InputFormat.JSON))
        .as("%s body against %s: %s", type, schema, body)
        .isEmpty();
    assertThat(body)
        .doesNotContain("\"pay_")
        .doesNotContain("processor")
        .doesNotContain("account")
        .doesNotContain("api_key")
        .doesNotContain("principal")
        .doesNotContain("callback");
  }
}
