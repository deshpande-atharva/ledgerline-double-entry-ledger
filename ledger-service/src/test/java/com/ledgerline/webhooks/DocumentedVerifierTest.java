package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.webhooks.domain.WebhookSignature;
import java.lang.reflect.Method;
import java.net.URL;
import java.net.URLClassLoader;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.List;
import javax.tools.JavaCompiler;
import javax.tools.ToolProvider;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

/**
 * The Java receiver verifier published in docs/api/WEBHOOKS.md, compiled from the document itself
 * and checked against signatures made by Ledgerline's signer.
 */
class DocumentedVerifierTest {

  private static final String BEGIN = "// ledgerline-webhook-verifier:begin";
  private static final String END = "// ledgerline-webhook-verifier:end";
  private static final String SECRET = "whsec_c2VjcmV0LWZvci10aGUtZG9jdW1lbnRlZC12ZXJpZmllcg";
  private static final byte[] BODY =
      "{\"id\":\"x\",\"type\":\"webhook.ping\"}".getBytes(StandardCharsets.UTF_8);
  private static final Instant SENT = Instant.parse("2026-12-01T10:00:00Z");

  @TempDir static Path build;
  private static Method verify;

  @BeforeAll
  static void compileTheDocumentedVerifier() throws Exception {
    Path guide =
        Path.of(System.getProperty("ledgerline.webhook.schemas")).resolveSibling("WEBHOOKS.md");
    String doc = Files.readString(guide, StandardCharsets.UTF_8);
    int begin = doc.indexOf(BEGIN);
    int end = doc.indexOf(END);
    assertThat(begin).as("verifier start marker in %s", guide).isNotNegative();
    assertThat(end).as("verifier end marker").isGreaterThan(begin);
    Path source = build.resolve("LedgerlineWebhookVerifier.java");
    Files.writeString(source, doc.substring(begin + BEGIN.length(), end), StandardCharsets.UTF_8);
    JavaCompiler compiler = ToolProvider.getSystemJavaCompiler();
    int status = compiler.run(null, null, null, "-d", build.toString(), source.toString());
    assertThat(status).as("the documented verifier compiles").isZero();
    URLClassLoader loader = new URLClassLoader(new URL[] {build.toUri().toURL()});
    verify =
        loader
            .loadClass("LedgerlineWebhookVerifier")
            .getMethod("verify", String.class, byte[].class, String.class, Instant.class);
  }

  private static boolean documented(String header, byte[] body, String secret, Instant now)
      throws Exception {
    return (boolean) verify.invoke(null, header, body, secret, now);
  }

  private static String signed(String... secrets) {
    return WebhookSignature.header(
        SENT,
        BODY,
        java.util.Arrays.stream(secrets).map(s -> s.getBytes(StandardCharsets.UTF_8)).toList());
  }

  @Test
  void acceptsAWebhookSignedWithItsSecret() throws Exception {
    assertThat(documented(signed(SECRET), BODY, SECRET, SENT.plusSeconds(30))).isTrue();
  }

  @Test
  void acceptsEitherSecretDuringARotation() throws Exception {
    String header = signed("whsec_old-secret-value-for-the-test", SECRET);
    assertThat(documented(header, BODY, SECRET, SENT)).isTrue();
    assertThat(documented(header, BODY, "whsec_old-secret-value-for-the-test", SENT)).isTrue();
  }

  @Test
  void rejectsAWrongSecretOrATamperedBody() throws Exception {
    assertThat(documented(signed(SECRET), BODY, "whsec_another-secret", SENT)).isFalse();
    byte[] tampered = "{\"id\":\"y\",\"type\":\"webhook.ping\"}".getBytes(StandardCharsets.UTF_8);
    assertThat(documented(signed(SECRET), tampered, SECRET, SENT)).isFalse();
  }

  @Test
  void rejectsAReplayedRequestOutsideTheTolerance() throws Exception {
    String header = signed(SECRET);
    assertThat(documented(header, BODY, SECRET, SENT.plusSeconds(300))).isTrue();
    assertThat(documented(header, BODY, SECRET, SENT.plusSeconds(301))).isFalse();
    assertThat(documented(header, BODY, SECRET, SENT.minusSeconds(301))).isFalse();
  }

  @Test
  void rejectsMalformedHeaders() throws Exception {
    for (String header :
        List.of(
            "", "t=abc,v1=00", "v1=" + "0".repeat(64), "t=" + SENT.getEpochSecond(), "garbage")) {
      assertThat(documented(header, BODY, SECRET, SENT)).as(header).isFalse();
    }
    assertThat(documented(null, BODY, SECRET, SENT)).isFalse();
  }

  @Test
  void agreesWithLedgerlinesOwnVerifier() throws Exception {
    String header = signed(SECRET);
    for (long offset : new long[] {-400, -300, 0, 300, 400}) {
      Instant now = SENT.plusSeconds(offset);
      assertThat(documented(header, BODY, SECRET, now))
          .isEqualTo(
              WebhookSignature.verify(
                  header,
                  BODY,
                  SECRET.getBytes(StandardCharsets.UTF_8),
                  now,
                  java.time.Duration.ofMinutes(5)));
    }
  }
}
