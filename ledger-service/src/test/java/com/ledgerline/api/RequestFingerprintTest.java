package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import org.junit.jupiter.api.Test;
import tools.jackson.databind.json.JsonMapper;

class RequestFingerprintTest {

  private static final JsonMapper JSON = JsonMapper.builder().build();
  private static final String PATH = "/v1/ledgers/abc/transactions";

  private static byte[] fingerprint(String method, String path, String body) {
    return RequestFingerprint.of(method, path, JSON.readTree(body), JSON);
  }

  private static String canonical(String body) {
    StringBuilder out = new StringBuilder();
    RequestFingerprint.appendCanonical(JSON.readTree(body), out, JSON);
    return out.toString();
  }

  @Test
  void canonicalFormSortsKeysAtEveryLevelAndDropsWhitespace() {
    assertThat(canonical("{ \"b\": [ {\"y\":1, \"x\":\"2\"} ], \"a\": null }"))
        .isEqualTo("{\"a\":null,\"b\":[{\"x\":\"2\",\"y\":1}]}");
  }

  @Test
  void formattingAndKeyOrderDoNotChangeTheFingerprint() {
    assertThat(fingerprint("POST", PATH, "{\"a\":\"1\",\"b\":{\"c\":true}}"))
        .isEqualTo(fingerprint("POST", PATH, "{\n  \"b\" : { \"c\" : true },\n  \"a\" : \"1\"\n}"));
  }

  @Test
  void anyChangeOfMethodPathOrContentChangesTheFingerprint() {
    byte[] base = fingerprint("POST", PATH, "{\"a\":\"1\",\"list\":[\"x\",\"y\"]}");

    assertThat(fingerprint("PUT", PATH, "{\"a\":\"1\",\"list\":[\"x\",\"y\"]}")).isNotEqualTo(base);
    assertThat(fingerprint("POST", PATH + "x", "{\"a\":\"1\",\"list\":[\"x\",\"y\"]}"))
        .isNotEqualTo(base);
    assertThat(fingerprint("POST", PATH, "{\"a\":\"2\",\"list\":[\"x\",\"y\"]}"))
        .isNotEqualTo(base);
    assertThat(fingerprint("POST", PATH, "{\"a\":\"1\",\"list\":[\"y\",\"x\"]}"))
        .as("array order is significant")
        .isNotEqualTo(base);
    assertThat(fingerprint("POST", PATH, "{\"a\":1,\"list\":[\"x\",\"y\"]}"))
        .as("string and number differ")
        .isNotEqualTo(base);
  }

  @Test
  void keysAndStringsAreEscapedSoStructureCannotBeForged() {
    assertThat(fingerprint("POST", PATH, "{\"a\":\"1\\\",\\\"b\\\":\\\"2\"}"))
        .isNotEqualTo(fingerprint("POST", PATH, "{\"a\":\"1\",\"b\":\"2\"}"));
  }

  @Test
  void fingerprintIsASha256Digest() {
    assertThat(fingerprint("POST", PATH, "{}")).hasSize(32);
  }
}
