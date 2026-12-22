package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;
import org.springframework.boot.builder.SpringApplicationBuilder;

class DatabaseStartupFailureIT extends PostgresTestSupport {

  @Test
  void startupFailsWhenRuntimeRolePasswordIsWrong() {
    assertThatThrownBy(() -> start(APP_USER, "wrong-password"))
        .hasStackTraceContaining("Application datasource cannot connect to the database")
        .rootCause()
        .hasMessageContaining("password authentication failed for user \"ledgerline_app\"");
  }

  @Test
  void startupFailsWhenApplicationConnectsAsSuperuser() {
    assertThatThrownBy(() -> start(POSTGRES.getUsername(), POSTGRES.getPassword()))
        .hasStackTraceContaining("is connected as superuser role 'postgres'");
  }

  private static void start(String username, String password) {
    new SpringApplicationBuilder(LedgerlineApplication.class)
        .run(applicationArgs(username, password).toArray(String[]::new))
        .close();
  }
}
