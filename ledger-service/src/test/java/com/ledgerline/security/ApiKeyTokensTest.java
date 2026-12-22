package com.ledgerline.security;

import static org.assertj.core.api.Assertions.assertThat;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.Base64;
import java.util.HashSet;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class ApiKeyTokensTest {

  @Test
  void secretsCarryThirtyTwoRandomBytesAsUnpaddedBase64Url() {
    Set<String> secrets = new HashSet<>();
    for (int i = 0; i < 1_000; i++) {
      String secret = ApiKeyTokens.newSecret();
      assertThat(secret).hasSize(43).matches("[A-Za-z0-9_-]+");
      assertThat(Base64.getUrlDecoder().decode(secret)).hasSize(ApiKeyTokens.SECRET_BYTES);
      secrets.add(secret);
    }
    assertThat(secrets).hasSize(1_000);
  }

  @Test
  void formattedTokensParseBackToTheirParts() {
    UUID keyId = UUID.randomUUID();
    String secret = ApiKeyTokens.newSecret();

    String token = ApiKeyTokens.format(keyId, secret);

    assertThat(token).isEqualTo("ll_" + keyId.toString().replace("-", "") + "_" + secret);
    ApiKeyTokens.ParsedToken parsed = ApiKeyTokens.parse(token).orElseThrow();
    assertThat(parsed.keyId()).isEqualTo(keyId);
    assertThat(parsed.secret()).isEqualTo(secret);
  }

  @Test
  void malformedTokensDoNotParse() {
    String valid = ApiKeyTokens.format(UUID.randomUUID(), ApiKeyTokens.newSecret());
    for (String token :
        new String[] {
          null,
          "",
          "ll_",
          valid + "A",
          valid.substring(0, valid.length() - 1),
          valid.replace("ll_", "lk_"),
          valid.toUpperCase(),
          " " + valid,
          valid.replace('_', '-'),
          valid.substring(0, 40) + "+" + valid.substring(41)
        }) {
      assertThat(ApiKeyTokens.parse(token)).as(String.valueOf(token)).isEmpty();
    }
  }

  @Test
  void hashIsSha256OfTheSecret() throws Exception {
    String secret = ApiKeyTokens.newSecret();

    assertThat(ApiKeyTokens.hash(secret))
        .hasSize(32)
        .isEqualTo(
            MessageDigest.getInstance("SHA-256")
                .digest(secret.getBytes(StandardCharsets.US_ASCII)));
  }

  @Test
  void parsedTokenNeverPrintsItsSecret() {
    String secret = ApiKeyTokens.newSecret();
    ApiKeyTokens.ParsedToken parsed =
        ApiKeyTokens.parse(ApiKeyTokens.format(UUID.randomUUID(), secret)).orElseThrow();

    assertThat(parsed.toString()).doesNotContain(secret);
  }

  @Test
  void issuedKeyNeverPrintsItsToken() {
    UUID keyId = UUID.randomUUID();
    String token = ApiKeyTokens.format(keyId, ApiKeyTokens.newSecret());
    IssuedApiKey issued = new IssuedApiKey(keyId, token);

    assertThat(issued.toString()).doesNotContain(token.substring(36));
  }
}
