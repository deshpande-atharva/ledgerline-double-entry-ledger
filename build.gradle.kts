plugins {
    alias(libs.plugins.spring.boot) apply false
    alias(libs.plugins.spotless) apply false
}

allprojects {
    group = "com.ledgerline"
    version = "0.1.0-SNAPSHOT"
}
