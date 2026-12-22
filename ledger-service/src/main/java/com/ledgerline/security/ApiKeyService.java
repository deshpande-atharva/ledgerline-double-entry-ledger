package com.ledgerline.security;

import java.security.MessageDigest;
import java.util.Objects;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/** Issues API keys and authenticates presented tokens. */
@Service
public class ApiKeyService {

  private static final byte[] NO_MATCH = new byte[32];

  private final ApiKeyRepository keys;

  ApiKeyService(ApiKeyRepository keys) {
    this.keys = keys;
  }

  /**
   * Creates a key with the given scopes, optionally restricted to one ledger. The returned token is
   * the only copy of the secret.
   */
  @Transactional
  public IssuedApiKey issue(String name, Set<Scope> scopes, UUID ledgerId) {
    Objects.requireNonNull(name, "name");
    if (scopes.isEmpty()) {
      throw new IllegalArgumentException("An API key needs at least one scope");
    }
    UUID keyId = UUID.randomUUID();
    String secret = ApiKeyTokens.newSecret();
    keys.insert(keyId, name, ApiKeyTokens.hash(secret), scopes, ledgerId);
    return new IssuedApiKey(keyId, ApiKeyTokens.format(keyId, secret));
  }

  /**
   * Resolves a token to its key. Unknown, revoked and malformed tokens all yield empty. The secret
   * hash is compared in constant time, and also computed for unknown key ids so that a lookup miss
   * takes about as long as a wrong secret.
   */
  @Transactional(readOnly = true)
  public Optional<ApiKeyPrincipal> authenticate(String token) {
    Optional<ApiKeyTokens.ParsedToken> parsed = ApiKeyTokens.parse(token);
    if (parsed.isEmpty()) {
      return Optional.empty();
    }
    byte[] presented = ApiKeyTokens.hash(parsed.get().secret());
    Optional<ApiKeyRepository.StoredKey> stored = keys.find(parsed.get().keyId());
    byte[] expected = stored.map(ApiKeyRepository.StoredKey::secretHash).orElse(NO_MATCH);
    boolean matches = MessageDigest.isEqual(presented, expected);
    if (stored.isEmpty() || !matches || stored.get().revoked()) {
      return Optional.empty();
    }
    ApiKeyRepository.StoredKey key = stored.get();
    return Optional.of(
        new ApiKeyPrincipal(
            key.id(), key.name(), key.scopes(), Optional.ofNullable(key.ledgerId())));
  }
}
