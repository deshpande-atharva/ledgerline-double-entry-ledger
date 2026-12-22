package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.Map;
import javax.sql.DataSource;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class PostgresContainerIT extends PostgresTestSupport {

  private static final String INSUFFICIENT_PRIVILEGE = "42501";

  @Autowired DataSource dataSource;

  @Autowired JdbcClient jdbc;

  @Test
  void serverIsPostgres18MatchingThePinnedImage() {
    String serverVersion = jdbc.sql("SHOW server_version").query(String.class).single();
    String pinnedVersion = IMAGE.substring(IMAGE.indexOf(':') + 1);

    assertThat(serverVersion).startsWith("18.").startsWith(pinnedVersion);
  }

  @Test
  void flywayAppliedBaselineAsOwnerRole() {
    Map<String, Object> v1 =
        jdbc.sql(
                "SELECT success, installed_by, script FROM ledger.flyway_schema_history"
                    + " WHERE version = '1'")
            .query()
            .singleRow();

    assertThat(v1)
        .containsEntry("success", true)
        .containsEntry("installed_by", OWNER_USER)
        .containsEntry("script", "V1__baseline.sql");
    assertThat(
            jdbc.sql(
                    "SELECT tableowner FROM pg_tables"
                        + " WHERE schemaname = 'ledger' AND tablename = 'schema_info'")
                .query(String.class)
                .single())
        .isEqualTo(OWNER_USER);
    assertThat(
            jdbc.sql("SELECT baseline_version FROM ledger.schema_info")
                .query(String.class)
                .single())
        .isEqualTo("1");
  }

  @Test
  void applicationDatasourceConnectsAsNonSuperuserRuntimeRole() {
    Map<String, Object> session =
        jdbc.sql(
                "SELECT current_user AS current_user_name, session_user AS session_user_name,"
                    + " r.rolsuper, r.rolcreatedb, r.rolcreaterole, current_database() AS db"
                    + " FROM pg_roles r WHERE r.rolname = current_user")
            .query()
            .singleRow();

    assertThat(session)
        .containsEntry("current_user_name", APP_USER)
        .containsEntry("session_user_name", APP_USER)
        .containsEntry("rolsuper", false)
        .containsEntry("rolcreatedb", false)
        .containsEntry("rolcreaterole", false)
        .containsEntry("db", DATABASE);
  }

  @Test
  void defaultPrivilegesGrantOnlySelectAndInsertToRuntimeRole() {
    Map<String, Object> privileges =
        jdbc.sql(
                "SELECT"
                    + " has_table_privilege(:role, 'ledger.schema_info', 'SELECT') AS can_select,"
                    + " has_table_privilege(:role, 'ledger.schema_info', 'INSERT') AS can_insert,"
                    + " has_table_privilege(:role, 'ledger.schema_info', 'UPDATE') AS can_update,"
                    + " has_table_privilege(:role, 'ledger.schema_info', 'DELETE') AS can_delete,"
                    + " has_table_privilege(:role, 'ledger.schema_info', 'TRUNCATE') AS can_truncate,"
                    + " has_schema_privilege(:role, 'ledger', 'CREATE') AS can_create_in_ledger,"
                    + " has_schema_privilege(:role, 'public', 'CREATE') AS can_create_in_public")
            .param("role", APP_USER)
            .query()
            .singleRow();

    assertThat(privileges)
        .containsEntry("can_select", true)
        .containsEntry("can_insert", true)
        .containsEntry("can_update", false)
        .containsEntry("can_delete", false)
        .containsEntry("can_truncate", false)
        .containsEntry("can_create_in_ledger", false)
        .containsEntry("can_create_in_public", false);
  }

  @ParameterizedTest
  @ValueSource(
      strings = {
        "CREATE TABLE ledger.should_fail (id bigint PRIMARY KEY)",
        "CREATE TABLE public.should_fail (id bigint PRIMARY KEY)",
        "CREATE SCHEMA should_fail",
        "ALTER TABLE ledger.schema_info ADD COLUMN should_fail text",
        "DROP TABLE ledger.schema_info",
        "TRUNCATE ledger.schema_info",
        "UPDATE ledger.schema_info SET baseline_version = 'x'",
        "DELETE FROM ledger.schema_info"
      })
  void runtimeRoleIsDeniedDdlAndMutationOfExistingRows(String statement) throws SQLException {
    try (Connection connection = dataSource.getConnection();
        Statement sql = connection.createStatement()) {
      assertThatThrownBy(() -> sql.execute(statement))
          .isInstanceOfSatisfying(
              SQLException.class,
              e -> assertThat(e.getSQLState()).isEqualTo(INSUFFICIENT_PRIVILEGE));
    }
  }

  @Test
  void ownerRoleOwnsLedgerSchemaButIsNotSuperuser() throws SQLException {
    try (Connection connection = connectAsOwner();
        Statement sql = connection.createStatement();
        ResultSet rs =
            sql.executeQuery(
                "SELECT n.nspowner::regrole::text AS schema_owner, r.rolsuper"
                    + " FROM pg_namespace n JOIN pg_roles r ON r.rolname = current_user"
                    + " WHERE n.nspname = 'ledger'")) {
      assertThat(rs.next()).isTrue();
      assertThat(rs.getString("schema_owner")).isEqualTo(OWNER_USER);
      assertThat(rs.getBoolean("rolsuper")).isFalse();
    }
  }
}
