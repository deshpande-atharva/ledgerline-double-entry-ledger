# ADR-0039: Recognizing bank cash only from matched statement lines

- Status: Accepted
- Date: 2026-12-26

## Context

Until now, settlement left processor money in `SETTLEMENT_CLEARING` and payouts left merchant
money in `PAYOUTS_IN_TRANSIT`: Ledgerline did not claim cash it had not seen. The bank statement
is the first evidence that cash moved. Recognizing it must be exact, happen once per line, and
never be invented to make numbers agree.

## Options

1. **Post on expectation** (at settlement close or at `PAID`) and correct on mismatch. Balances
   look final earlier, but the ledger then claims cash that may never arrive.
2. **Post only for statement lines that match exactly**, one transaction per line; everything else
   is a break.

## Decision

Option 2.

- A new system role `BANK_CASH` (asset, debit-normal) per ledger and currency, given to the chart
  of accounts' existing bank cash account (backfilled by migration for existing ledgers), and a
  new `BANK_FEE_EXPENSE` account and role, also added to existing ledgers.
- Three transaction kinds, each linked to exactly one statement line: `BANK_DEPOSIT` (debit bank
  cash, credit settlement clearing, the batch net; a negative net reverses the sides),
  `PAYOUT_CLEARED` (debit payouts in transit, credit bank cash, the payout amount) and `BANK_FEE`
  (debit bank fee expense, credit bank cash). They are posted through the posting engine in the
  reconciliation transaction. A deferred trigger requires each such transaction to belong to
  exactly one matched line of its ledger with the right amount, accounts and kind (`LL161`);
  none can be reversed.
- Unmatched lines post nothing. A difference between bank cash and the statement (closing
  balance against bank cash plus the first opening balance plus open break lines) opens a
  `CASH_BALANCE_DIFFERENCE` break. Writing off a cash break requires a separately posted
  adjustment.
- Optional per ledger (`require_reconciled_settlement`): card captures and refunds become payable
  to merchants only after their batch deposit is matched. Off by default to keep existing
  behavior.

## Consequences

- `SETTLEMENT_CLEARING` equals closed batch nets less matched deposits, and `PAYOUTS_IN_TRANSIT`
  equals created, submitted and paid payouts less cleared ones; the verifier checks both, plus
  bank cash against matched lines.
- Bank cash lags real cash until statements arrive; review items flag deposits and payout debits
  not seen past a threshold.
- Opening balances are not posted: a statement's opening balance is used as the anchor for the
  cash comparison only.

## Revisit triggers

Multiple bank accounts per currency, intraday statements, or a need to recognize interest and
other bank-originated movements automatically.
