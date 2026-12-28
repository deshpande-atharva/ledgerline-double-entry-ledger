# Merchant payouts

A payout sends part of what the platform owes a merchant (the balance of the merchant's payable
account) to the merchant's bank destination. This page describes payout settings, eligibility, the
lifecycle and the two synthetic file formats. All destinations, files and bank answers here are
synthetic: no real bank format or connectivity is claimed.

Design decisions: [ADR-0034](../adr/0034-payout-eligibility-and-accounting.md) (eligibility and
accounting) and [ADR-0035](../adr/0035-payout-files.md) (files).

## Settings

`PUT /v1/merchants/{merchantId}/payout-settings` (scope `ledger:admin`) sets, for the merchant's
ledger and currency:

| Field | Meaning |
|---|---|
| `schedule` | `DAILY` (every business day) or `WEEKLY` with `weeklyDay` (ISO 1 = Monday to 7); a holiday on the weekly day moves that week's payout to the next business day |
| `calendarCode` | a business calendar (`POST /v1/business-calendars`) |
| `payoutLagBusinessDays` | business days from the payout date to the expected arrival, 0 to 10 (default 0) |
| `minimumPayout` | the smallest payout; default one major unit of the currency (100 minor units for USD, 1 for JPY, 1000 for KWD) |
| `destinationToken` | an opaque synthetic token, `dtok_` followed by 24 lowercase letters or digits; write-only, never returned |
| `destinationLast4` | the last four digits of the destination, shown to the merchant |
| `payoutsEnabled` | a disabled merchant keeps accruing payable items but is never paid |
| `walletHoldBusinessDays` | how long wallet items wait, 0 to 30 business days (default 2) |

Bank account and routing numbers are never accepted or stored: the database rejects any
destination that is not a token of that form or last digits that are not exactly four digits.
A payout keeps a copy of the destination it was made with.

## Eligibility

Each card capture, wallet capture, wallet fee and refund that moved the merchant's payable is a
payable item, with the signed amount it moved there (captures positive, fees and refunds negative).
Processor fees are the platform's expense and do not reduce it.

- A card item is payable once it is in a closed settlement batch.
- A wallet item is payable from the first business day on or after its effective day (in the
  calendar's time zone) plus the wallet hold.

`GET /v1/merchants/{merchantId}/payout-balance` shows what is eligible now, what is pending
eligibility and what is in transit.

## Lifecycle

```
CREATED -> SUBMITTED -> PAID
                     -> RETURNED
CREATED -> CANCELED
```

- **Assembly** (`payoutAssemblyJob`): on each of the merchant's payout dates, the eligible items in
  no active payout become one `CREATED` payout if they sum to more than zero and to at least the
  minimum, and the merchant payable can fund it. Creating it posts a `PAYOUT` transaction: merchant
  payable debited, payouts in transit credited. Otherwise the items carry forward.
- **File** (`payoutFileJob`): every `CREATED` payout of a ledger, currency and date goes into one
  instruction file, and the payouts become `SUBMITTED` in the same database transaction.
- **Outcome**: `POST /v1/payouts/{id}/paid` or `POST /v1/payouts/{id}/returned` with a reason
  (`ACCOUNT_CLOSED`, `INVALID_DESTINATION`, `DESTINATION_FROZEN`, `OTHER`). `PAID` posts nothing: the
  cash leaving the bank account is confirmed by bank statement reconciliation, which is not built
  yet, so the amount stays in transit. `RETURNED` posts a `PAYOUT_REVERSAL` and releases the items,
  which a later payout pays again. A return with `ACCOUNT_CLOSED`, `INVALID_DESTINATION` or
  `DESTINATION_FROZEN` also marks the merchant's destination `INVALID` in the same transaction
  (`destinationStatus` in the payout settings). Assembly then carries the merchant forward with
  reason `DESTINATION_INVALID` until the settings are saved with a different destination token; the
  database refuses any other way back to `VALID`. A return with `OTHER` leaves the destination valid.
- **Database checks**: each payout write runs the payout checks the database defers to commit
  before it returns. An unfunded payout is 409 `INSUFFICIENT_MERCHANT_BALANCE`; an inconsistent
  one is 500 `PAYOUT_INTEGRITY_VIOLATION`, recorded as an integrity incident
  (`GET /v1/ledgers/{ledgerId}/payout-incidents`, `POST /v1/payout-incidents/{id}/resolve`).
- **Cancel**: `POST /v1/payouts/{id}/cancel` before submission posts a `PAYOUT_REVERSAL` and releases
  the items. A submitted payout cannot be canceled (409 `INVALID_PAYOUT_TRANSITION`).

Repeating an outcome that already happened returns the payout unchanged with 200.

`RETURNED` means the bank sent the payout back. `PAYOUT_REVERSAL` is the ledger's reversing entry
for a returned or canceled payout; it is not an ACH reversal, and the return reasons are not ACH
return codes.

Jobs run from a scheduler (`ledgerline.payouts.scheduler.*`) or from `POST /v1/payout-jobs`
(`{"job":"ASSEMBLY"|"FILE","ledgerId":...,"currency":...,"payoutDate":...}`, scope
`ledger:admin`). Payout dates after today are refused (422 `INVALID_PAYOUT_JOB`); a second launch
while a job of the same ledger, currency and date runs is refused (409 `PAYOUT_JOB_RUNNING`);
`GET /v1/payout-jobs/{executionId}` shows an execution and `POST
/v1/payout-jobs/{executionId}/restart` restarts a failed one.

## Instruction file (`LLPAYOUT-1`)

ASCII lines, each ended by a line feed, comma-separated, no quoting.

| Line | Fields |
|---|---|
| Header | `H`, format version `LLPAYOUT-1`, file id, payout date (ISO), currency |
| Detail, one per payout | `D`, payout id, merchant reference (the merchant's code), destination token, last four digits, amount in major units with the currency's decimals |
| Trailer | `T`, payout count, total in major units, SHA-256 (lowercase hex) of the body: the header and detail lines, line feeds included |

Detail lines are ordered by merchant reference, then payout id. The file id is derived from the
ledger, currency, payout date and file sequence, so the same file always has the same id; the
content holds no clock value, so it renders the same bytes every time. The SHA-256 of the whole
file is recorded and returned in `X-Payout-File-Sha256` by `GET /v1/payout-files/{id}`.

Example (JPY, no decimals):

```
H,LLPAYOUT-1,6f1c...,2027-01-04,JPY
D,0a3e...,M-001,dtok_abcdefghijklmnopqrstuvwx,6789,15000
T,1,15000,<sha256 of the two lines above>
```

## Status file (`LLPAYOUTSTATUS-1`), simulator only

The processor simulator includes a simulated bank (`POST /admin/payout-files`, or the Gradle task
`:processor-simulator:processPayoutFile -Pinput=<file>`). It validates the instruction file
(header, every line, trailer count, total and checksum) and answers with a status file:

| Line | Fields |
|---|---|
| Header | `H`, `LLPAYOUTSTATUS-1`, payout file id, payout date, currency, bank reference |
| Column names | `record_type,payout_id,status,amount,return_reason` |
| Detail | `D`, payout id, `PAID` or `RETURNED`, amount, return reason (empty when paid) |
| Trailer | `T`, line count, paid total, returned total, SHA-256 of every line before the trailer |

With a seed and per-outcome rates it plants outcomes and writes a ground-truth JSON Lines label
file: returned (account closed), returned (invalid destination), amount altered, payout missing,
unknown extra payout, duplicate status line. With no rates every payout is reported `PAID` with
its instructed amount. Ledgerline does not ingest status files yet.
