# Reconciliation files and matching

Ledgerline ingests three kinds of inbound file and reconciles each against its own records:

| Kind | Source | Reconciled against | Moves money |
|---|---|---|---|
| `SETTLEMENT_REPORT` | a processor integration code (for example `SIM-A`) | settlement items of closed settlement batches | never |
| `PAYOUT_STATUS` | the bank code (for example `SIMBANK`) | the payouts of one payout instruction file | only through the payout outcome service (`PAID`, `RETURNED`) |
| `BANK_STATEMENT` | the bank code | closed settlement batches, `PAID` payouts and configured bank fee rules | posts bank cash for matched lines only |

All three formats are synthetic and produced by the processor simulator. Ledgerline claims no
conformance with any real format; the mapping to real formats at the end of this page is a note
for future work, not an implementation.

## Ingestion

- **Upload**: `POST /v1/ledgers/{ledgerId}/inbound-files` (scope `ledger:admin`), multipart with
  parameters `kind` and `source` and the file in part `file`. `201` when the bytes are new, `200`
  with the existing record when the same bytes were registered before (SHA-256 of the content is
  unique). Bytes already registered for another ledger are refused with `422
  INVALID_INBOUND_FILE`. Files above `ledgerline.reconciliation.max-file-bytes` (10 MiB by default)
  are refused with `413`.
- **Directory poller** (off by default, `ledgerline.reconciliation.poller.enabled`): files dropped
  under `<directory>/inbox/<ledgerId>/<KIND>/<source>/` are submitted through the same service and
  moved to `processed/` or `rejected/` once their job has run.
- **Whole-file validation.** Before anything is staged the file must be printable US-ASCII with LF
  line endings and a final LF, without carriage returns or quote characters (fields are never
  quoted), with at most 1,024 characters per line and 200,000 lines. Its header, column line, every
  detail line and its trailer must parse; the trailer's count and totals must equal the lines'.
  Any failure rejects the whole file (`REJECTED` with a `rejectReason`) and stages nothing.
- **Untrusted content.** Text fields accept only letters, digits, space and `._:/-` (references
  also no space), so `=`, `+`, `@`, quotes and control characters never reach the database;
  amounts are integers. The API returns staged values only as JSON strings. A field can still
  begin with `-`, so anyone exporting staged lines to a spreadsheet must neutralize leading `-`
  (for example by prefixing a quote); Ledgerline has no such export.
- **Staging.** A valid file's lines are written once, unclassified, and become immutable apart
  from their single classification (database guard, `LL160`). The file moves `RECEIVED` ->
  `PARSED` -> `RECONCILED`, or to `REJECTED`; it never moves back.
- **Jobs.** Each file is processed by a restartable Spring Batch job keyed by the file id. A run
  that fails resumes where it stopped (`POST /v1/ledgers/{ledgerId}/inbound-files/{fileId}/reconcile`
  or a later submission of the same bytes); a file being processed by another run is refused with
  `409 RECONCILIATION_JOB_RUNNING`.

Rejection reasons: `EMPTY_FILE`, `NOT_TEXT`, `LINE_TOO_LONG`, `TOO_MANY_LINES`,
`MALFORMED_HEADER`, `UNSUPPORTED_FORMAT_VERSION`, `UNKNOWN_CURRENCY`, `MALFORMED_COLUMNS`,
`LINE_PARSE_ERROR`, `MALFORMED_TRAILER`, `TRAILER_COUNT_MISMATCH`, `TRAILER_TOTAL_MISMATCH`,
`CHECKSUM_MISMATCH`, `STATEMENT_UNBALANCED`, `UNKNOWN_SOURCE`, `UNKNOWN_PAYOUT_FILE`,
`PAYOUT_FILE_MISMATCH`.

## Settlement report (format `1`)

```
H,1,<settlementDate>,<currency>,<batchReference>
record_type,settlement_date,batch_reference,processor_reference,merchant_reference,authorization_reference,operation,gross_minor,fee_minor,net_minor,currency,captured_at
D,<date>,<batchRef>,<processorRef>,<merchantRef>,<authRef>,CAPTURE|REFUND,<gross>,<fee>,<net>,<currency>,<ISO-8601 instant>
T,<count>,<grossTotal>,<feeTotal>,<netTotal>
```

Amounts are signed integer minor units (refunds have a negative gross); `net = gross - fee` on
every row. The matching key is `merchant_reference`, the processor idempotency key of the capture
or refund (`pay_<paymentId>_capture_1`, `pay_<paymentId>_refund_<refundId>_1`), which Ledgerline
and the processor both hold. Each row is classified once, in this order:

| Class | Condition | Break |
|---|---|---|
| `UNEXPECTED_IN_REPORT` | the key leads to no settlement item of a closed batch | yes |
| `DUPLICATE_IN_REPORT` | the item was already claimed by another row | yes |
| `CURRENCY_MISMATCH` | currency differs | yes |
| `AMOUNT_MISMATCH` | gross differs | yes |
| `FEE_MISMATCH` | fee differs | yes |
| `TIMING` | only the settlement date differs | yes, resolved automatically when the item was pending from an earlier report (`AUTO_TIMING`) |
| `MATCHED` | everything equal | no |

An item of a reconciled date that no row showed becomes a pending expectation. If a report of
the next business day shows it, the row is `TIMING` and the break is resolved automatically; if
reports through the end of the grace period (`missing-grace-days`, one business day by default)
do not, it becomes a `MISSING_IN_REPORT` break. A row shown before its own date claims the item
and stays an open `TIMING` break until the report of its own date is reconciled.

## Payout status file (`LLPAYOUTSTATUS-1`)

```
H,LLPAYOUTSTATUS-1,<payoutFileId>,<date>,<currency>,<bankReference>
record_type,payout_id,status,amount,return_reason
D,<payoutId>,PAID|RETURNED,<decimal amount>,<ACCOUNT_CLOSED|INVALID_DESTINATION|DESTINATION_FROZEN|OTHER or empty>
T,<count>,<paidTotal>,<returnedTotal>,<sha256 of everything before the trailer>
```

The file must name a payout instruction file of the ledger and currency. A line for a payout of
that file with the instructed amount drives the payout through the payout outcome service
(`APPLIED`), or changes nothing when the payout already has that outcome (`ALREADY_RECORDED`).
Every other line is a break and changes nothing: `AMOUNT_MISMATCH`, `UNEXPECTED_IN_STATUS` (not a
payout of the file), `DUPLICATE_IN_STATUS` (a second line for one payout), `OUTCOME_CONFLICT`
(contradicts the payout's final state). A payout of the instruction file without a line is a
`MISSING_IN_STATUS` break.

## Bank statement (`LLBANKSTMT-1`)

```
H,LLBANKSTMT-1,<account>,<statementDate>,<currency>,<openingMinor>
record_type,value_date,bank_reference,description,amount_minor,counterparty_reference
D,<valueDate>,<bankReference>,<description>,<signed amount>,<counterpartyReference>
T,<count>,<creditsMinor>,<debitsMinor>,<closingMinor>
```

Credits to the account are positive. The opening balance plus the lines must equal the closing
balance (`STATEMENT_UNBALANCED` otherwise). The counterparty reference carries the matching key:

| Reference | Matches | Posting when matched |
|---|---|---|
| `STL:<integrationCode>:<yyyyMMdd>` | the ledger's closed settlement batch of that integration, currency and date, when the amount equals the batch net | `BANK_DEPOSIT`: bank cash against settlement clearing |
| `PAYOUT:<payoutId>` | a `PAID` payout of the ledger and currency, when the line debits exactly its amount | `PAYOUT_CLEARED`: payouts in transit against bank cash |
| `FEE` | a configured bank fee rule (`bank-fee-rules`: source, description prefix, maximum amount) | `BANK_FEE`: bank fee expense against bank cash |

Line classes: `DEPOSIT_MATCHED`, `PAYOUT_MATCHED`, `FEE_MATCHED` (post), and the breaks
`DEPOSIT_AMOUNT_MISMATCH`, `DEPOSIT_SPLIT` (several lines that together equal the batch net),
`PAYOUT_AMOUNT_MISMATCH`, `PAYOUT_NOT_PAID`, `UNEXPECTED_CREDIT`, `UNEXPECTED_DEBIT`,
`UNEXPLAINED_FEE` and `DUPLICATE_LINE` (a bank reference seen before in this or an earlier
statement of the ledger, or a second deposit for an already matched batch). A mismatched or split
deposit and a mismatched payout debit are accounted for by their line's break, so they never also
become missing breaks.

A batch deposit or payout debit that is due and absent becomes a pending expectation; a deposit
matched on a later statement is marked late and resolves its `MISSING_DEPOSIT` break
(`MATCHED_LATER`). After the lines, bank cash is compared with the statement: bank cash plus the
first statement's opening balance plus the amounts of lines in open breaks must equal the closing
balance, or a `CASH_BALANCE_DIFFERENCE` break opens. Ledgerline never adjusts cash automatically.

## Breaks

A break is opened once per finding (a unique dedupe key), always `OPEN`, and resolved once:

| Resolution | Use |
|---|---|
| `AUTO_TIMING` | only for `TIMING`, by the system |
| `MATCHED_LATER` | by the system when later evidence matches the subject |
| `WRITTEN_OFF` | bank statement breaks only; names a POSTED `ADJUSTMENT` of the ledger that moves bank cash in the break's currency (checked by the database) |
| `EXTERNAL_FIX` | corrected outside Ledgerline |
| `FALSE_POSITIVE` | the finding was wrong |

`POST /v1/ledgers/{ledgerId}/reconciliation-breaks/{breakId}/resolve` with
`{"resolution", "note", "adjustmentTransactionId"}` (scope `ledger:admin`); a second resolution is
`409 BREAK_ALREADY_RESOLVED`. Breaks are listed with filters `open`, `fileKind`, `kind`,
`currency`, `fileId` and keyset pagination. `GET /v1/ledgers/{ledgerId}/reconciliation-summary`
gives the day's file and break counts.

Events on topic `ledgerline.reconciliation`, keyed by ledger: `InboundFileIngested` (a file
reached `RECONCILED` or `REJECTED`), `ReconciliationBreakOpened`, `ReconciliationBreakResolved`.

## Settlement cash before payout

`PUT /v1/ledgers/{ledgerId}/reconciliation-settings` with `{"requireReconciledSettlement": true}`
makes card captures and refunds eligible for a merchant payout only once the deposit of their
settlement batch is matched on a bank statement. Off by default.

## Mapping to real formats (not implemented)

- **camt.053**: the statement header maps to `Stmt/Acct`, `Stmt/Bal` (opening `OPBD`, closing
  `CLBD`); a detail line maps to an `Ntry` with `ValDt`, `AcctSvcrRef` (bank reference),
  `CdtDbtInd` and `Amt` (sign), and the counterparty reference to `NtryDtls/TxDtls/Refs/EndToEndId`
  or remittance information.
- **BAI2**: `02` group header and `03` account record carry the opening ledger balance (type code
  010), `16` transaction details carry amount, bank reference and customer reference.
- **NACHA**: relevant to payout instructions and returns (return reason codes such as R02 account
  closed, R03 no account); Ledgerline's status file reasons are a small synthetic subset.
