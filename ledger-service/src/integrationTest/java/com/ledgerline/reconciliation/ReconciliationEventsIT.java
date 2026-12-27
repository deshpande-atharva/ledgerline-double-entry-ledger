package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.events.EventsIntegrationTest;
import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.events.v1.InboundFileIngested;
import com.ledgerline.events.v1.ReconciliationBreakOpened;
import com.ledgerline.events.v1.ReconciliationBreakResolved;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.reconciliation.domain.RuleSet;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.UUID;
import org.apache.avro.specific.SpecificRecord;
import org.junit.jupiter.api.Test;
import org.springframework.core.io.ByteArrayResource;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.client.JdkClientHttpRequestFactory;
import org.springframework.util.LinkedMultiValueMap;
import org.springframework.web.client.RestClient;
import tools.jackson.databind.JsonNode;

/**
 * Reconciliation facts end to end on a real broker: each finished file and each break transition is
 * published once on {@code ledgerline.reconciliation}, keyed and versioned by its file or break,
 * and a resubmitted file publishes nothing new.
 */
class ReconciliationEventsIT extends EventsIntegrationTest {

  private static final Duration WAIT = Duration.ofSeconds(60);

  private Response upload(UUID ledgerId, String content) {
    LinkedMultiValueMap<String, Object> form = new LinkedMultiValueMap<>();
    form.add(
        "file",
        new ByteArrayResource(content.getBytes(StandardCharsets.US_ASCII)) {
          @Override
          public String getFilename() {
            return "statement.csv";
          }
        });
    JdkClientHttpRequestFactory factory = new JdkClientHttpRequestFactory();
    factory.setReadTimeout(WAIT);
    return RestClient.builder()
        .baseUrl("http://localhost:" + port)
        .requestFactory(factory)
        .build()
        .post()
        .uri("/v1/ledgers/{ledger}/inbound-files?kind=BANK_STATEMENT&source=SIMBANK", ledgerId)
        .header(HttpHeaders.AUTHORIZATION, "Bearer " + admin)
        .contentType(MediaType.MULTIPART_FORM_DATA)
        .body(form)
        .exchange((req, res) ->
            new Response(
                res.getStatusCode().value(), res.getHeaders(), res.getBody().readAllBytes(), json));
  }

  private static String statement(String reference, long credit, long closing) {
    return "H,LLBANKSTMT-1,ACC-1,2026-12-22,USD,0\n"
        + "record_type,value_date,bank_reference,description,amount_minor,counterparty_reference\n"
        + "D,2026-12-22,"
        + reference
        + ",INCOMING WIRE,"
        + credit
        + ",\n"
        + "T,1,"
        + credit
        + ",0,"
        + closing
        + "\n";
  }

  @Test
  void finishedFilesAndBreakTransitionsArePublishedOnceEach() {
    UUID ledgerId = createLedger(admin, "USD").ledgerId();
    String reference = "EVT" + ledgerId.toString().substring(0, 8);
    String content = statement(reference, 2500, 2500);

    Response reconciled = upload(ledgerId, content);
    assertThat(reconciled.status()).as(reconciled.text()).isIn(200, 201);
    JsonNode file = reconciled.json();
    assertThat(file.path("status").asString()).isEqualTo("RECONCILED");
    UUID fileId = UUID.fromString(file.path("id").asString());

    Response again = upload(ledgerId, content);
    assertThat(again.status()).as(again.text()).isIn(200, 201);
    assertThat(again.json().path("id").asString()).isEqualTo(fileId.toString());

    Response rejected = upload(ledgerId, statement(reference + "X", 2500, 9999));
    assertThat(rejected.json().path("status").asString()).isEqualTo("REJECTED");
    UUID rejectedId = UUID.fromString(rejected.json().path("id").asString());

    Response breaks =
        get("/v1/ledgers/" + ledgerId + "/reconciliation-breaks?fileId=" + fileId, admin);
    assertThat(breaks.status()).as(breaks.text()).isEqualTo(200);
    JsonNode opened = breaks.json().path("breaks");
    assertThat(opened.size()).isEqualTo(1);
    assertThat(opened.get(0).path("kind").asString()).isEqualTo("UNEXPECTED_CREDIT");
    UUID breakId = UUID.fromString(opened.get(0).path("id").asString());
    Response resolved =
        post(
            "/v1/ledgers/" + ledgerId + "/reconciliation-breaks/" + breakId + "/resolve",
            admin,
            "{\"resolution\":\"FALSE_POSITIVE\",\"note\":\"test wire\"}");
    assertThat(resolved.status()).as(resolved.text()).isEqualTo(200);

    awaitOutboxDrained(WAIT);
    List<Published> published = readTopic(EventTopics.RECONCILIATION);
    List<Published> ofFile = keyed(published, fileId);
    assertThat(ofFile).extracting(p -> typeOf(p.event())).containsExactly("InboundFileIngested");
    InboundFileIngested fileEvent = (InboundFileIngested) ofFile.getFirst().event();
    assertThat(fileEvent.getStatus()).isEqualTo("RECONCILED");
    assertThat(fileEvent.getBreaksOpened()).isEqualTo(1);
    assertThat(envelope(fileEvent).getAggregateType()).isEqualTo("INBOUND_FILE");
    assertThat(envelope(fileEvent).getAggregateVersion()).isEqualTo(1L);

    List<Published> ofRejected = keyed(published, rejectedId);
    assertThat(ofRejected).hasSize(1);
    InboundFileIngested rejectedEvent = (InboundFileIngested) ofRejected.getFirst().event();
    assertThat(rejectedEvent.getStatus()).isEqualTo("REJECTED");
    assertThat(rejectedEvent.getRejectReason()).isEqualTo("STATEMENT_UNBALANCED");

    List<Published> ofBreak = keyed(published, breakId);
    assertThat(ofBreak)
        .extracting(p -> typeOf(p.event()))
        .containsExactly("ReconciliationBreakOpened", "ReconciliationBreakResolved");
    assertThat(((ReconciliationBreakOpened) ofBreak.get(0).event()).getKind())
        .isEqualTo("UNEXPECTED_CREDIT");
    assertThat(((ReconciliationBreakResolved) ofBreak.get(1).event()).getResolution())
        .isEqualTo("FALSE_POSITIVE");
    assertThat(ofBreak)
        .extracting(
            p -> p.event().get(p.event().getSchema().getField("rule_set_version").pos()).toString())
        .containsExactly(RuleSet.VERSION, RuleSet.VERSION);
    assertThat(ofBreak)
        .extracting(p -> envelope(p.event()).getAggregateVersion())
        .containsExactly(1L, 2L);
    assertThat(ofBreak.stream().map(Published::partition).distinct()).hasSize(1);

    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.reconciliation_events WHERE ledger_id = ?", ledgerId))
        .isEqualTo(4);
    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.outbox_events o JOIN ledger.reconciliation_events e"
                    + " ON e.id = o.source_id WHERE e.ledger_id = ?",
                ledgerId))
        .isEqualTo(4);
  }

  private static List<Published> keyed(List<Published> published, UUID key) {
    return published.stream().filter(p -> p.key().equals(key.toString())).toList();
  }

  private static EventEnvelope envelope(SpecificRecord event) {
    return (EventEnvelope) event.get(event.getSchema().getField("envelope").pos());
  }

  private static String typeOf(SpecificRecord event) {
    return event == null ? "unreadable" : event.getSchema().getName();
  }
}
