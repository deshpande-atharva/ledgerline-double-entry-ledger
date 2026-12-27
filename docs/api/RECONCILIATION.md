# Reconciliation files and matching

Ledgerline ingests three kinds of inbound file and reconciles each against its own records:

| Kind | Source | Reconciled against | Moves money |
|---|---|---|---|
| `SETTLEMENT_REPORT` | a processor integration code (for example `SIM-A`) | settlement items of closed settlement batches | never |
| `PAYOUT_STATUS` | the bank code (for example `SIMBANK`) | the payouts of one payout instruction file | only through the payout outcome service (`PAID`, `RETURNED`) |
| `BANK_STATEMENT` | the bank code | closed settlement batches, `PAID` payouts and configured bank fee rules | posts bank cash for matched lines only |

The CSV formats are synthetic and produced by the processor simulator. Bank statements are also
accepted as a subset of ISO 20022 camt.053.001.08 (below). Ledgerline claims no conformance with
any real format and no ISO 20022 conformance or certification; the mapping of the other real
formats at the end of this page is a note for future work, not an implementation.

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

## ISO 20022 camt.053 statements (subset)

A `BANK_STATEMENT` upload whose first non-blank byte is `<` is read as a camt.053.001.08
bank-to-customer statement. It is validated against
`ledger-service/src/main/resources/iso20022/ledgerline-camt.053.001.08-subset.xsd`:

> Ledgerline camt.053 subset schema, derived from the public ISO 20022 message documentation; not
> the official ISO 20022 schema.

The official camt.053 schema files carry a notice that they are a licensed product redistributable
only by agreement with SWIFT, so they are not part of this repository. The subset schema was
written for Ledgerline from the published message documentation. It uses the official target
namespace `urn:iso:std:iso:20022:tech:xsd:camt.053.001.08`, so that a real camt.053.001.08
document within the subset validates unchanged (ADR-0040).

Supported subset, everything else rejected as `SCHEMA_INVALID`:

| Element | Use |
|---|---|
| `GrpHdr/MsgId`, `GrpHdr/CreDtTm` | required; not used for matching |
| exactly one `Stmt`: `Id`, `CreDtTm` (optional) | statement identity |
| `Stmt/Acct/Id/IBAN` or `Stmt/Acct/Id/Othr/Id`, `Stmt/Acct/Ccy` | account; the currency must be the upload's |
| exactly two `Stmt/Bal`: `Tp/CdOrPrtry/Cd` `OPBD` and `CLBD`, `Amt@Ccy`, `CdtDbtInd`, `Dt/Dt` | opening and closing balance in the account currency |
| `Ntry/Amt@Ccy`, `Ntry/CdtDbtInd` | signed line amount (credit positive) |
| `Ntry/Sts/Cd` | `BOOK` is booked; `PDNG` and `INFO` are skipped (not booked, not reconciled) |
| `Ntry/BookgDt/Dt`, `Ntry/ValDt/Dt` | value date, else booking date |
| `Ntry/AcctSvcrRef`, else `NtryDtls/TxDtls/Refs/AcctSvcrRef` | bank reference (required one way or the other) |
| `Ntry/BkTxCd` (`Domn/Cd`, `Fmly/Cd`, `Fmly/SubFmlyCd`, or `Prtry`) | `ACMT/MDOP/CHRG` marks a bank charge (`FEE`) |
| `NtryDtls/TxDtls/RmtInf/Ustrd` (first), else `Refs/EndToEndId` unless `NOTPROVIDED` | counterparty reference, the matching key of the CSV format |
| `Ntry/AddtlNtryInf` | description |

The opening balance plus the booked entries must equal the closing balance
(`STATEMENT_UNBALANCED`). One statement per file, at most 10,000 entries, nesting at most 16
deep. A booked entry becomes the same staged line the CSV format produces, so matching, posting
and breaks are identical for both formats.

The parser reads the document from memory only, with a streaming (StAX) reader that supports no
DTD, resolves no external entity and rejects any `DOCTYPE`; schema validation runs with external
DTD and schema access disabled and secure processing on. XXE, entity expansion and external
references are rejected (`XML_DOCTYPE_FORBIDDEN`, `XML_MALFORMED`, `XML_TOO_DEEP`) and covered by
tests.

**Official schema check (optional, local).** `./gradlew :ledger-service:officialCamtSchemaCheck`
validates simulator-generated camt.053 statements against the official camt.053.001.08 schema.
It is not part of `check`. Obtain `camt.053.001.08.xsd` from the ISO 20022 message catalogue
(iso20022.org) and place it at `.iso20022-official/camt.053.001.08.xsd` (ignored by git), or
point `-PofficialCamtXsd=<path>` or `LEDGERLINE_OFFICIAL_CAMT_XSD` at it. Never commit the file.
Without it the task fails and says how to obtain it. Continuous integration validates against the
subset schema only.

## Matching references that lead nowhere

Every result row carries `rule_set_version` (currently `recon-2`): the same inputs under the same
rule set give the same classifications. After the exact-key pass, lines whose reference names no
subject are matched in two more passes (ADR-0041):

1. **Composite.** A subject is a candidate when it is of the kind and integration the line's
   reference still reveals (if anything), its amount (and for report lines its fee) equals the
   line's exactly, and its expected date is within `matching.window-business-days` (default 2)
   of the line's date. A line is matched automatically only under **mutual uniqueness**: it has
   exactly one candidate, that candidate has exactly one candidate line among the lines being
   matched, and no open ambiguity already names it. The match then posts exactly as an exact-key
   match would.
2. **Many-to-one.** For a bank line still unmatched: combinations of 2 to
   `matching.max-subjects` (default 3) subjects of one kind, from at most `matching.pool-limit`
   eligible subjects nearest in date, whose amounts sum exactly to the line. Never automatic.

Anything with candidates but no mutually unique match is classified `AMBIGUOUS_MATCH`: a break
opens, no money moves, and up to `matching.max-candidates` (default 10) candidates are stored
with the break, ranked, each with its pass, subject type, subject ids and score.
`GET /v1/reconciliation-breaks/{breakId}/candidates` (scope `ledger:read`) lists them. A line
with no candidate keeps its P7 class (for example `UNEXPECTED_CREDIT`).

## Approvals (maker-checker)

Three actions take effect only after a second API key approves them (ADR-0042):

| Action | Proposed by | Effect on approval |
|---|---|---|
| `ADJUSTMENT` | `POST /v1/ledgers/{ledgerId}/approval-requests` | posts the `ADJUSTMENT` |
| `WRITE_OFF` | same, with `breakId` | posts the `ADJUSTMENT` and resolves the bank statement break `WRITTEN_OFF` |
| `MANUAL_MATCH` | `POST /v1/reconciliation-breaks/{breakId}/manual-match-requests` with `candidateId` | matches the ambiguous bank line to the candidate's subjects (one, or up to `max-subjects` of one kind summing to the line), records each subject against the line at most once, and posts bank cash once for the line as an automatic match would; the break resolves `MATCHED_MANUALLY` |

- Proposing needs `ledger:admin` and an `Idempotency-Key`; approving and rejecting
  (`POST /v1/approval-requests/{id}/approve|reject`, optional `{"note"}`) need `ledger:approve`
  and an `Idempotency-Key`. List and get: `ledger:admin` or `ledger:approve`.
- The approver must be a different key than the requester: `403 SELF_APPROVAL_FORBIDDEN`, and a
  database `CHECK (decided_by <> requested_by)`.
- `PROPOSED` moves once to `APPROVED` then `EXECUTED` in the same transaction, or to `REJECTED`,
  or to `EXPIRED` after `ledgerline.approvals.time-to-live` (default 72 h); a decided request is
  `409 APPROVAL_REQUEST_DECIDED`, an expired one `409 APPROVAL_REQUEST_EXPIRED`. At most one live
  request names a break (`409 APPROVAL_REQUEST_EXISTS`). Concurrent approvals execute once.
- The proposal is checked when it is made (accounts, currencies, the break, the candidate) and
  again in full when it executes; a failure at execution leaves the request `PROPOSED`.
- **Protected adjustments.** An `ADJUSTMENT` touching bank cash, settlement clearing, payouts in
  transit or any merchant payable is refused by `POST /v1/ledgers/{ledgerId}/transactions` with
  `422 ADJUSTMENT_REQUIRES_APPROVAL`, and a deferred database trigger refuses it at commit unless
  it carries an executed approval. A break is resolved `WRITTEN_OFF` or `MATCHED_MANUALLY` only by
  an executed approval (`422 RESOLUTION_REQUIRES_APPROVAL` from the resolve endpoint; enforced by
  the database).
- Only stored candidates are manually matchable, many-to-one candidates included; an ambiguous
  settlement report line is resolved as `EXTERNAL_FIX` or `FALSE_POSITIVE`.
- Events on topic `ledgerline.approvals`, keyed by ledger: `ApprovalRequested`, `ApprovalDecided`
  (status `APPROVED` once executed, `REJECTED` or `EXPIRED`).

Principals are API keys. Two keys held by one person defeat the control; real four-eyes needs
human identities, which Ledgerline does not have yet.

## Breaks

A break is opened once per finding (a unique dedupe key), always `OPEN`, and resolved once:

| Resolution | Use |
|---|---|
| `AUTO_TIMING` | only for `TIMING`, by the system |
| `MATCHED_LATER` | by the system when later evidence matches the subject |
| `WRITTEN_OFF` | bank statement breaks only, through an executed `WRITE_OFF` approval; names the POSTED `ADJUSTMENT` it posted, which moves bank cash in the break's currency (checked by the database) |
| `MATCHED_MANUALLY` | `AMBIGUOUS_MATCH` bank statement breaks only, through an executed `MANUAL_MATCH` approval |
| `EXTERNAL_FIX` | corrected outside Ledgerline |
| `FALSE_POSITIVE` | the finding was wrong |

`POST /v1/ledgers/{ledgerId}/reconciliation-breaks/{breakId}/resolve` with
`{"resolution", "note", "adjustmentTransactionId"}` (scope `ledger:admin`); a second resolution is
`409 BREAK_ALREADY_RESOLVED`. Only `EXTERNAL_FIX` and `FALSE_POSITIVE` are accepted there; the
approval-only resolutions return `422 RESOLUTION_REQUIRES_APPROVAL`. Breaks are listed with filters `open`, `fileKind`, `kind`,
`currency`, `fileId` and keyset pagination. `GET /v1/ledgers/{ledgerId}/reconciliation-summary`
gives the day's file and break counts.

Events on topic `ledgerline.reconciliation`, keyed by ledger: `InboundFileIngested` (a file
reached `RECONCILED` or `REJECTED`), `ReconciliationBreakOpened`, `ReconciliationBreakResolved`.

## Settlement cash before payout

`PUT /v1/ledgers/{ledgerId}/reconciliation-settings` with `{"requireReconciledSettlement": true}`
makes card captures and refunds eligible for a merchant payout only once the deposit of their
settlement batch is matched on a bank statement. Off by default.

## Mapping to real formats (not implemented)

- **BAI2**: `02` group header and `03` account record carry the opening ledger balance (type code
  010), `16` transaction details carry amount, bank reference and customer reference.
- **NACHA**: relevant to payout instructions and returns (return reason codes such as R02 account
  closed, R03 no account); Ledgerline's status file reasons are a small synthetic subset.
