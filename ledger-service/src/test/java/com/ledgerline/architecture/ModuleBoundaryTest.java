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
        .resideOutsideOfPackages(
            "com.ledgerline.ledger.persistence..", "com.ledgerline.payments.persistence..")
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
            "com.ledgerline.payments.persistence..",
            "com.ledgerline.webhooks.persistence..",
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
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.verification..",
            "com.ledgerline.payments..",
            "com.ledgerline.settlement..")
        .check(CLASSES);
  }

  @Test
  void paymentsUseTheLedgerOnlyThroughItsApplicationLayerAndDomain() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.payments..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..",
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void paymentsDomainIsFreeOfSpringJdbcAndHttp() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.payments.domain..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.payments.domain..",
            "com.ledgerline.ledger.domain..",
            "com.ledgerline.shared.money..",
            "java.lang..",
            "java.util..",
            "java.time..",
            "java.math..")
        .check(CLASSES);
  }

  @Test
  void paymentsPersistenceIsUsedOnlyByThePaymentsApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.payments.persistence..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.payments.persistence..", "com.ledgerline.payments.application..")
        .check(CLASSES);
  }

  @Test
  void theProcessorAdapterIsReachedOnlyThroughItsPort() {
    noClasses()
        .that()
        .resideOutsideOfPackage("com.ledgerline.payments.adapter..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("com.ledgerline.payments.adapter..")
        .check(CLASSES);
  }

  @Test
  void onlyTheProcessorAdapterSpeaksHttpOrUsesTheCircuitBreaker() {
    noClasses()
        .that()
        .resideOutsideOfPackage("com.ledgerline.payments.adapter..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage("java.net.http..", "io.github.resilience4j..")
        .check(CLASSES);
  }

  @Test
  void verificationUsesPaymentsOnlyThroughTheirApplicationLayer() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.verification..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.payments.persistence..", "com.ledgerline.payments.adapter..")
        .check(CLASSES);
  }

  @Test
  void theServiceSharesNoCodeWithTheProcessorSimulator() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("io.ledgerline.simulator..")
        .check(CLASSES);
  }

  @Test
  void paymentLayersAreFreeOfCycles() {
    slices().matching("com.ledgerline.payments.(*)..").should().beFreeOfCycles().check(CLASSES);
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
  void onlyFeatureApplicationServicesWriteTheOutbox() {
    classes()
        .that()
        .haveFullyQualifiedName("com.ledgerline.outbox.OutboxWriter")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.outbox..",
            "com.ledgerline.ledger.application..",
            "com.ledgerline.payments.application..",
            "com.ledgerline.settlement.application..",
            "com.ledgerline.payouts.application..",
            "com.ledgerline.reconciliation.application..",
            "com.ledgerline.approvals.application..")
        .check(CLASSES);
  }

  @Test
  void outboxDependsOnNoFeatureModule() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.outbox..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger..",
            "com.ledgerline.payments..",
            "com.ledgerline.consumer..",
            "com.ledgerline.activity..",
            "com.ledgerline.webhooks..",
            "com.ledgerline.api..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void consumerFrameworkDependsOnNoFeatureModule() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.consumer..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger..",
            "com.ledgerline.payments..",
            "com.ledgerline.activity..",
            "com.ledgerline.webhooks..",
            "com.ledgerline.api..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void ledgerAndPaymentsDoNotDependOnEventConsumers() {
    noClasses()
        .that()
        .resideInAnyPackage("com.ledgerline.ledger..", "com.ledgerline.payments..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.consumer..", "com.ledgerline.activity..", "com.ledgerline.webhooks..")
        .check(CLASSES);
  }

  @Test
  void projectionReachesPaymentsOnlyThroughTheirApplicationLayer() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.activity..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.payments.persistence..",
            "com.ledgerline.payments.adapter..",
            "com.ledgerline.ledger.persistence..",
            "com.ledgerline.api..")
        .check(CLASSES);
  }

  @Test
  void onlyTheEventModulesUseKafka() {
    noClasses()
        .that()
        .resideOutsideOfPackages(
            "com.ledgerline.outbox..",
            "com.ledgerline.consumer..",
            "com.ledgerline.activity..",
            "com.ledgerline.webhooks.application..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage("org.apache.kafka..", "org.springframework.kafka..", "io.confluent..")
        .check(CLASSES);
  }

  @Test
  void webhookDomainIsFreeOfSpringJdbcAndHttpClients() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.webhooks.domain..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.webhooks.domain..",
            "java.lang..",
            "java.util..",
            "java.time..",
            "java.net..",
            "java.nio..",
            "java.security..",
            "javax.crypto..")
        .check(CLASSES);
  }

  @Test
  void webhookPersistenceIsUsedOnlyByTheWebhookApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.webhooks.persistence..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.webhooks.persistence..", "com.ledgerline.webhooks.application..")
        .check(CLASSES);
  }

  @Test
  void theWebhookHttpClientIsReachedOnlyThroughItsPort() {
    noClasses()
        .that()
        .resideOutsideOfPackage("com.ledgerline.webhooks.http..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("com.ledgerline.webhooks.http..")
        .check(CLASSES);
  }

  @Test
  void onlyTheWebhookHttpClientUsesApacheHttpClient() {
    noClasses()
        .that()
        .resideOutsideOfPackage("com.ledgerline.webhooks.http..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("org.apache.hc..")
        .check(CLASSES);
  }

  @Test
  void webhooksUseOtherModulesOnlyThroughTheirApplicationLayerAndDomain() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.webhooks..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..",
            "com.ledgerline.payments.persistence..",
            "com.ledgerline.payments.adapter..",
            "com.ledgerline.activity..",
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void webhookLayersAreFreeOfCycles() {
    slices().matching("com.ledgerline.webhooks.(*)..").should().beFreeOfCycles().check(CLASSES);
  }

  @Test
  void settlementUsesOtherModulesOnlyThroughTheirApplicationLayerAndDomain() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.settlement..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..",
            "com.ledgerline.payments.persistence..",
            "com.ledgerline.payments.adapter..",
            "com.ledgerline.webhooks..",
            "com.ledgerline.activity..",
            "com.ledgerline.consumer..",
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void ledgerPaymentsAndWebhooksDoNotDependOnSettlement() {
    noClasses()
        .that()
        .resideInAnyPackage(
            "com.ledgerline.ledger..", "com.ledgerline.payments..", "com.ledgerline.webhooks..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("com.ledgerline.settlement..")
        .check(CLASSES);
  }

  @Test
  void settlementDomainIsFreeOfSpringJdbcAndBatch() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.settlement.domain..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.settlement.domain..",
            "com.ledgerline.ledger.domain..",
            "com.ledgerline.shared.money..",
            "java.lang..",
            "java.util..",
            "java.time..",
            "java.math..")
        .check(CLASSES);
  }

  @Test
  void settlementPersistenceIsUsedOnlyByTheSettlementApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.settlement.persistence..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.settlement.persistence..", "com.ledgerline.settlement.application..")
        .check(CLASSES);
  }

  @Test
  void onlyTheSettlementPayoutAndReconciliationApplicationLayersUseSpringBatch() {
    noClasses()
        .that()
        .resideOutsideOfPackages(
            "com.ledgerline.settlement.application..",
            "com.ledgerline.payouts.application..",
            "com.ledgerline.reconciliation.application..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("org.springframework.batch..")
        .check(CLASSES);
  }

  @Test
  void settlementLayersAreFreeOfCycles() {
    slices().matching("com.ledgerline.settlement.(*)..").should().beFreeOfCycles().check(CLASSES);
  }

  @Test
  void payoutsUseOtherModulesOnlyThroughTheirApplicationLayerAndDomain() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.payouts..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..",
            "com.ledgerline.payments.persistence..",
            "com.ledgerline.payments.adapter..",
            "com.ledgerline.settlement.persistence..",
            "com.ledgerline.webhooks..",
            "com.ledgerline.activity..",
            "com.ledgerline.consumer..",
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void noOtherFeatureModuleDependsOnPayouts() {
    noClasses()
        .that()
        .resideInAnyPackage(
            "com.ledgerline.ledger..",
            "com.ledgerline.payments..",
            "com.ledgerline.settlement..",
            "com.ledgerline.webhooks..")
        .should()
        .dependOnClassesThat()
        .resideInAPackage("com.ledgerline.payouts..")
        .check(CLASSES);
  }

  @Test
  void payoutDomainIsFreeOfSpringJdbcAndBatch() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.payouts.domain..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.payouts.domain..",
            "com.ledgerline.settlement.domain..",
            "com.ledgerline.shared.money..",
            "java.lang..",
            "java.util..",
            "java.time..",
            "java.math..",
            "java.nio.charset..",
            "java.security..")
        .check(CLASSES);
  }

  @Test
  void payoutPersistenceIsUsedOnlyByThePayoutApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.payouts.persistence..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.payouts.persistence..", "com.ledgerline.payouts.application..")
        .check(CLASSES);
  }

  @Test
  void payoutLayersAreFreeOfCycles() {
    slices().matching("com.ledgerline.payouts.(*)..").should().beFreeOfCycles().check(CLASSES);
  }

  @Test
  void topLevelModulesAreFreeOfCycles() {
    slices().matching("com.ledgerline.(*)..").should().beFreeOfCycles().check(CLASSES);
  }

  @Test
  void ledgerLayersAreFreeOfCycles() {
    slices().matching("com.ledgerline.ledger.(*)..").should().beFreeOfCycles().check(CLASSES);
  }

  @Test
  void reconciliationUsesOtherModulesOnlyThroughTheirApplicationLayerAndDomain() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.reconciliation..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..",
            "com.ledgerline.payments.persistence..",
            "com.ledgerline.payments.adapter..",
            "com.ledgerline.settlement.persistence..",
            "com.ledgerline.payouts.persistence..",
            "com.ledgerline.webhooks..",
            "com.ledgerline.activity..",
            "com.ledgerline.consumer..",
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void onlyTheApiTheVerifierAndApprovalsDependOnReconciliation() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.reconciliation..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.reconciliation..",
            "com.ledgerline.api..",
            "com.ledgerline.verification..",
            "com.ledgerline.approvals.application..")
        .check(CLASSES);
  }

  @Test
  void approvalsUseOtherModulesOnlyThroughTheirApplicationLayerAndDomain() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.approvals..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.ledger.persistence..",
            "com.ledgerline.reconciliation.persistence..",
            "com.ledgerline.payments.persistence..",
            "com.ledgerline.payments.adapter..",
            "com.ledgerline.settlement..",
            "com.ledgerline.payouts..",
            "com.ledgerline.webhooks..",
            "com.ledgerline.activity..",
            "com.ledgerline.consumer..",
            "com.ledgerline.api..",
            "com.ledgerline.security..",
            "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void onlyTheApiAndTheVerifierDependOnApprovals() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.approvals..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.approvals..", "com.ledgerline.api..", "com.ledgerline.verification..")
        .check(CLASSES);
  }

  @Test
  void approvalsDomainIsFreeOfSpringJdbcAndJson() {
    noClasses()
        .that()
        .resideInAPackage("com.ledgerline.approvals.domain..")
        .should()
        .dependOnClassesThat()
        .resideInAnyPackage(INFRASTRUCTURE)
        .check(CLASSES);
  }

  @Test
  void approvalsPersistenceIsUsedOnlyByTheApprovalsApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.approvals.persistence..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.approvals.persistence..", "com.ledgerline.approvals.application..")
        .check(CLASSES);
  }

  @Test
  void approvalLayersAreFreeOfCycles() {
    slices().matching("com.ledgerline.approvals.(*)..").should().beFreeOfCycles().check(CLASSES);
  }

  @Test
  void reconciliationDomainIsFreeOfSpringJdbcAndBatch() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.reconciliation.domain..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.reconciliation.domain..",
            "java.lang..",
            "java.util..",
            "java.time..",
            "java.math..",
            "java.nio.charset..",
            "java.security..")
        .check(CLASSES);
  }

  @Test
  void theIso20022AdapterReadsXmlOnlyThroughTheJdkAndIsUsedByTheApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.reconciliation.iso20022..")
        .should()
        .onlyDependOnClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.reconciliation.iso20022..",
            "com.ledgerline.reconciliation.domain..",
            "java.lang..",
            "java.util..",
            "java.time..",
            "java.math..",
            "java.io..",
            "java.net..",
            "javax.xml..",
            "org.xml.sax..")
        .check(CLASSES);
    classes()
        .that()
        .resideInAPackage("com.ledgerline.reconciliation.iso20022..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.reconciliation.iso20022..",
            "com.ledgerline.reconciliation.application..")
        .check(CLASSES);
  }

  @Test
  void reconciliationPersistenceIsUsedOnlyByTheReconciliationApplicationLayer() {
    classes()
        .that()
        .resideInAPackage("com.ledgerline.reconciliation.persistence..")
        .should()
        .onlyHaveDependentClassesThat()
        .resideInAnyPackage(
            "com.ledgerline.reconciliation.persistence..",
            "com.ledgerline.reconciliation.application..")
        .check(CLASSES);
  }

  @Test
  void reconciliationLayersAreFreeOfCycles() {
    slices()
        .matching("com.ledgerline.reconciliation.(*)..")
        .should()
        .beFreeOfCycles()
        .check(CLASSES);
  }
}
