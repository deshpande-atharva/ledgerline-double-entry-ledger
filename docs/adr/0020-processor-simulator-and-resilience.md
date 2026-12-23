# ADR-0020: Processor simulator, circuit breaker and contract tests

- Status: Accepted
- Date: 2026-12-23

## Context

Payment orchestration needs processors that fail in controlled, reproducible ways, a circuit
breaker per processor, and tests that pin down how each kind of HTTP failure is classified.

## Decision

**Simulator.** `processor-simulator` is a separate Gradle subproject (package
`io.ledgerline.simulator`) that shares no code with the ledger service; an ArchUnit rule forbids
any dependency on it from `com.ledgerline`. It is a Spring Boot application without
auto-configuration that serves its API with the JDK HTTP server, so the HTTP behaviour under
faults (late answers, dropped connections, garbled bodies) is under its control. It is an
external system, so it keeps its state in memory; the rule against in-memory databases applies to
Ledgerline, not to it. The API port exposes `POST /authorizations`, `/captures`, `/cancels` with a
required `Idempotency-Key`, and `GET /operations/{key}` for inquiries. A separate admin port sets
failure rates and latency (`/admin/settings`), scripts faults (`/admin/faults`), refuses
connections (`/admin/refuse`), resets state and reports counts: requests received and processed
per operation, operations applied (authorizations created, captures and cancels that changed an
authorization's state), and, per idempotency key, requests sent and requests that reached
processing. With scenario selection enabled
for tests, the card token can also select a fault per request. Modes: decline, insufficient
funds, 422 rejection, 500 before processing, 500 after processing, timeout after processing,
connection drop after processing, malformed answer after processing, late arrival (the request is
held for a configured delay before processing, as if delayed in transit), refused connections, and
duplicate protection on or off. A cancel without an authorization reference fences its key: it
voids an authorization created under the key and tombstones it, so a later authorization under the
key is rejected (ADR-0021). Randomness is seeded. Integration tests start two instances in
the test JVM on random ports.

**Circuit breaker.** Resilience4j `resilience4j-circuitbreaker` and `resilience4j-micrometer`
2.4.0 are used as plain libraries, with two programmatic breakers per processor id (operations, and status inquiries; see ADR-0018), rather than
the Spring Boot starter: breakers are created at runtime for processors configured through the
API, and the classification code decides what counts as a failure (`UNKNOWN` and
`FAILED_NOT_SENT`; definite answers count as successes). Breaker state is exported through
Micrometer.

**HTTP client.** The JDK `HttpClient` over HTTP/1.1 with a connect timeout and a per-request read
timeout, so connect failures (never sent) and read timeouts (maybe applied) are distinguishable.

**Contract tests.** WireMock 3.13.3 (`wiremock-standalone`, unit test suite) drives the adapter
through every answer class and fault: success with and without required fields, declines, each
4xx and 5xx class, 408, delays beyond the read timeout, connection resets, empty and garbled
responses, refused connections, an open circuit, and inquiry answers.

## Consequences

- Payment behaviour under failure is reproducible in tests without real processors.
- The simulator is not a model of any real processor's API.
- The breaker blocks inquiries too while open; unknown payments wait until it half-opens.

## Revisit triggers

- Integration with a real sandbox processor (a non-goal for now) would replace the simulator in
  some tests, not the contract tests.
