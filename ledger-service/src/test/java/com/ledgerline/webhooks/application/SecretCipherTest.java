package com.ledgerline.webhooks.application;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.webhooks.domain.WebhookException;
import com.ledgerline.webhooks.domain.WebhookSecret;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.time.Instant;
import java.util.Base64;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class SecretCipherTest {

  private static final String K1 = key();
  private static final String K2 = key();
  private final UUID endpoint = UUID.randomUUID();
  private final UUID secretId = UUID.randomUUID();

  @Test
  void aSecretRoundTrips() {
    SecretCipher cipher = new SecretCipher(TestWebhookSettings.with(Map.of("k1", K1), "k1"));
    String plaintext = SecretGenerator.generate();
    SecretCipher.Encrypted encrypted = cipher.encrypt(endpoint, secretId, plaintext);
    assertThat(encrypted.keyId()).isEqualTo("k1");
    assertThat(encrypted.nonce()).hasSize(12);
    assertThat(new String(encrypted.ciphertext(), StandardCharsets.ISO_8859_1))
        .doesNotContain(plaintext.substring(6));
    assertThat(
            new String(
                cipher.decrypt(stored(encrypted, endpoint, secretId)), StandardCharsets.UTF_8))
        .isEqualTo(plaintext);
  }

  @Test
  void everyEncryptionUsesAFreshNonce() {
    SecretCipher cipher = new SecretCipher(TestWebhookSettings.with(Map.of("k1", K1), "k1"));
    SecretCipher.Encrypted a = cipher.encrypt(endpoint, secretId, "whsec_same");
    SecretCipher.Encrypted b = cipher.encrypt(endpoint, secretId, "whsec_same");
    assertThat(a.nonce()).isNotEqualTo(b.nonce());
    assertThat(a.ciphertext()).isNotEqualTo(b.ciphertext());
  }

  @Test
  void aTamperedCiphertextDoesNotDecrypt() {
    SecretCipher cipher = new SecretCipher(TestWebhookSettings.with(Map.of("k1", K1), "k1"));
    SecretCipher.Encrypted encrypted =
        cipher.encrypt(endpoint, secretId, SecretGenerator.generate());
    byte[] tampered = encrypted.ciphertext().clone();
    tampered[3] ^= 1;
    assertThatThrownBy(() ->
            cipher.decrypt(
                stored(
                    new SecretCipher.Encrypted("k1", encrypted.nonce(), tampered),
                    endpoint,
                    secretId)))
        .isInstanceOf(IllegalStateException.class);
  }

  @Test
  void aCiphertextMovedToAnotherRowDoesNotDecrypt() {
    SecretCipher cipher = new SecretCipher(TestWebhookSettings.with(Map.of("k1", K1), "k1"));
    SecretCipher.Encrypted encrypted =
        cipher.encrypt(endpoint, secretId, SecretGenerator.generate());
    assertThatThrownBy(() -> cipher.decrypt(stored(encrypted, UUID.randomUUID(), secretId)))
        .isInstanceOf(IllegalStateException.class);
    assertThatThrownBy(() -> cipher.decrypt(stored(encrypted, endpoint, UUID.randomUUID())))
        .isInstanceOf(IllegalStateException.class);
  }

  @Test
  void secretsUnderAnOlderKeyStayReadableAfterTheActiveKeyChanges() {
    SecretCipher before = new SecretCipher(TestWebhookSettings.with(Map.of("k1", K1), "k1"));
    SecretCipher.Encrypted old = before.encrypt(endpoint, secretId, "whsec_old");
    SecretCipher after =
        new SecretCipher(TestWebhookSettings.with(Map.of("k1", K1, "k2", K2), "k2"));
    assertThat(after.encrypt(endpoint, secretId, "whsec_new").keyId()).isEqualTo("k2");
    assertThat(after.decrypt(stored(old, endpoint, secretId)))
        .isEqualTo("whsec_old".getBytes(StandardCharsets.UTF_8));
    SecretCipher withoutOld = new SecretCipher(TestWebhookSettings.with(Map.of("k2", K2), "k2"));
    assertThatThrownBy(() -> withoutOld.decrypt(stored(old, endpoint, secretId)))
        .isInstanceOf(IllegalStateException.class);
  }

  @Test
  void misconfiguredKeysAreRejectedAtStartup() {
    assertThatThrownBy(() ->
            new SecretCipher(
                TestWebhookSettings.with(
                    Map.of("k1", Base64.getEncoder().encodeToString(new byte[16])), "k1")))
        .isInstanceOf(IllegalStateException.class)
        .hasMessageContaining("32 bytes");
    assertThatThrownBy(() -> new SecretCipher(TestWebhookSettings.with(Map.of("k1", "%%%"), "k1")))
        .isInstanceOf(IllegalStateException.class);
    assertThatThrownBy(() -> new SecretCipher(TestWebhookSettings.with(Map.of("k1", K1), "k9")))
        .isInstanceOf(IllegalStateException.class);
  }

  @Test
  void withoutAnActiveKeyNoSecretCanBeCreated() {
    SecretCipher blank = new SecretCipher(TestWebhookSettings.with(Map.of("local", ""), "local"));
    assertThat(blank.configured()).isFalse();
    assertThatThrownBy(() -> blank.encrypt(endpoint, secretId, "whsec_x"))
        .isInstanceOf(WebhookException.class);
    assertThat(new SecretCipher(TestWebhookSettings.with(Map.of(), null)).configured()).isFalse();
  }

  @Test
  void generatedSecretsHave32RandomBytes() {
    String secret = SecretGenerator.generate();
    assertThat(secret).startsWith("whsec_");
    assertThat(Base64.getUrlDecoder().decode(secret.substring(6))).hasSize(32);
    assertThat(SecretGenerator.generate()).isNotEqualTo(secret);
  }

  private static WebhookSecret stored(SecretCipher.Encrypted e, UUID endpoint, UUID id) {
    return new WebhookSecret(
        id,
        endpoint,
        e.keyId(),
        e.nonce(),
        e.ciphertext(),
        WebhookSecret.SecretStatus.ACTIVE,
        Optional.empty(),
        Instant.now());
  }

  private static String key() {
    byte[] key = new byte[32];
    new SecureRandom().nextBytes(key);
    return Base64.getEncoder().encodeToString(key);
  }
}
