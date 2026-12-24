package com.ledgerline.security;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import java.util.ArrayList;
import java.util.EnumSet;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpMethod;

/** Tokens never reach the log output, even with security and web logging at TRACE. */
@SpringBootTest(
    webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
    properties = {
      "logging.level.org.springframework.security=TRACE",
      "logging.level.org.springframework.web=TRACE",
      "logging.level.com.ledgerline=TRACE"
    })
@ExtendWith(OutputCaptureExtension.class)
class ApiKeyLoggingIT extends ApiIntegrationTest {

  @Test
  void tokenSecretsAreNeverLogged(CapturedOutput output) throws Exception {
    IssuedApiKey valid =
        apiKeys.issue("logged", EnumSet.of(Scope.LEDGER_READ, Scope.LEDGER_ADMIN), null);
    IssuedApiKey revoked = apiKeys.issue("revoked-logged", EnumSet.of(Scope.LEDGER_READ), null);
    try (var owner = connectAsOwner();
        var revoke =
            owner.prepareStatement("UPDATE ledger.api_keys SET revoked_at = now() WHERE id = ?")) {
      revoke.setObject(1, revoked.keyId());
      revoke.executeUpdate();
    }
    String wrongSecret = valid.token().substring(0, valid.token().length() - 4) + "AAAA";
    String garbage = "definitely-not-a-token-0123456789abcdef";

    List<String> presented = new ArrayList<>();
    for (String token : List.of(valid.token(), revoked.token(), wrongSecret, garbage)) {
      presented.add(token);
      call(
          HttpMethod.GET,
          "/v1/ledgers/" + java.util.UUID.randomUUID() + "/accounts",
          token,
          Map.of(),
          null);
      call(HttpMethod.GET, "/actuator/prometheus", token, Map.of(), null);
      call(
          HttpMethod.POST, "/v1/ledgers", token, Map.of(), "{\"name\":\"n\",\"currency\":\"USD\"}");
    }
    call(
        HttpMethod.GET,
        "/v1/ledgers/x/accounts",
        null,
        Map.of(HttpHeaders.AUTHORIZATION, "Basic " + valid.token()),
        null);

    assertThat(output.getAll()).as("TRACE logging produced output").contains("Securing GET");
    for (String token : presented) {
      String secret = token.startsWith("ll_") ? token.substring("ll_".length() + 32 + 1) : token;
      assertThat(output.getAll()).doesNotContain(token).doesNotContain(secret);
    }
  }
}
