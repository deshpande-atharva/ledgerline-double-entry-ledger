# ADR-0045: Base backups with continuous WAL archiving for point-in-time recovery

- Status: Accepted
- Date: 2026-12-27

## Context

PostgreSQL is the system of record. Losing it, or needing to return to the state before an
operator error, must be recoverable to a chosen instant, and the cost of that recovery (how long
it takes, how much acknowledged work is lost, what the rest of the system still remembers) must be
known before it is needed.

## Options

1. **Logical dumps** (`pg_dump`) on a schedule: simple, but recovery returns only to the dump time
   and loses everything after it.
2. **Base backups plus continuous WAL archiving**, restored with `recovery_target_time`: any
   instant after the base backup can be reached; data loss after losing the primary is bounded by
   the archive interval.
3. **A streaming replica** with synchronous commit: near-zero loss on primary failure, but it does
   not protect against an operator error, which replicates at once, and it adds a node.

## Decision

Option 2 now, with option 3 as a later addition for availability, not as a replacement.

- The primary runs with `archive_mode=on` and the `basic_archive` module writing completed WAL
  segments to an archive directory, `archive_timeout` bounding how long a partly filled segment
  waits (10 s in the fault-injection topology). `basic_archive` refuses to overwrite an existing
  segment with different content, so an archive reused by a different cluster stops archiving
  instead of corrupting the old archive; archive failures are visible in
  `pg_stat_archiver.failed_count`.
- Base backups are taken online with `pg_basebackup -Ft -z -X stream`, so each backup carries the
  WAL needed to make it consistent.
- Restore is into a fresh server: unpack the base backup, set `restore_command` to copy from the
  archive, set `recovery_target_time` and `recovery_target_action = 'promote'` (or no target to
  replay everything archived), create `recovery.signal` and start with archiving off.
- The drill (`PointInTimeRestoreDrillTest`) proves it end to end: the state restored to T equals
  the state read at T; an application instance with no relay, consumers or jobs connects to the
  restored database, and its verifier and balance rebuild are clean; after the primary is killed
  during writes, a full replay measures the acknowledged postings actually lost.
- Facts that left PostgreSQL after T are not rolled back with it: events already in Kafka,
  webhooks already delivered, and operations processors already applied. The runbook in
  OPERATIONS.md ("Disaster recovery") treats them explicitly.

## Consequences

- Recovery to any instant after the latest base backup; the replay time grows with the WAL since
  that backup, so base backups must be taken regularly.
- Losing the primary loses up to `archive_timeout` of acknowledged writes, plus whatever the last
  partly written segment held. The drill measures it rather than assuming it.
- In the Compose topology the archive and the backups are Docker volumes on the same host as the
  database: they show the mechanism, not durable off-host storage.
- After a restore to an earlier instant, Kafka topics, the merchant activity projection, webhook
  receivers and processors can hold facts the restored ledger does not have.

## Revisit triggers

- A deployment target: move the archive and backups to object storage with retention and
  encryption (for example `pgBackRest` or a managed service's point-in-time recovery), and add a
  standby for availability.
- A recovery point objective below the archive interval: synchronous replication.
