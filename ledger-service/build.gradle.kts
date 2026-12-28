import java.time.Duration

plugins {
    java
    `jvm-test-suite`
    alias(libs.plugins.spring.boot)
    alias(libs.plugins.spotless)
}

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(21)
    }
}

repositories {
    mavenCentral()
    maven {
        url = uri("https://packages.confluent.io/maven/")
        content { includeGroup("io.confluent") }
    }
}

val generateAvro =
    tasks.register<AvroCompile>("generateAvro") {
        description = "Generates Java classes for the event schemas."
        schemaDir = layout.projectDirectory.dir("src/main/avro")
        parseFirst = listOf("EventEnvelope.avsc", "RefundsSummary.avsc")
        outputDir = layout.buildDirectory.dir("generated/sources/avro")
    }

sourceSets.named("main") {
    java.srcDir(generateAvro)
}

tasks.register<JavaExec>("registerSchemas") {
    group = "events"
    description =
        "Registers the event schemas with a Schema Registry (-PschemaRegistryUrl=...), failing on" +
        " any schema that is not FULL_TRANSITIVE compatible with its subject."
    classpath = sourceSets["main"].runtimeClasspath
    mainClass = "com.ledgerline.outbox.SchemaRegistrar"
    args(providers.gradleProperty("schemaRegistryUrl").orElse("http://localhost:8081").get())
}

dependencies {
    implementation(platform(org.springframework.boot.gradle.plugin.SpringBootPlugin.BOM_COORDINATES))
    implementation(libs.spring.boot.starter.webmvc)
    implementation(libs.spring.boot.starter.validation)
    implementation(libs.spring.boot.starter.jdbc)
    implementation(libs.spring.boot.starter.actuator)
    implementation(libs.spring.boot.starter.flyway)
    implementation(libs.flyway.database.postgresql)
    implementation(libs.postgresql)
    implementation(libs.spring.boot.starter.security)
    implementation(libs.springdoc.openapi.webmvc.api)
    implementation(libs.resilience4j.circuitbreaker)
    implementation(libs.resilience4j.micrometer)
    implementation(libs.httpclient5)
    implementation(libs.spring.boot.starter.batch.jdbc)
    implementation(libs.spring.boot.starter.kafka)
    implementation(libs.avro)
    implementation(libs.kafka.avro.serializer) {
        exclude(group = "org.apache.kafka", module = "kafka-clients")
    }
    runtimeOnly(libs.micrometer.registry.prometheus)
}

tasks.withType<JavaCompile>().configureEach {
    options.encoding = "UTF-8"
    options.compilerArgs.addAll(listOf("-parameters", "-Xlint:all"))
}

val postgresImage = "postgres:${libs.versions.postgres.get()}"
val kafkaImage = "apache/kafka:${libs.versions.kafka.image.get()}"
val schemaRegistryImage = "confluentinc/cp-schema-registry:${libs.versions.schema.registry.image.get()}"
val postgresInitDir = rootProject.layout.projectDirectory.dir("docker/postgres/init").asFile.absolutePath
val composeFile = rootProject.layout.projectDirectory.file("docker/compose.yaml").asFile.absolutePath

springBoot {
    buildInfo {
        excludes = setOf("time")
    }
}

tasks.named<org.springframework.boot.gradle.tasks.run.BootRun>("bootRun") {
    workingDir = rootProject.layout.projectDirectory.asFile
}

val testMethodTimeout = providers.gradleProperty("testMethodTimeout").getOrElse("5m")
val studyMethodTimeout = providers.gradleProperty("studyMethodTimeout").getOrElse("30m")
val testTaskTimeout =
    Duration.ofMinutes(providers.gradleProperty("testTaskTimeoutMinutes").getOrElse("45").toLong())

val webhookSchemas = rootProject.layout.projectDirectory.dir("docs/api/webhooks").asFile
val openApiSpec = rootProject.layout.projectDirectory.file("docs/api/openapi.yaml").asFile
val updateOpenApiSpec = providers.gradleProperty("updateOpenApiSpec").getOrElse("false")

val schemaHistoryDir = layout.projectDirectory.dir("src/main/avro-history").asFile
val updateSchemaHistory = providers.gradleProperty("updateSchemaHistory").getOrElse("false")

testing {
    suites {
        named<JvmTestSuite>("test") {
            useJUnitJupiter()
            dependencies {
                implementation(platform(org.springframework.boot.gradle.plugin.SpringBootPlugin.BOM_COORDINATES))
                implementation(libs.spring.boot.starter.test)
                implementation(libs.jqwik)
                implementation(libs.archunit)
                implementation(libs.wiremock.standalone)
                implementation(libs.json.schema.validator)
                implementation(project(":processor-simulator"))
                runtimeOnly(libs.junit.platform.launcher)
            }
            targets.all {
                testTask.configure {
                    useJUnitPlatform { excludeTags("timeout-probe", "official-camt-schema") }
                    timeout = testTaskTimeout
                    systemProperty("junit.jupiter.execution.timeout.default", testMethodTimeout)
                    systemProperty("ledgerline.postgres.image", postgresImage)
                    systemProperty("ledgerline.compose.file", composeFile)
                    systemProperty("ledgerline.webhook.schemas", webhookSchemas.absolutePath)
                    inputs.file(composeFile)
                    inputs.dir(webhookSchemas).withPropertyName("webhookSchemas")
                    inputs.file(webhookSchemas.resolveSibling("WEBHOOKS.md"))
                        .withPropertyName("webhookGuide")
                    systemProperty("ledgerline.repository.root", rootProject.projectDir.absolutePath)
                    inputs.file(rootProject.layout.projectDirectory.file("README.md"))
                        .withPropertyName("readme")
                    inputs.dir(rootProject.layout.projectDirectory.dir("docs"))
                        .withPropertyName("publicDocs")
                }
            }
        }

        register<JvmTestSuite>("integrationTest") {
            useJUnitJupiter()
            dependencies {
                implementation(project())
                implementation(platform(org.springframework.boot.gradle.plugin.SpringBootPlugin.BOM_COORDINATES))
                implementation(libs.spring.boot.starter.test)
                implementation(libs.testcontainers.postgresql)
                implementation(libs.testcontainers.junit.jupiter)
                implementation(libs.testcontainers.kafka)
                implementation(project(":processor-simulator"))
                implementation(libs.jqwik)
                implementation(libs.archunit)
                implementation(libs.json.schema.validator)
                runtimeOnly(libs.junit.platform.launcher)
            }
            targets.all {
                testTask.configure {
                    shouldRunAfter(tasks.named("test"))
                    useJUnitPlatform { excludeTags("study", "upgrade-fixture") }
                    timeout = testTaskTimeout
                    systemProperty("junit.jupiter.execution.timeout.default", testMethodTimeout)
                    systemProperty("ledgerline.postgres.image", postgresImage)
                    systemProperty("ledgerline.postgres.init-dir", postgresInitDir)
                    systemProperty("ledgerline.openapi.spec", openApiSpec.absolutePath)
                    systemProperty("ledgerline.openapi.update", updateOpenApiSpec)
                    systemProperty("ledgerline.webhook.schemas", webhookSchemas.absolutePath)
                    inputs.dir(webhookSchemas).withPropertyName("webhookSchemas")
                    inputs.dir(postgresInitDir)
                    inputs.files(openApiSpec).withPropertyName("openApiSpec")
                    inputs.property("updateOpenApiSpec", updateOpenApiSpec)
                }
            }
        }
    }
}

val integrationTestSources = sourceSets.named("integrationTest")

testing {
    suites {
        register<JvmTestSuite>("chaosTest") {
            useJUnitJupiter()
            dependencies {
                implementation(project())
                implementation(platform(org.springframework.boot.gradle.plugin.SpringBootPlugin.BOM_COORDINATES))
                implementation(libs.spring.boot.starter.test)
                implementation(project(":processor-simulator"))
                runtimeOnly(libs.junit.platform.launcher)
            }
            targets.all {
                testTask.configure {
                    description =
                        "Runs the fault-injection scenarios and the restore drill against the chaos" +
                            " Compose profile; needs Docker. Not part of check."
                    useJUnitPlatform { includeTags("chaos") }
                    timeout = Duration.ofHours(4)
                    systemProperty("junit.jupiter.execution.timeout.default", "40m")
                    systemProperty("ledgerline.repository.root", rootProject.projectDir.absolutePath)
                    systemProperty("ledgerline.compose.file", composeFile)
                    maxParallelForks = 1
                    outputs.upToDateWhen { false }
                }
            }
        }
    }
}

configurations.named("chaosTestImplementation") {
    extendsFrom(configurations.implementation.get())
}
configurations.named("chaosTestRuntimeOnly") {
    extendsFrom(configurations.runtimeOnly.get())
}

tasks.register<JavaExec>("chaosDemo") {
    group = "verification"
    description =
        "Brings up the chaos Compose profile, drives a short workload, injects a sequence of faults," +
            " waits for convergence, prints the correctness summary and tears the environment down."
    classpath = sourceSets["chaosTest"].runtimeClasspath
    mainClass = "com.ledgerline.chaos.demo.ChaosDemo"
    workingDir = rootProject.projectDir
    systemProperty("ledgerline.repository.root", rootProject.projectDir.absolutePath)
    systemProperty("ledgerline.compose.file", composeFile)
}

tasks.register<Test>("concurrencyStudy") {
    description = "Runs the concurrency study workloads against a PostgreSQL container."
    group = "verification"
    testClassesDirs = integrationTestSources.get().output.classesDirs
    classpath = integrationTestSources.get().runtimeClasspath
    useJUnitPlatform { includeTags("study") }
    timeout = testTaskTimeout
    systemProperty("junit.jupiter.execution.timeout.default", studyMethodTimeout)
    shouldRunAfter(tasks.named("integrationTest"))
    systemProperty("ledgerline.postgres.image", postgresImage)
    systemProperty("ledgerline.postgres.init-dir", postgresInitDir)
    systemProperty("ledgerline.openapi.spec", openApiSpec.absolutePath)
    systemProperty("ledgerline.openapi.update", "false")
    outputs.upToDateWhen { false }
}

tasks.register<Test>("kafkaTest") {
    description = "Runs only the event tests against Kafka, the Schema Registry and PostgreSQL."
    group = "verification"
    testClassesDirs = integrationTestSources.get().output.classesDirs
    classpath = integrationTestSources.get().runtimeClasspath
    useJUnitPlatform { includeTags("kafka") }
    timeout = testTaskTimeout
    systemProperty("junit.jupiter.execution.timeout.default", testMethodTimeout)
    systemProperty("ledgerline.postgres.image", postgresImage)
    systemProperty("ledgerline.postgres.init-dir", postgresInitDir)
    systemProperty("ledgerline.openapi.spec", openApiSpec.absolutePath)
    systemProperty("ledgerline.openapi.update", "false")
}

tasks.register<Test>("taskTimeoutProbe") {
    description = "Runs a deliberately blocking test to show the task timeout ends it."
    group = "verification"
    val unitTests = sourceSets.named("test").get()
    testClassesDirs = unitTests.output.classesDirs
    classpath = unitTests.runtimeClasspath
    useJUnitPlatform { includeTags("timeout-probe") }
    timeout = testTaskTimeout
    systemProperty("junit.jupiter.execution.timeout.default", "3h")
    outputs.upToDateWhen { false }
}

val officialCamtXsd =
    providers.gradleProperty("officialCamtXsd")
        .orElse(providers.environmentVariable("LEDGERLINE_OFFICIAL_CAMT_XSD"))
        .getOrElse(".iso20022-official/camt.053.001.08.xsd")
        .let { rootProject.file(it).absolutePath }

tasks.register<Test>("officialCamtSchemaCheck") {
    description = "Validates simulator-generated camt.053 statements against a local copy of the official schema."
    group = "verification"
    val unitTests = sourceSets.named("test").get()
    testClassesDirs = unitTests.output.classesDirs
    classpath = unitTests.runtimeClasspath
    useJUnitPlatform { includeTags("official-camt-schema") }
    timeout = testTaskTimeout
    systemProperty("ledgerline.official-camt-xsd", officialCamtXsd)
    outputs.upToDateWhen { false }
    val xsdPath = officialCamtXsd
    doFirst {
        if (!File(xsdPath).isFile) {
            throw GradleException(
                """
                Official camt.053.001.08 schema not found at $xsdPath.
                Download camt.053.001.08.xsd from the ISO 20022 message catalogue
                (https://www.iso20022.org/iso-20022-message-definitions, Bank-to-Customer Cash Management),
                place it at .iso20022-official/camt.053.001.08.xsd in the repository root (git-ignored), or pass
                -PofficialCamtXsd=<path> or LEDGERLINE_OFFICIAL_CAMT_XSD=<path> (relative to the repository root).
                The official schema is licensed by SWIFT and must never be committed.
                """.trimIndent(),
            )
        }
    }
}

tasks.register<Test>("generateUpgradeFixture") {
    description = "Records a populated database at the current schema version for upgrade-path tests."
    group = "verification"
    testClassesDirs = integrationTestSources.get().output.classesDirs
    classpath = integrationTestSources.get().runtimeClasspath
    useJUnitPlatform { includeTags("upgrade-fixture") }
    timeout = testTaskTimeout
    systemProperty("junit.jupiter.execution.timeout.default", testMethodTimeout)
    systemProperty("ledgerline.postgres.image", postgresImage)
    systemProperty("ledgerline.postgres.init-dir", postgresInitDir)
    systemProperty("ledgerline.openapi.spec", openApiSpec.absolutePath)
    systemProperty("ledgerline.openapi.update", "false")
    systemProperty(
        "ledgerline.upgrade.fixture-dir",
        layout.projectDirectory.dir("src/integrationTest/resources/upgrade").asFile.absolutePath,
    )
    outputs.upToDateWhen { false }
}

configurations.named("integrationTestImplementation") {
    extendsFrom(configurations.implementation.get())
}
configurations.named("integrationTestRuntimeOnly") {
    extendsFrom(configurations.runtimeOnly.get())
}

tasks.named("check") {
    dependsOn(testing.suites.named("integrationTest"))
}

tasks.withType<Test>().configureEach {
    systemProperty("ledgerline.kafka.image", kafkaImage)
    systemProperty("ledgerline.schema-registry.image", schemaRegistryImage)
    systemProperty("ledgerline.schema-history.dir", schemaHistoryDir.absolutePath)
    systemProperty("ledgerline.schema-history.update", updateSchemaHistory)
    inputs.dir(schemaHistoryDir).withPropertyName("schemaHistory").optional()
    inputs.property("updateSchemaHistory", updateSchemaHistory)
    testLogging {
        events("passed", "skipped", "failed")
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}

spotless {
    java {
        target("src/*/java/**/*.java")
        googleJavaFormat(libs.versions.google.java.format.get())
        removeUnusedImports()
        trimTrailingWhitespace()
        endWithNewline()
    }
}
