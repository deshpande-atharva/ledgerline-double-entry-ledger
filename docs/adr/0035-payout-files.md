# ADR-0035: Payout instruction files

- Status: Accepted
- Date: 2026-12-26

## Context

Payouts leave the platform as an instruction file sent to a bank. The file must be reproducible
(a resent or audited file must be the same file), must never contain a bank account number, and
its submission must be atomic with the payouts it submits. The format is synthetic: no real bank
format is claimed.

## Options

1. **Store the file bytes.** Reproducible by construction, but duplicates data the payout rows
   already hold, and a stored file can drift from the rows it describes.
2. **Render on demand from the rows.** Nothing extra is stored; reproducibility depends on the
   rendering being deterministic.

## Decision

Option 2, with the digest recorded.

- **Format `LLPAYOUT-1`** (documented in [PAYOUTS.md](../api/PAYOUTS.md)): a header (version, file
  id, payout date, currency), one line per payout (payout id, merchant reference, destination
  token, last four digits, amount in major units) ordered by merchant reference then payout id, and
  a trailer (count, total, SHA-256 of the body). No wall-clock value appears in the content.
- **Identity.** A file is identified by ledger, currency, payout date and sequence; its id is a
  name-based UUID of those values, so a restart computes the same id.
- **Atomic submission.** `payoutFileJob` records the `payout_files` row (counts, total, SHA-256 of
  the whole file) and moves every `CREATED` payout of the date to `SUBMITTED` in one transaction,
  with their events. A file row already recorded under the id is returned as it is, so a restart
  never records a second file. The file is then written to disk atomically (temporary file and
  move); rendering it again must produce the recorded digest, or the write fails.
- **Determinism is checked.** Each download and each write re-renders the file and compares the
  SHA-256 with the recorded one; the payout columns a file shows (amount, destination) are
  immutable, a submitted payout's file cannot change, and the file row itself is immutable
  (`LL150`); deferred check `check_payout_file`
  requires the file's count and total to equal its payouts (`LL154`).
- **Destinations.** Only an opaque synthetic token (`dtok_` and 24 lowercase alphanumerics) and
  the last four digits are stored and written, enforced by check constraints on the settings and
  on each payout. Vaulting real destinations is out of scope.

## Consequences

- A file can be downloaded again (`GET /v1/payout-files/{id}`) byte for byte, with its digest in
  `X-Payout-File-Sha256`.
- A later code change to the renderer would change the digest of existing files; the format
  version must change with it.
- The simulator's bank reads the same format independently and answers with a status file
  (`LLPAYOUTSTATUS-1`); ingesting that file is future work.

## Revisit when

- A real bank format is required, or files must be stored for retention reasons.
