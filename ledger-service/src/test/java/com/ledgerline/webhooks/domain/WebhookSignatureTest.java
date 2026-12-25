package com.ledgerline.webhooks.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.Instant;
import java.util.HexFormat;
import java.util.List;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import org.junit.jupiter.api.Test;

class WebhookSignatureTest {

  private static final byte[] OLD = "whsec_old-secret-value".getBytes(StandardCharsets.UTF_8);
  private static final byte[] NEW = "whsec_new-secret-value".getBytes(StandardCharsets.UTF_8);
  private static final byte[] BODY = "{\"id\":\"evt\"}".getBytes(StandardCharsets.UTF_8);
  private static final Instant NOW = Instant.parse("2026-12-01T10:00:00Z");
  private static final Duration TOLERANCE = Duration.ofMinutes(5);

  @Test
  void theSignatureIsHmacSha256OfTimestampDotBody() throws Exception {
    String header = WebhookSignature.header(NOW, BODY, List.of(NEW));
    Mac mac = Mac.getInstance("HmacSHA256");
    mac.init(new SecretKeySpec(NEW, "HmacSHA256"));
    byte[] expected =
        mac.doFinal(
            (NOW.getEpochSecond() + "." + new String(BODY, StandardCharsets.UTF_8))
                .getBytes(StandardCharsets.UTF_8));
    assertThat(header)
        .isEqualTo("t=" + NOW.getEpochSecond() + ",v1=" + HexFormat.of().formatHex(expected));
  }

  @Test
  void aSingleSecretVerifies() {
    String header = WebhookSignature.header(NOW, BODY, List.of(NEW));
    assertThat(WebhookSignature.verify(header, BODY, NEW, NOW, TOLERANCE)).isTrue();
  }

  @Test
  void duringRotationEitherSecretVerifies() {
    String header = WebhookSignature.header(NOW, BODY, List.of(NEW, OLD));
    assertThat(header.split(",v1=")).hasSize(3);
    assertThat(WebhookSignature.verify(header, BODY, NEW, NOW, TOLERANCE)).isTrue();
    assertThat(WebhookSignature.verify(header, BODY, OLD, NOW, TOLERANCE)).isTrue();
  }

  @Test
  void aWrongSecretDoesNotVerify() {
    String header = WebhookSignature.header(NOW, BODY, List.of(NEW));
    assertThat(WebhookSignature.verify(header, BODY, OLD, NOW, TOLERANCE)).isFalse();
  }

  @Test
  void aTamperedBodyDoesNotVerify() {
    String header = WebhookSignature.header(NOW, BODY, List.of(NEW));
    byte[] tampered = "{\"id\":\"evu\"}".getBytes(StandardCharsets.UTF_8);
    assertThat(WebhookSignature.verify(header, tampered, NEW, NOW, TOLERANCE)).isFalse();
  }

  @Test
  void aReplayedOldTimestampIsRejected() {
    String header = WebhookSignature.header(NOW, BODY, List.of(NEW));
    assertThat(
            WebhookSignature.verify(header, BODY, NEW, NOW.plus(Duration.ofMinutes(6)), TOLERANCE))
        .isFalse();
    assertThat(
            WebhookSignature.verify(header, BODY, NEW, NOW.minus(Duration.ofMinutes(6)), TOLERANCE))
        .isFalse();
    assertThat(
            WebhookSignature.verify(header, BODY, NEW, NOW.plus(Duration.ofMinutes(4)), TOLERANCE))
        .isTrue();
  }

  @Test
  void aChangedTimestampInvalidatesTheSignature() {
    String header = WebhookSignature.header(NOW, BODY, List.of(NEW));
    String moved = header.replace("t=" + NOW.getEpochSecond(), "t=" + (NOW.getEpochSecond() + 1));
    assertThat(WebhookSignature.verify(moved, BODY, NEW, NOW, TOLERANCE)).isFalse();
  }

  @Test
  void malformedHeadersDoNotVerify() {
    for (String header :
        new String[] {
          null, "", "v1=00", "t=abc,v1=00", "t=1", "t=" + NOW.getEpochSecond() + ",v1=zz"
        }) {
      assertThat(WebhookSignature.verify(header, BODY, NEW, NOW, TOLERANCE)).as(header).isFalse();
    }
  }

  @Test
  void aWebhookIsNeverSignedWithoutASecret() {
    assertThatThrownBy(() -> WebhookSignature.header(NOW, BODY, List.of()))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
