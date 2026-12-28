# ADR-0044: Hardened, reproducible container images

- Status: Accepted
- Date: 2026-12-27

## Context

Fault injection and any later deployment need images of `ledger-service` and
`processor-simulator`. An image built from a floating base tag changes without a commit; one that
runs as root or bakes in configuration widens the effect of any compromise; a JVM that ignores the
container memory limit is killed by the kernel instead of failing with a diagnosable error.

## Options

1. **Buildpacks** (`bootBuildImage`): little configuration, but a large builder image is pulled
   at build time, and the base and user are less visible in review.
2. **Hand-written multi-stage Dockerfiles** with a pinned base image, a non-root user and a layered
   application.

## Decision

Option 2, one Dockerfile per runnable project, built from the repository root.

- Build stage: `eclipse-temurin:21-jdk-noble`, pinned by digest, running the Gradle wrapper with a
  BuildKit cache mount. Dependencies resolve in their own layer before sources are copied.
- The Spring Boot jar is extracted with `-Djarmode=tools extract --layers --launcher`. The runtime
  stage copies the dependency, loader, snapshot and application layers separately, so a code change
  rebuilds only the last layer.
- Runtime stage: `eclipse-temurin:21-jre-noble`, pinned by digest. The process runs as a dedicated
  user with uid and gid 10001, without a home directory or a login shell.
- `JAVA_TOOL_OPTIONS` sets `InitialRAMPercentage=25`, `MaxRAMPercentage=70` and
  `ExitOnOutOfMemoryError`, so the heap follows the container limit and an exhausted heap
  ends the process instead of leaving it degraded.
- `HEALTHCHECK` calls the actuator health endpoint (ledger-service) or the simulator's
  admin statistics route.
- No credentials or keys are in the images. All configuration comes from the environment at run
  time. `.dockerignore` excludes build outputs, local environment files and private folders from
  the build context.
- In Compose the application containers run with `read_only: true`, a tmpfs at `/tmp` and a memory
  limit.

## Consequences

- A rebuild from the same commit uses the same base images. Base image updates are explicit
  digest changes in a commit.
- The digests must be refreshed deliberately to pick up JRE and operating-system security fixes.
- Image builds need BuildKit (default in current Docker).
- The images are not signed and carry no SBOM. That belongs to the deployment work.

## Revisit triggers

- A deployment target that requires signed images or an SBOM.
- A distroless or smaller JRE base that keeps the health check working without a shell or curl.
