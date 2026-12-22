# ADR-0003: Spring JDBC instead of JPA

- Status: Accepted
- Date: 2026-12-22

## Context

The posting path has strict requirements: lock account balance rows in a deterministic order,
insert entries append-only, update balances with explicit SQL, and know exactly which statements
run and when. It also relies on PostgreSQL features such as `SELECT ... FOR UPDATE`, `ON CONFLICT`,
deferred constraints and `RETURNING`.

## Options

1. **Spring Data JPA / Hibernate.**
2. **Spring JDBC (`JdbcClient`)** with hand-written SQL.
3. **jOOQ** for type-safe SQL.

## Decision

Option 2. Persistence uses Spring JDBC's `JdbcClient` with explicit SQL. Spring Data JPA is not
used.

## Consequences

- No implicit flushes, dirty checking, lazy loading or cascade surprises; every statement and lock
  is visible in the code.
- Lock ordering and append-only inserts are straightforward to express and review.
- More boilerplate for row mapping and no generated queries. Schema and SQL can drift apart without
  compile-time checking; this is mitigated by running every repository against real PostgreSQL in
  integration tests.
- jOOQ would add compile-time SQL checking at the cost of a code generation step; it can be
  reconsidered if hand-written SQL becomes error-prone.

## Revisit when

- Repository code grows to the point where SQL errors regularly escape to integration tests, at
  which point jOOQ code generation would pay for itself.
