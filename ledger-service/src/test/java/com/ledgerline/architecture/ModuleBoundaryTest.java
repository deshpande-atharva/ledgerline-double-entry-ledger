package com.ledgerline.architecture;

import static com.tngtech.archunit.lang.syntax.ArchRuleDefinition.classes;
import static com.tngtech.archunit.lang.syntax.ArchRuleDefinition.noClasses;
import static com.tngtech.archunit.library.dependencies.SlicesRuleDefinition.slices;

import com.tngtech.archunit.core.domain.JavaClasses;
import com.tngtech.archunit.core.importer.ClassFileImporter;
import com.tngtech.archunit.core.importer.ImportOption;
import org.junit.jupiter.api.Test;

class ModuleBoundaryTest {

  private static final JavaClasses CLASSES =
      new ClassFileImporter()
          .withImportOption(ImportOption.Predefined.DO_NOT_INCLUDE_TESTS)
          .importPackages("com.ledgerline");

  private static final String[] INFRASTRUCTURE = {
    "org.springframework..",
    "java.sql..",
    "javax.sql..",
    "org.postgresql..",
    "org.flywaydb..",
    "tools.jackson..",
    "com.fasterxml.jackson..",
    "jakarta.persistence..",
    "com.zaxxer.."
  };

  @Test
  void domainAndMoneyAreFreeOfInfrastructure() {
    noClasses()
        .that()
        .resideInAnyPackage("com.ledgerline.ledger.domain..", "com.ledgerline.shared.money..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(INFRASTRUCTURE)
        .check(CLASSES);
  }

  @Test
  void domainDependsOnlyOnItselfMoneyAndTheJdk() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.ledger.domain..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.domain..", "com.ledgerline.shared.money..", "java..")
        .check(CLASSES);
  }

  @Test
  void moneyDependsOnlyOnTheJdk() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.shared.money..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage("com.ledgerline.shared.money..", "java..")
        .check(CLASSES);
  }

  @Test
  void persistenceIsUsedOnlyByTheApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.ledger.persistence..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..", "com.ledgerline.ledger.application..")
        .check(CLASSES);
  }

  @Test
  void onlyPersistenceUsesTheJdbcDriverDirectly() {
    noClasses()
        .that()
        .resideOutsideOfPackage("com.ledgerline.ledger.persistence..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("org.postgresql..")
        .check(CLASSES);
  }

  @Test
  void configurationIsNotADependencyOfLedgerOrSharedCode() {
    noClasses()
        .that()
        .resideInAnyPackage("com.ledgerline.ledger..", "com.ledgerline.shared..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("com.ledgerline.config..")
        .check(CLASSES);
  }

  @Test
  void topLevelModulesAreFreeOfCycles() {
    slices().matching("com.ledgerline.(*)..").should().beFreeOfCycles().check(CLASSES);
  }

  @Test
  void ledgerLayersAreFreeOfCycles() {
    slices().matching("com.ledgerline.ledger.(*)..").should().beFreeOfCycles().check(CLASSES);
  }
}
