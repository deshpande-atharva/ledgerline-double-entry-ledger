package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.ProcessorCallback;
import java.time.Instant;
import java.time.format.DateTimeParseException;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.Set;
import tools.jackson.core.JacksonException;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

/**
 * Reads a callback body strictly: a JSON object with exactly the known fields, of the expected
 * types. Used when a callback arrives and again when a stored one is retried, so both read it the
 * same way.
 */
final class CallbackPayloads {

  private static final Set<String> FIELDS =
      Set.of(
          "eventId",
          "operation",
          "idempotencyKey",
          "outcome",
          "reference",
          "amountMinor",
          "currency",
          "occurredAt");

  private CallbackPayloads() {}

  static ProcessorCallback parse(JsonMapper json, String body) {
    JsonNode node;
    try {
      node = json.readTree(body);
    } catch (JacksonException e) {
      throw malformed("the body is not JSON");
    }
    if (node == null || !node.isObject()) {
      throw malformed("the body is not a JSON object");
    }
    for (String field : node.propertyNames()) {
      if (!FIELDS.contains(field)) {
        throw malformed("unknown field " + field);
      }
    }
    String eventId = text(node, "eventId", 128, true);
    String key = text(node, "idempotencyKey", 255, true);
    PaymentOperation operation =
        switch (text(node, "operation", 16, true)) {
          case "AUTHORIZE" -> PaymentOperation.AUTHORIZE;
          case "CAPTURE" -> PaymentOperation.CAPTURE;
          case "CANCEL" -> PaymentOperation.CANCEL;
          case "REFUND" -> PaymentOperation.REFUND;
          default -> throw malformed("unknown operation");
        };
    AttemptOutcome outcome =
        switch (text(node, "outcome", 16, true)) {
          case "SUCCEEDED" -> AttemptOutcome.SUCCEEDED;
          case "DECLINED" -> AttemptOutcome.DECLINED;
          case "FAILED" -> AttemptOutcome.FAILED_DEFINITE;
          default -> throw malformed("unknown outcome");
        };
    Optional<String> reference = Optional.ofNullable(text(node, "reference", 128, false));
    text(node, "currency", 3, false);
    OptionalLong amount = OptionalLong.empty();
    if (node.has("amountMinor")) {
      JsonNode value = node.get("amountMinor");
      if (!value.isIntegralNumber() || !value.canConvertToLong() || value.asLong() <= 0) {
        throw malformed("amountMinor must be a positive integer");
      }
      amount = OptionalLong.of(value.asLong());
    }
    Instant occurredAt;
    try {
      occurredAt = Instant.parse(text(node, "occurredAt", 64, true));
    } catch (DateTimeParseException e) {
      throw malformed("occurredAt is not an ISO-8601 instant");
    }
    return new ProcessorCallback(eventId, operation, key, outcome, reference, amount, occurredAt);
  }

  private static String text(JsonNode node, String field, int maxLength, boolean required) {
    JsonNode value = node.get(field);
    if (value == null || value.isNull()) {
      if (required) {
        throw malformed(field + " is required");
      }
      return null;
    }
    if (!value.isString() || value.asString().isEmpty() || value.asString().length() > maxLength) {
      throw malformed(field + " must be a string of 1 to " + maxLength + " characters");
    }
    return value.asString();
  }

  private static PaymentException malformed(String detail) {
    return new PaymentException(PaymentErrorCode.CALLBACK_MALFORMED, detail);
  }
}
