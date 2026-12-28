package com.ledgerline.chaos.env;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Direct superuser access to the topology's database for the oracle and for deliberate corruption,
 * bypassing Toxiproxy. Every connection first proves it reached the containerized PostgreSQL 18 and
 * not a server installed on the host.
 */
public final class ChaosDatabase {

  private final String url;
  private final String password;

  public ChaosDatabase(ChaosEnvironment environment) {
    this.url = environment.jdbcUrl();
    this.password = environment.superuserPassword();
  }

  public Connection connect() throws SQLException {
    Connection connection = DriverManager.getConnection(url, "postgres", password);
    try (Statement s = connection.createStatement();
        ResultSet rs =
            s.executeQuery(
                "SELECT current_setting('server_version_num')::int, current_setting('data_directory'),"
                    + " host(inet_server_addr())")) {
      rs.next();
      int version = rs.getInt(1);
      String dataDirectory = rs.getString(2);
      String address = rs.getString(3);
      if (version < 180000
          || version >= 190000
          || !dataDirectory.startsWith("/var/lib/postgresql/")
          || address == null
          || address.equals("127.0.0.1")
          || address.equals("::1")) {
        connection.close();
        throw new IllegalStateException(
            "refusing to use a database that is not the topology's container: version=%d data_directory=%s server_address=%s"
                .formatted(version, dataDirectory, address));
      }
    }
    return connection;
  }

  public List<Map<String, Object>> query(String sql) {
    try (Connection c = connect();
        Statement s = c.createStatement();
        ResultSet rs = s.executeQuery(sql)) {
      List<Map<String, Object>> rows = new ArrayList<>();
      int columns = rs.getMetaData().getColumnCount();
      while (rs.next()) {
        Map<String, Object> row = new LinkedHashMap<>();
        for (int i = 1; i <= columns; i++) {
          row.put(rs.getMetaData().getColumnLabel(i), rs.getObject(i));
        }
        rows.add(row);
      }
      return rows;
    } catch (SQLException e) {
      throw new IllegalStateException("query failed: " + sql + ": " + e.getMessage(), e);
    }
  }

  public long count(String sql) {
    Object v = query(sql).getFirst().values().iterator().next();
    return ((Number) v).longValue();
  }

  public List<String> strings(String sql) {
    return query(sql).stream().map(r -> String.valueOf(r.values().iterator().next())).toList();
  }

  public void execute(String... statements) {
    try (Connection c = connect();
        Statement s = c.createStatement()) {
      for (String sql : statements) {
        s.execute(sql);
      }
    } catch (SQLException e) {
      throw new IllegalStateException("statement failed: " + e.getMessage(), e);
    }
  }
}
