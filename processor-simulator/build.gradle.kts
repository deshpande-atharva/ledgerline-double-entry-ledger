import java.time.Duration

plugins {
    java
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
}

springBoot {
    mainClass = "io.ledgerline.simulator.ProcessorSimulatorApplication"
}

dependencies {
    implementation(platform(org.springframework.boot.gradle.plugin.SpringBootPlugin.BOM_COORDINATES))
    implementation(libs.spring.boot.starter)
    implementation(libs.jackson.databind)

    testImplementation(platform(org.springframework.boot.gradle.plugin.SpringBootPlugin.BOM_COORDINATES))
    testImplementation(libs.spring.boot.starter.test)
    testRuntimeOnly(libs.junit.platform.launcher)
}

tasks.withType<JavaCompile>().configureEach {
    options.encoding = "UTF-8"
    options.compilerArgs.addAll(listOf("-parameters", "-Xlint:all"))
}

tasks.named<Test>("test") {
    useJUnitPlatform()
    timeout = Duration.ofMinutes(10)
    systemProperty("junit.jupiter.execution.timeout.default", "2m")
    testLogging {
        events("passed", "skipped", "failed")
        exceptionFormat = org.gradle.api.tasks.testing.logging.TestExceptionFormat.FULL
    }
}

spotless {
    java {
        googleJavaFormat(libs.versions.google.java.format.get())
        removeUnusedImports()
        trimTrailingWhitespace()
        endWithNewline()
    }
}

tasks.register<JavaExec>("generateSettlementReport") {
    group = "simulator"
    description =
        "Asks a running simulator for a settlement report, for example " +
            "-Pcurrency=USD -Pdate=2027-01-04 -Pseed=7 -Prates=MISSING=0.05 -PoutputDir=build/reports-out"
    classpath = sourceSets["main"].runtimeClasspath
    mainClass = "io.ledgerline.simulator.SettlementReportCli"
    val options =
        mapOf(
            "admin-url" to "adminUrl",
            "currency" to "currency",
            "date" to "date",
            "seed" to "seed",
            "rates" to "rates",
            "batch-reference" to "batchReference",
            "output-dir" to "outputDir",
        )
    argumentProviders.add(
        CommandLineArgumentProvider {
            options.mapNotNull { (arg, property) ->
                providers.gradleProperty(property).orNull?.let { "--$arg=$it" }
            }
        },
    )
}

tasks.register<JavaExec>("processPayoutFile") {
    group = "simulator"
    description =
        "Sends a payout file to a running simulator's bank, for example " +
            "-Pinput=payouts.csv -Pseed=7 -Prates=RETURNED_ACCOUNT_CLOSED=0.05 -PoutputDir=build/payout-status"
    classpath = sourceSets["main"].runtimeClasspath
    mainClass = "io.ledgerline.simulator.PayoutStatusCli"
    val options =
        mapOf(
            "admin-url" to "adminUrl",
            "input" to "input",
            "seed" to "seed",
            "rates" to "rates",
            "output-dir" to "outputDir",
        )
    argumentProviders.add(
        CommandLineArgumentProvider {
            options.mapNotNull { (arg, property) ->
                providers.gradleProperty(property).orNull?.let { "--$arg=$it" }
            }
        },
    )
}
