package com.ledgerline.security;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.PostgresTestSupport;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;
import org.springframework.context.ConfigurableApplicationContext;

/** The opt-in bootstrap path creates one key and prints its token exactly once. */
@ExtendWith(OutputCaptureExtension.class)
class ApiKeyBootstrapIT extends PostgresTestSupport {

  private static final Pattern TOKEN = Pattern.compile("ll_[0-9a-f]{32}_[A-Za-z0-9_-]{43}");

  @Test
  void bootstrapPrintsAWorkingTokenOnceAndOnlyWhenEnabled(CapturedOutput output) {
    try (ConfigurableApplicationContext disabled = startApplication()) {
      assertThat(TOKEN.matcher(output.getAll()).find()).isFalse();
    }

    String token;
    try (ConfigurableApplicationContext enabled =
        startApplication(
            "--ledgerline.bootstrap-api-key.enabled=true",
            "--ledgerline.bootstrap-api-key.name=bootstrap-it",
            "--ledgerline.bootstrap-api-key.scopes=ledger:read")) {
      Matcher matcher = TOKEN.matcher(output.getAll());
      assertThat(matcher.find()).isTrue();
      token = matcher.group();
      assertThat(matcher.find()).as("token printed more than once").isFalse();
      assertThat(output.getOut()).contains("Token (shown once, store it now): " + token);
      assertThat(output.getErr()).doesNotContain(token);

      ApiKeyPrincipal principal =
          enabled.getBean(ApiKeyService.class).authenticate(token).orElseThrow();
      assertThat(principal.name()).isEqualTo("bootstrap-it");
      assertThat(List.copyOf(principal.scopes())).containsExactly(Scope.LEDGER_READ);
      assertThat(principal.ledgerId()).isEmpty();
    }
  }
}
