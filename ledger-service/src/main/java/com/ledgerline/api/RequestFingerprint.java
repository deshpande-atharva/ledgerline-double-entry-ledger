package com.ledgerline.api;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

/**
 * SHA-256 over the method, the normalized path and the canonical form of the JSON body. The
 * canonical form sorts object keys and drops insignificant whitespace, so two requests that differ
 * only in formatting or key order have the same fingerprint.
 */
final class RequestFingerprint {

  private RequestFingerprint() {}

  static byte[] of(String method, String normalizedPath, JsonNode body, JsonMapper json) {
    StringBuilder canonical = new StringBuilder();
    canonical.append(method).append('\n').append(normalizedPath).append('\n');
    appendCanonical(body, canonical, json);
    try {
      return MessageDigest.getInstance("SHA-256")
          .digest(canonical.toString().getBytes(StandardCharsets.UTF_8));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException("SHA-256 is not available", e);
    }
  }

  static void appendCanonical(JsonNode node, StringBuilder out, JsonMapper json) {
    if (node.isObject()) {
      List<String> names = new ArrayList<>();
      for (Map.Entry<String, JsonNode> property : node.properties()) {
        names.add(property.getKey());
      }
      Collections.sort(names);
      out.append('{');
      for (int i = 0; i < names.size(); i++) {
        if (i > 0) {
          out.append(',');
        }
        out.append(json.writeValueAsString(names.get(i))).append(':');
        appendCanonical(node.get(names.get(i)), out, json);
      }
      out.append('}');
    } else if (node.isArray()) {
      out.append('[');
      for (int i = 0; i < node.size(); i++) {
        if (i > 0) {
          out.append(',');
        }
        appendCanonical(node.get(i), out, json);
      }
      out.append(']');
    } else {
      out.append(json.writeValueAsString(node));
    }
  }
}
