package com.ledgerline.config;

import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import javax.sql.DataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.config.BeanPostProcessor;
import org.springframework.stereotype.Component;

/**
 * Fails application startup unless the application datasource can connect and is connected as a
 * non-superuser role. The connection pool is created lazily, so without this check bad runtime
 * credentials would only surface on the first request. The check runs as soon as the datasource is
 * initialized, before any bean that uses it, so that the failure names the cause whatever touches
 * the database first.
 */
@Component
class RuntimeDatabaseRoleVerifier implements BeanPostProcessor {

  private static final Logger log = LoggerFactory.getLogger(RuntimeDatabaseRoleVerifier.class);

  @Override
  public Object postProcessAfterInitialization(Object bean, String beanName) {
    if (bean instanceof DataSource dataSource && "dataSource".equals(beanName)) {
      verify(dataSource);
    }
    return bean;
  }

  static void verify(DataSource dataSource) {
    String role;
    boolean superuser;
    try (Connection connection = dataSource.getConnection();
        Statement statement = connection.createStatement();
        ResultSet rs =
            statement.executeQuery(
                "SELECT current_user, rolsuper FROM pg_roles WHERE rolname = current_user")) {
      if (!rs.next()) {
        throw new IllegalStateException("Could not determine the application database role");
      }
      role = rs.getString(1);
      superuser = rs.getBoolean(2);
    } catch (SQLException e) {
      throw new IllegalStateException(
          "Application datasource cannot connect to the database: " + e.getMessage(), e);
    }
    if (superuser) {
      throw new IllegalStateException(
          "Application datasource is connected as superuser role '"
              + role
              + "'; configure the least-privilege runtime role instead");
    }
    log.info("Application datasource connected as role '{}'", role);
  }
}
