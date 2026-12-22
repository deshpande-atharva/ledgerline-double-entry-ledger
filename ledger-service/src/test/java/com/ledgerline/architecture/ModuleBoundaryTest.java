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
  void apiDoesNotReachPersistenceOrJdbc() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.api..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..",
            "org.springframework.jdbc..",
            "java.sql..",
            "javax.sql..")
        .check(CLASSES);
  }

  @Test
  void nothingDependsOnTheApi() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.api..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAPackage("com.ledgerline.api..")
        .check(CLASSES);
  }

  @Test
  void controllersLiveOnlyInTheApi() {
    classes()
        .that()
        .areAnnotatedWith(org.springframework.web.bind.annotation.RestController.class)
        .or()
        .areAnnotatedWith(org.springframework.web.bind.annotation.RestControllerAdvice.class)
        .should()
        .resideInAPackage("com.ledgerline.api..")
        .check(CLASSES);
  }

  @Test
  void ledgerDoesNotDependOnOuterModules() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.ledger..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.api..", "com.ledgerline.security..", "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void securityDependsOnNoOtherFeatureModule() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.security..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.api..",
            "com.ledgerline.verification..",
            "com.ledgerline.ledger.application..",
            "com.ledgerline.ledger.persistence..")
        .check(CLASSES);
  }

  @Test
  void verificationUsesTheLedgerOnlyThroughItsApplicationLayer() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.verification..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.ledger.persistence..")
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
