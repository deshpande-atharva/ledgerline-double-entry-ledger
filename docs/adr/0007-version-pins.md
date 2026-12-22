# ADR-0007: Version pins: Spring Boot 4.1, PostgreSQL 18, Java 21

- Status: Accepted
- Date: 2026-12-22

## Context

The project needs a stable, supported baseline for the framework, database and runtime, chosen
for ecosystem maturity rather than novelty. All versions must be pinned so that a clean checkout
builds reproducibly.

## Options and decisions

### Framework: Spring Boot 4.1.x (latest patch; 4.1.4 at the time of writing)

Spring Boot 4.2 is available. 4.1 was chosen because third-party libraries used later
(springdoc-openapi, Testcontainers integrations, ArchUnit, jqwik) have had longer to support it.
Boot 4 also brings Spring Framework 7, Jackson 3 and modular auto-configuration, which changes
some coordinates: the web starter is `spring-boot-starter-webmvc`, and Flyway needs
`spring-boot-starter-flyway`, not just `flyway-core`.

If a required library turns out to be incompatible with Boot 4.1, the incompatibility is reported
and decided explicitly; the project does not switch versions silently.

### Database: PostgreSQL 18 (image `postgres:18.7`)

PostgreSQL 19 is available. 18 was chosen because client tooling, drivers and managed offerings
have had more time to support it. The exact minor version is pinned in `docker/compose.yaml` and in
the version catalog, and a unit test keeps the two in step. The PostgreSQL 18 image stores data
under `/var/lib/postgresql`, so that path is mounted as the volume.

### Runtime: Java 21 (LTS)

Java 21 is a long-term-support release supported by Spring Boot 4.1. The Gradle toolchain pins the
compile and test runtime to 21 regardless of the JDK used to launch Gradle, and downloads a JDK 21
through the Foojay resolver if none is installed.

### Build: Gradle 9.9.4 wrapper

Spring Boot 4.1 supports Gradle 8.14 or later and 9.x. The wrapper pins 9.9.4 with a distribution
checksum.

## Consequences

- Reproducible builds; upgrades are deliberate changes with their own review.
- Patch upgrades (Boot 4.1.x, PostgreSQL 18.x) must be applied periodically for security fixes.

## Revisit when

- Spring Boot 4.1 approaches the end of open-source support, or a needed library requires 4.2.
- A PostgreSQL 19 feature becomes necessary, or 18 approaches end of life.
- A Java 25 LTS feature becomes compelling and all dependencies support it.
