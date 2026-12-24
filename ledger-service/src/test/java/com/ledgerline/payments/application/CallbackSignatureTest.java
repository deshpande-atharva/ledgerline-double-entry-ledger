package com.ledgerline.payments.application;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payments.application.CallbackSignature.Verdict;
import java.time.Duration;
import java.time.Instant;
import org.junit.jupiter.api.Test;

class CallbackSignatureTest {

  private static final String SECRET = "shared-secret-of-sim-a";
  private static final Instant NOW = Instant.parse("2026-12-24T10:00:00Z");
  private static final Duration SKEW = Duration.ofMinutes(5);
  private static final String BODY = "{\"eventId\":\"evt_1\",\"outcome\":\"SUCCEEDED\"}";

  private static String ts(Instant at) {
    return Long.toString(at.getEpochSecond());
  }

  @Test
  void aCorrectSignatureWithinTheSkewIsValid() {
    String signature = CallbackSignature.sign(SECRET, ts(NOW), BODY);

    assertThat(CallbackSignature.verify(SECRET, ts(NOW), BODY, signature, NOW, SKEW))
        .isEqualTo(Verdict.VALID);
    assertThat(
            CallbackSignature.verify(
                SECRET, ts(NOW), BODY, signature.toUpperCase(java.util.Locale.ROOT), NOW, SKEW))
        .isEqualTo(Verdict.VALID);
  }

  @Test
  void aSignatureUnderAnotherSecretIsRejected() {
    String signature = CallbackSignature.sign("another-secret-entirely", ts(NOW), BODY);

    assertThat(CallbackSignature.verify(SECRET, ts(NOW), BODY, signature, NOW, SKEW))
        .isEqualTo(Verdict.BAD_SIGNATURE);
  }

  @Test
  void aTamperedBodyOrTimestampIsRejected() {
    String signature = CallbackSignature.sign(SECRET, ts(NOW), BODY);

    assertThat(
            CallbackSignature.verify(
                SECRET, ts(NOW), BODY.replace("SUCCEEDED", "DECLINED"), signature, NOW, SKEW))
        .isEqualTo(Verdict.BAD_SIGNATURE);
    assertThat(CallbackSignature.verify(SECRET, ts(NOW.plusSeconds(1)), BODY, signature, NOW, SKEW))
        .isEqualTo(Verdict.BAD_SIGNATURE);
  }

  @Test
  void aTimestampOutsideTheSkewIsRejectedEvenWhenCorrectlySigned() {
    Instant old = NOW.minus(SKEW).minusSeconds(1);
    Instant future = NOW.plus(SKEW).plusSeconds(1);
    Instant edge = NOW.minus(SKEW);

    assertThat(
            CallbackSignature.verify(
                SECRET, ts(old), BODY, CallbackSignature.sign(SECRET, ts(old), BODY), NOW, SKEW))
        .isEqualTo(Verdict.STALE_TIMESTAMP);
    assertThat(
            CallbackSignature.verify(
                SECRET,
                ts(future),
                BODY,
                CallbackSignature.sign(SECRET, ts(future), BODY),
                NOW,
                SKEW))
        .isEqualTo(Verdict.STALE_TIMESTAMP);
    assertThat(
            CallbackSignature.verify(
                SECRET, ts(edge), BODY, CallbackSignature.sign(SECRET, ts(edge), BODY), NOW, SKEW))
        .isEqualTo(Verdict.VALID);
  }

  @Test
  void missingOrMalformedHeadersAreRejected() {
    String signature = CallbackSignature.sign(SECRET, ts(NOW), BODY);

    assertThat(CallbackSignature.verify(SECRET, null, BODY, signature, NOW, SKEW))
        .isEqualTo(Verdict.MALFORMED);
    assertThat(CallbackSignature.verify(SECRET, ts(NOW), BODY, null, NOW, SKEW))
        .isEqualTo(Verdict.MALFORMED);
    assertThat(CallbackSignature.verify(SECRET, "-1", BODY, signature, NOW, SKEW))
        .isEqualTo(Verdict.MALFORMED);
    assertThat(CallbackSignature.verify(SECRET, ts(NOW), BODY, "abc", NOW, SKEW))
        .isEqualTo(Verdict.MALFORMED);
    assertThat(CallbackSignature.verify(SECRET, ts(NOW), BODY, "z".repeat(64), NOW, SKEW))
        .isEqualTo(Verdict.MALFORMED);
    assertThat(CallbackSignature.verify("", ts(NOW), BODY, signature, NOW, SKEW))
        .isEqualTo(Verdict.MALFORMED);
  }
}
