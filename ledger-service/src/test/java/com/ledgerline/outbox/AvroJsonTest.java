package com.ledgerline.outbox;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.events.v1.LedgerTransactionPosted;
import com.ledgerline.events.v1.PostedEntry;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.ObjectMapper;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

class AvroJsonTest {

  private static final ObjectMapper JSON = JsonMapper.builder().build();

  @Test
  void decodesAnEventWhoseKeysWereReorderedAsJsonbStoresThem() {
    LedgerTransactionPosted event = sampleTransaction();
    String encoded = AvroJson.encode(event);
    String reordered = JSON.writeValueAsString(jsonbOrder(JSON.readTree(encoded)));

    assertThat(reordered).isNotEqualTo(encoded);
    assertThat(AvroJson.decode(reordered, LedgerTransactionPosted.class)).isEqualTo(event);
  }

  static LedgerTransactionPosted sampleTransaction() {
    return LedgerTransactionPosted.newBuilder()
        .setEnvelope(envelope("LedgerTransactionPosted"))
        .setTransactionId("11111111-1111-1111-1111-111111111111")
        .setLedgerId("22222222-2222-2222-2222-222222222222")
        .setKind("STANDARD")
        .setEffectiveAt(Instant.parse("2026-12-01T10:00:00.123456Z"))
        .setBookingSeq(42)
        .setDescription("transfer")
        .setExternalReference(null)
        .setReversesTransactionId(null)
        .setAdjustsTransactionId(null)
        .setReason(null)
        .setCreatedBy("33333333-3333-3333-3333-333333333333")
        .setEntries(List.of(entry("DEBIT", Long.MAX_VALUE), entry("CREDIT", Long.MAX_VALUE)))
        .build();
  }

  static EventEnvelope envelope(String type) {
    return EventEnvelope.newBuilder()
        .setEventId("44444444-4444-4444-4444-444444444444")
        .setEventType(type)
        .setSchemaVersion(1)
        .setOccurredAt(Instant.parse("2026-12-01T10:00:00.123456Z"))
        .setRecordedAt(Instant.parse("2026-12-01T10:00:01.000001Z"))
        .setAggregateType("LEDGER_TRANSACTION")
        .setAggregateId("11111111-1111-1111-1111-111111111111")
        .setAggregateVersion(1)
        .setLedgerId("22222222-2222-2222-2222-222222222222")
        .setCorrelationId("corr-1")
        .setProducer("ledger-service")
        .build();
  }

  private static PostedEntry entry(String direction, long amount) {
    return PostedEntry.newBuilder()
        .setEntryId("55555555-5555-5555-5555-55555555555" + (direction.equals("DEBIT") ? "1" : "2"))
        .setAccountId("66666666-6666-6666-6666-666666666666")
        .setAccountVersion(7)
        .setDirection(direction)
        .setAmountMinor(amount)
        .setCurrency("USD")
        .build();
  }

  /** Orders object keys the way PostgreSQL's jsonb does: shorter keys first, then bytewise. */
  static JsonNode jsonbOrder(JsonNode node) {
    if (node.isObject()) {
      List<Map.Entry<String, JsonNode>> fields = new ArrayList<>(node.properties());
      fields.sort(
          Comparator.comparing((Map.Entry<String, JsonNode> e) -> e.getKey().length())
              .thenComparing(Map.Entry::getKey));
      ObjectNode sorted = JSON.createObjectNode();
      fields.forEach(e -> sorted.set(e.getKey(), jsonbOrder(e.getValue())));
      return sorted;
    }
    if (node.isArray()) {
      var array = JSON.createArrayNode();
      node.forEach(n -> array.add(jsonbOrder(n)));
      return array;
    }
    return node;
  }
}
