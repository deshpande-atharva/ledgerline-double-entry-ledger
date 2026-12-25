package com.ledgerline.webhooks.application;

import com.ledgerline.webhooks.domain.WebhookErrorCode;
import com.ledgerline.webhooks.domain.WebhookException;
import com.ledgerline.webhooks.domain.WebhookSecret;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.HashMap;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import javax.crypto.Cipher;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

/**
 * Encrypts webhook signing secrets with AES-256-GCM. Each secret gets a fresh random 96-bit nonce,
 * and its endpoint and secret ids are bound as associated data, so a ciphertext copied to another
 * row does not decrypt. New secrets use the active key; secrets under older keys stay readable for
 * as long as their key is configured.
 */
@Component
public class SecretCipher {

  private static final Logger log = LoggerFactory.getLogger(SecretCipher.class);

  private static final String TRANSFORMATION = "AES/GCM/NoPadding";
  private static final int NONCE_BYTES = 12;
  private static final int TAG_BITS = 128;

  /** A secret as stored. */
  public record Encrypted(String keyId, byte[] nonce, byte[] ciphertext) {}

  private final Map<String, SecretKey> keys;
  private final Optional<String> activeKeyId;
  private final SecureRandom random = new SecureRandom();

  SecretCipher(WebhookSettings settings) {
    Map<String, SecretKey> decoded = new HashMap<>();
    settings
        .encryptionKeys()
        .forEach((id, value) -> {
          if (value == null || value.isBlank()) {
            return;
          }
          byte[] key;
          try {
            key = Base64.getDecoder().decode(value.trim());
          } catch (IllegalArgumentException e) {
            throw new IllegalStateException("webhook encryption key " + id + " is not base64");
          }
          if (key.length != 32) {
            throw new IllegalStateException(
                "webhook encryption key " + id + " must be 32 bytes, not " + key.length);
          }
          decoded.put(id, new SecretKeySpec(key, "AES"));
        });
    this.keys = Map.copyOf(decoded);
    Optional<String> active = settings.activeKey();
    active.ifPresent(id -> {
      if (!settings.encryptionKeys().containsKey(id)) {
        throw new IllegalStateException(
            "ledgerline.webhooks.active-key-id names a key that is not configured: " + id);
      }
      if (!keys.containsKey(id)) {
        log.warn("Webhook encryption key {} is empty; webhook endpoints cannot be created", id);
      }
    });
    this.activeKeyId = active.filter(keys::containsKey);
  }

  /** Whether new secrets can be encrypted. */
  public boolean configured() {
    return activeKeyId.isPresent();
  }

  public Encrypted encrypt(UUID endpointId, UUID secretId, String plaintext) {
    String keyId =
        activeKeyId.orElseThrow(() ->
            new WebhookException(
                WebhookErrorCode.WEBHOOK_ENCRYPTION_NOT_CONFIGURED,
                "webhook secret encryption is not configured"));
    byte[] nonce = new byte[NONCE_BYTES];
    random.nextBytes(nonce);
    try {
      Cipher cipher = Cipher.getInstance(TRANSFORMATION);
      cipher.init(Cipher.ENCRYPT_MODE, keys.get(keyId), new GCMParameterSpec(TAG_BITS, nonce));
      cipher.updateAAD(associatedData(endpointId, secretId));
      byte[] ciphertext = cipher.doFinal(plaintext.getBytes(StandardCharsets.UTF_8));
      return new Encrypted(keyId, nonce, ciphertext);
    } catch (GeneralSecurityException e) {
      throw new IllegalStateException("webhook secret encryption failed", e);
    }
  }

  /**
   * The plaintext of a stored secret, as the bytes used for signing.
   *
   * @throws IllegalStateException if its key is not configured or the ciphertext was altered
   */
  public byte[] decrypt(WebhookSecret secret) {
    SecretKey key = keys.get(secret.keyId());
    if (key == null) {
      throw new IllegalStateException(
          "webhook encryption key " + secret.keyId() + " is not configured");
    }
    try {
      Cipher cipher = Cipher.getInstance(TRANSFORMATION);
      cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(TAG_BITS, secret.nonce()));
      cipher.updateAAD(associatedData(secret.endpointId(), secret.id()));
      return cipher.doFinal(secret.ciphertext());
    } catch (GeneralSecurityException e) {
      throw new IllegalStateException("webhook secret " + secret.id() + " does not decrypt");
    }
  }

  private static byte[] associatedData(UUID endpointId, UUID secretId) {
    return ("ledgerline-webhook-secret:" + endpointId + ":" + secretId)
        .getBytes(StandardCharsets.US_ASCII);
  }
}
