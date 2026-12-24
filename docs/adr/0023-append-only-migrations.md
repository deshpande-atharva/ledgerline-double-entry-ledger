# ADR-0023: Append-only database migrations

- Status: Accepted
- Date: 2026-12-24

## Context

The schema is managed by Flyway, which records a checksum for every applied migration and refuses
to start when an applied file has changed. Migrations also carry the database-enforced invariants
(triggers, checks, privileges), so the text of an applied migration is part of the audit record of
which rules held when.

## Options

1. **Append-only**: an applied migration is never edited; every change is a new versioned file.
2. **Edit and repair**: edit applied files and run `flyway repair` to accept the new checksums.
3. **Squash periodically** into a new baseline.

## Decision

Option 1. A migration file that has been committed is never edited. A defect in an applied
migration is corrected by a new migration. Every migration that rewrites existing rows is covered
by an upgrade-path test that migrates a populated database
([TESTING_STRATEGY](../TESTING_STRATEGY.md)), because test databases otherwise
start empty and never reach a backfill.

### Recorded exception: V20

`V20__authorization_expiry.sql` was edited after it was committed in `a90efe8`, in commit
`9d26775`. This is the only exception, and no other migration may ever be edited.

- **Why.** The version committed in `a90efe8` works only on an empty database. On a database
  that already holds payments its backfill queues deferred constraint checks, and the
  `ALTER TABLE` that follows fails with SQLSTATE 55006 ("pending trigger events"). It also moved
  wallet payments to `EXPIRED` before the status check allowed that value, and ran the backfills
  under the previous payment check. No test reached the backfill because test databases start
  empty.
- **Why editing instead of a new migration.** A corrective V21 could not help: a populated
  database fails inside V20 and never reaches V21. At the time of the edit, V20 had not been
  applied to any persistent database; it had only run in throwaway test containers. The corrected
  file runs the queued checks with `SET CONSTRAINTS ALL IMMEDIATE` before DDL that follows a data
  change, and an upgrade test proves it on a populated database.
- **Consequence for existing databases.** A development database created from exactly `a90efe8`
  recorded the old V20 checksum. Flyway rejects it against the corrected file with a checksum
  mismatch. Such a database must be dropped and recreated; `flyway repair` is not appropriate,
  because the schema the old V20 produced is not guaranteed to equal the corrected one.

## Consequences

- Flyway's checksum validation stays meaningful: a mismatch always signals tampering or a
  mistake.
- Fixes to applied migrations cost a new file, and sometimes a second backfill.
- Upgrade-path tests are a standing part of every change that adds migrations.

## Revisit when

- A migration fails on a populated database in a way that a later migration cannot repair; that
  case is handled by recreating databases, not by editing, unless the migration has never been
  applied anywhere persistent, and any such exception is recorded here.
