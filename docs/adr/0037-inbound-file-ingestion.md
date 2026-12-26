# ADR-0037: Inbound file ingestion and idempotency

- Status: Accepted
- Date: 2026-12-26

## Context

Settlement reports, payout status files and bank statements arrive as files: uploaded through the
API or dropped into a directory. The same file is often delivered twice, a file can be truncated
or altered in transit, and processing can crash halfway. File content is untrusted input. A file
must have exactly one effect, and a partly valid file must have none.

## Options

1. **Stream and apply line by line.** Simple, but a truncated or corrupt file applies its first
   half, and a crash leaves no record of what was applied.
2. **Register the file, validate it whole, stage it, then reconcile from the staged lines.** One
   more table per file kind; every step is restartable and auditable.

## Decision

Option 2.

- **Registration.** `inbound_files` stores the bytes with their SHA-256, which is unique. The same
  bytes return the existing record (from either the API or the poller); bytes registered for
  another ledger are refused. A one-byte change is a new file.
- **Whole-file validation.** Strict text rules (printable US-ASCII, LF only, final LF, no quote
  characters, bounded line length and count), then header, column line, every detail line and
  trailer counts and totals (and, for status files, a SHA-256 of the body; for statements,
  opening plus lines equals closing). Any failure rejects the file with a reason and stages
  nothing. Formula-like content cannot enter because each field has an exact character class.
- **Staging.** Valid lines are inserted unclassified with the file's move to `PARSED`; afterwards
  a line can only be classified once while its file is `PARSED`, and nothing is deleted
  (`LL160`, truncation `LL012`).
- **Processing.** One Spring Batch job per file (job parameter: file id) with a parse step and a
  reconcile step. Only the run that registered a file starts its job; a concurrent submission of
  the same bytes returns the record. A session advisory lock per file serializes runs, so a
  second concurrent run is refused (`RECONCILIATION_JOB_RUNNING`), and a failed run is resumed by
  retrying the file. Reconciliation of one file happens in one database transaction together with
  its postings, breaks, events and the move to `RECONCILED`, so a crash leaves the file `PARSED`
  with nothing classified.

## Consequences

- Duplicate deliveries, crashes and retries cannot double-apply a file; tests cover identical and
  altered bytes, concurrent identical uploads, a bad trailer, and crashes in parsing and in
  reconciliation.
- File bytes are kept in the database (capped at 10 MiB per file). Retention and archiving are not
  addressed yet.
- Reconciling one file in one transaction bounds file size by transaction length; files are small
  in this system. Revisit if files grow to hundreds of thousands of lines.

## Revisit triggers

Real bank formats (camt.053, BAI2), files large enough that one transaction per file is too long,
or a retention requirement for file content.
