plugins {
    id("org.gradle.toolchains.foojay-resolver-convention") version "1.0.0"
}

rootProject.name = "ledgerline"

include("ledger-service")
include("processor-simulator")
