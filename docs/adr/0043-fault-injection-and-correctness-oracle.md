# ADR-0043: Fault injection against the running topology with one correctness oracle

- Status: Accepted
- Date: 2026-12-27

## Context

The integration suites prove each protocol with deterministic fault hooks inside one JVM: a
processor stub that times out, an exception thrown between two transactions, a relay that loses
its lease. They do not prove that the deployed system recovers when the process dies, when
PostgreSQL restarts under load, or when a network path drops packets for some seconds. Such
failures cross the boundaries the in-JVM hooks are placed at, and they are what production sees.

Recovery is also only as good as the check that follows it. A scenario that asserts its own
expectations can each miss a duplicate effect elsewhere. A single definition of "correct after a
fault" is needed, used by every scenario, by the demo and later by load tests.

## Options

1. **In-JVM fault hooks only**: fast and deterministic, but never kills a process or a socket.
2. **Toxiproxy through the Testcontainers module**, with containers owned by the test JVM.
   The application would also have to run in a container for process kills, and the module would
   manage only the proxy, not the rest of the topology.
3. **The Compose topology built from the release images, with Toxiproxy as one of its services**,
   driven from a JUnit suite through `docker` and the Toxiproxy HTTP API. Process faults are real
   `docker kill --signal=KILL`, graceful stops and restarts with persistent volumes.

## Decision

Option 3, in a separate `chaosTest` suite (tag `chaos`), not part of `check`.

- Topology: `docker/compose.yaml` plus the overlay `docker/chaos/compose.chaos.yaml`: PostgreSQL
  with WAL archiving, Kafka, Schema Registry, two processor simulators, a webhook receiver,
  Toxiproxy and one or two application instances. Every network path from the application to a
  dependency goes through a named Toxiproxy proxy (`docker/chaos/toxiproxy.json`).
- Secrets for the run (database passwords, webhook encryption key, callback secrets) are generated
  in memory and passed to `docker compose` through the process environment. Nothing is written to
  disk.
- A seeded workload driver issues every operation with a fixed idempotency key and retries it
  until the answer is definite, so the driver's view of what was accepted is exact.
- One oracle (`CorrectnessOracle`) runs after each scenario. It first waits, within an explicit
  bound, until no payment, refund or processor attempt is in flight, the outbox is drained, the
  webhook and projection consumers have caught up, no webhook delivery is open and no batch job is
  running. It then asserts:
  - the verifier reports no violations on every ledger, the balance rebuild reports no drift and
    the trial balance is zero per currency;
  - no duplicate ledger effect: one payment, transaction, refund, conversion or hold per accepted
    client operation, and one capture or refund posting per processor operation;
  - the processors agree: the set of operations each simulator settled equals the set Ledgerline
    confirmed, per payment amounts agree, failed payments hold no live authorization, fenced keys
    were never applied;
  - every published outbox event is in Kafka, no event reached a dead-letter topic, each consumer
    applied each event once;
  - the projection health check is clean;
  - every succeeded webhook delivery was received at least once, the receiver saw no delivery the
    database does not know, and no endpoint has two delivery rows for one event.
  It writes a JSON and a text report per scenario to `ledger-service/build/chaos-reports`.
- The oracle is itself tested: a self-test corrupts a quiesced database through the superuser
  (drift, an altered entry, a duplicate payment, a captured amount the processor disagrees with,
  an outbox event that never reached Kafka, a delivery the receiver never saw, a job left running)
  and requires each named check to fail.
- Scenarios assert recovery through the oracle only. Scenario-specific assertions are limited to
  proving that the fault reached the intended point (for example, that processor attempts were
  pending when the application was killed).

## Consequences

- Process kills, PostgreSQL and Kafka restarts and network faults run against the same images that
  would be deployed, not an in-JVM approximation.
- The suite needs about 4 GiB of container memory and several minutes per scenario. It fails with
  a clear message when Docker has less than 6 GiB or 4 CPUs, and is never skipped silently.
- Fault timing is seeded but not deterministic: the workload runs on real threads against real
  timeouts. A scenario proves recovery from the state it reached, which varies between runs.
- Observed recovery times are from one local host and are labelled as such. They are not
  benchmarks.
- Toxiproxy is a Compose service, not the Testcontainers module, because the application under
  test also runs in Compose.

## Revisit triggers

- A deployment target other than Compose (for example Kubernetes): move the topology to that
  target's tooling and keep the oracle.
- Scenario duration blocks routine use: split the suite into a fast smoke set and a nightly set.
- A failure class the proxy cannot express, such as disk-full or clock skew: add a dedicated fault
  mechanism.
