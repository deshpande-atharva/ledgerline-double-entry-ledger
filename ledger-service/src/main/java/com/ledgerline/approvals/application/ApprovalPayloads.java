package com.ledgerline.approvals.application;

import com.ledgerline.approvals.domain.AdjustmentProposal;
import com.ledgerline.approvals.domain.ManualMatchProposal;
import com.ledgerline.reconciliation.domain.MatchCandidate;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.stereotype.Component;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ArrayNode;
import tools.jackson.databind.node.ObjectNode;

/** The stored JSON form of a request's action. */
@Component
class ApprovalPayloads {

  private final JsonMapper json = JsonMapper.builder().build();

  String adjustment(AdjustmentProposal a, Optional<UUID> breakId) {
    ObjectNode root = json.createObjectNode();
    breakId.ifPresent(id -> root.put("break_id", id.toString()));
    ObjectNode adj = root.putObject("adjustment");
    adj.put("description", a.description());
    a.effectiveAt().ifPresent(t -> adj.put("effective_at", t.toString()));
    a.externalReference().ifPresent(r -> adj.put("external_reference", r));
    a.adjustsTransactionId().ifPresent(t -> adj.put("adjusts_transaction_id", t.toString()));
    ArrayNode entries = adj.putArray("entries");
    for (AdjustmentProposal.Line line : a.entries()) {
      ObjectNode e = entries.addObject();
      e.put("account_id", line.accountId().toString());
      e.put("direction", line.direction());
      e.put("amount_minor", line.amountMinor());
      e.put("currency", line.currency());
    }
    return json.writeValueAsString(root);
  }

  AdjustmentProposal adjustment(String payloadJson) {
    JsonNode adj = json.readTree(payloadJson).get("adjustment");
    List<AdjustmentProposal.Line> lines = new ArrayList<>();
    for (JsonNode e : adj.get("entries")) {
      lines.add(
          new AdjustmentProposal.Line(
              UUID.fromString(e.get("account_id").asString()),
              e.get("direction").asString(),
              e.get("amount_minor").asLong(),
              e.get("currency").asString()));
    }
    return new AdjustmentProposal(
        adj.hasNonNull("description") ? adj.get("description").asString() : null,
        text(adj, "effective_at").map(Instant::parse),
        text(adj, "external_reference"),
        text(adj, "adjusts_transaction_id").map(UUID::fromString),
        lines);
  }

  String manualMatch(UUID breakId, MatchCandidate c, String currency) {
    ObjectNode root = json.createObjectNode();
    root.put("currency", currency);
    root.put("break_id", breakId.toString());
    root.put("candidate_id", c.id().toString());
    root.put("candidate_rank", c.rank());
    root.put("pass", c.pass().name());
    root.put("subject_type", c.subjectType().name());
    ArrayNode subjects = root.putArray("subject_ids");
    c.subjectIds().forEach(id -> subjects.add(id.toString()));
    root.put("amount_minor", c.amountMinor());
    root.set("score", json.readTree(c.scoreJson()));
    root.put("rule_set_version", c.ruleSetVersion());
    return json.writeValueAsString(root);
  }

  ManualMatchProposal manualMatch(String payloadJson) {
    JsonNode root = json.readTree(payloadJson);
    List<UUID> subjects = new ArrayList<>();
    root.get("subject_ids").forEach(id -> subjects.add(UUID.fromString(id.asString())));
    return new ManualMatchProposal(
        UUID.fromString(root.get("candidate_id").asString()),
        root.get("candidate_rank").asInt(),
        root.get("pass").asString(),
        root.get("subject_type").asString(),
        subjects,
        root.get("amount_minor").asLong(),
        root.get("currency").asString(),
        json.writeValueAsString(root.get("score")));
  }

  private static Optional<String> text(JsonNode node, String field) {
    return node.hasNonNull(field) ? Optional.of(node.get(field).asString()) : Optional.empty();
  }
}
