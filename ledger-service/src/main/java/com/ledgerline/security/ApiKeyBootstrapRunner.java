package com.ledgerline.security;

import java.util.EnumSet;
import java.util.Set;
import java.util.UUID;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.ApplicationArguments;
import org.springframework.boot.ApplicationRunner;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.stereotype.Component;

/**
 * Creates one API key at startup when {@code ledgerline.bootstrap-api-key.enabled=true}, and prints
 * its token once to standard output. The token is deliberately not passed to the logging system.
 */
@Component
@ConditionalOnBooleanProperty("ledgerline.bootstrap-api-key.enabled")
class ApiKeyBootstrapRunner implements ApplicationRunner {

  private final ApiKeyService apiKeys;
  private final String name;
  private final Set<Scope> scopes;
  private final UUID ledgerId;

  ApiKeyBootstrapRunner(
      ApiKeyService apiKeys,
      @Value("${ledgerline.bootstrap-api-key.name:bootstrap}") String name,
      @Value("${ledgerline.bootstrap-api-key.scopes:ledger:read,ledger:post,ledger:admin}")
          String[] scopes,
      @Value("${ledgerline.bootstrap-api-key.ledger-id:#{null}}") UUID ledgerId) {
    this.apiKeys = apiKeys;
    this.name = name;
    this.scopes = EnumSet.noneOf(Scope.class);
    for (String value : scopes) {
      this.scopes.add(
          Scope.fromValue(value.trim())
              .orElseThrow(() -> new IllegalArgumentException("Unknown scope: " + value)));
    }
    this.ledgerId = ledgerId;
  }

  @Override
  public void run(ApplicationArguments args) {
    IssuedApiKey issued = apiKeys.issue(name, scopes, ledgerId);
    System.out.println(
        "Created API key '"
            + name
            + "' id="
            + issued.keyId()
            + " scopes="
            + scopes.stream().map(Scope::value).sorted().toList()
            + (ledgerId == null ? "" : " ledger=" + ledgerId)
            + System.lineSeparator()
            + "Token (shown once, store it now): "
            + issued.token());
  }
}
