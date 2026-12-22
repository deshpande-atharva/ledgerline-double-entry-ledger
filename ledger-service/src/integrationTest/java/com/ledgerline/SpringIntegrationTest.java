package com.ledgerline;

import javax.sql.DataSource;
import org.junit.jupiter.api.BeforeEach;
import org.springframework.beans.factory.annotation.Autowired;

/** Base of every {@code @SpringBootTest}: verifies the injected datasource before each test. */
public abstract class SpringIntegrationTest extends PostgresTestSupport {

  @Autowired protected DataSource dataSource;

  @BeforeEach
  void requireContainerDatasource() {
    ContainerGuard.requireContainer(dataSource);
  }
}
