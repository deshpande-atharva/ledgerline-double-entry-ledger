package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;
import org.springframework.boot.builder.SpringApplicationBuilder;

class DatabaseStartupFailureIT {

  @Test
  void startupFailsWhenRuntimeRolePasswordIsWrong() {
    assertThatThrownBy(() -> start(PostgresTestSupport.APP_USER, "wrong-password"))
        .hasStackTraceContaining("Application datasource cannot connect to the database")
        .rootCause()
        .hasMessageContaining("password authentication failed for user \"ledgerline_app\"");
  }

  @Test
  void startupFailsWhenApplicationConnectsAsSuperuser() {
    assertThatThrownBy(() ->
            start(
                PostgresTestSupport.POSTGRES.getUsername(),
                PostgresTestSupport.POSTGRES.getPassword()))
        .hasStackTraceContaining("is connected as superuser role 'postgres'");
  }

  private static void start(String username, String password) {
    new SpringApplicationBuilder(LedgerlineApplication.class)
        .run(
            "--server.port=0",
            "--spring.datasource.url=" + PostgresTestSupport.ledgerlineJdbcUrl(),
            "--spring.datasource.username=" + username,
            "--spring.datasource.password=" + password,
            "--spring.flyway.user=" + PostgresTestSupport.OWNER_USER,
            "--spring.flyway.password=" + PostgresTestSupport.OWNER_PASSWORD)
        .close();
  }
}
