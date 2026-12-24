package com.ledgerline;

import static com.tngtech.archunit.lang.syntax.ArchRuleDefinition.classes;
import static com.tngtech.archunit.lang.syntax.ArchRuleDefinition.noClasses;

import com.tngtech.archunit.core.domain.JavaClasses;
import com.tngtech.archunit.core.importer.ClassFileImporter;
import java.sql.DriverManager;
import java.util.Properties;
import org.junit.jupiter.api.Test;
import org.springframework.boot.test.context.SpringBootTest;

/** Every integration test must go through the container guard. */
class IntegrationTestConventionsTest {

  private static final JavaClasses INTEGRATION_TESTS =
      new ClassFileImporter()
          .withImportOption(location -> location.contains("/integrationTest/"))
          .importPackages("com.ledgerline");

  @Test
  void integrationTestClassesExtendThePostgresTestSupport() {
    classes()
        .that()
        .haveSimpleNameEndingWith("IT")
        .and()
        .areTopLevelClasses()
        .should()
        .beAssignableTo(PostgresTestSupport.class)
        .allowEmptyShould(false)
        .check(INTEGRATION_TESTS);
  }

  @Test
  void springBootTestsExtendTheGuardedSpringBase() {
    classes()
        .that()
        .areAnnotatedWith(SpringBootTest.class)
        .should()
        .beAssignableTo(SpringIntegrationTest.class)
        .allowEmptyShould(false)
        .check(INTEGRATION_TESTS);
  }

  @Test
  void onlyTheSupportClassOpensRawJdbcConnections() {
    noClasses()
        .that()
        .doNotHaveFullyQualifiedName(PostgresTestSupport.class.getName())
        .should()
        .callMethod(DriverManager.class, "getConnection", String.class, String.class, String.class)
        .orShould()
        .callMethod(DriverManager.class, "getConnection", String.class, Properties.class)
        .check(INTEGRATION_TESTS);
  }
}
