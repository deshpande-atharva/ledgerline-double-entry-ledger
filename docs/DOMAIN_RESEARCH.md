# Domain Research

This is a living document. It records the domain model Ledgerline is built on and is revised as
design decisions are made and checked against references. It currently reflects working
knowledge that has not yet been checked against cited references; see
[Sources](#sources).

## Double-entry bookkeeping

Every economic event is recorded as a **transaction** made of two or more **entries**. Each entry
debits or credits one account. For each currency in a transaction, total debits equal total
credits. In Ledgerline this is represented as signed amounts: within a transaction, the signed
amounts per currency sum to zero (INV-01).

Because every movement has an equal and opposite side, money is never created or destroyed by
the ledger itself: the sum of all balances per currency (the trial balance) is zero (INV-06). An
imbalance is always evidence of a defect, never a rounding artefact; rounding differences are
posted explicitly (INV-13).

## Account types and normal balances

| Type | Normal balance | Increases with | Examples in this platform |
|---|---|---|---|
| Asset | Debit | Debit | Cash at the settlement bank, receivable from the processor |
| Liability | Credit | Credit | Customer wallet balances, amounts owed to merchants |
| Equity | Credit | Credit | Retained earnings |
| Revenue | Credit | Credit | Processing fee income |
| Expense | Debit | Debit | Processor fees, write-offs |

The **normal balance** is the side on which an account's balance is usually positive. It
determines how a balance is presented and which direction a no-negative constraint protects. A
customer wallet is a liability of the platform: a customer top-up credits the wallet liability and
debits cash.

## Posted, pending and available balances

- **Posted balance**: the sum of posted entries. Posted entries are final; they are never edited
  or deleted (INV-02).
- **Pending balance**: the sum of posted and pending entries. Pending entries represent effects
  that are expected but not final, such as an authorization hold.
- **Available balance**: what the account holder may spend now. For a wallet with a credit normal
  balance it is the posted balance reduced by pending debits (holds). Pending credits are not
  normally made available before they post.

A pending entry has exactly two possible futures: it is posted (as a new posted entry, or by a
single permitted state transition) or it is discarded. Once posted or discarded it never changes
again. This keeps history immutable while still letting holds reserve funds.

## Authorization, capture and settlement

For card acquiring:

1. **Authorization**: the issuer approves the amount and reserves the cardholder's funds. No money
   moves between institutions.
2. **Capture**: the merchant confirms the amount to be charged, which may be less than authorized
   (partial capture). Some flows allow multiple partial captures.
3. **Clearing and settlement**: the processor submits captured transactions through the network,
   receives funds, deducts fees, and pays the net amount to the acquirer or platform, usually in
   a daily batch with a **payout report** listing the items included.
4. **Refunds and chargebacks** flow in the opposite direction and appear in later payouts.

For the stored-value wallet the platform plays the issuer role itself: an authorization places a
hold on the customer's available balance, a capture posts the spend, and a release or expiry
returns the unused amount.

The invariant for holds is that captured plus released never exceeds authorized, and every hold
ends in exactly one terminal state (INV-07).

## Value date and booking order

- **Booking (posting) time** is when the ledger records the transaction. It defines the order of
  entries and of account versions.
- **Effective date (value date)** is the date on which the movement counts economically, for
  example for interest, period reporting or settlement. It may be earlier than the booking time
  (a late-arriving event) or, in some flows, later.

The two orders differ. Ledgerline therefore supports balances as of an account version (booking
order) and as of an effective date (value order). Once an accounting period is closed, no entry
may carry an effective date inside it (INV-12); late items are booked into the open period with
a reference to the original date.

## Reconciliation and breaks

Reconciliation compares what the ledger expects to have happened with what an external party
reports. A **break** is any item that does not match. Ledgerline classifies breaks as:

| Break type | Meaning | Typical cause |
|---|---|---|
| Missing in ledger | An external line has no ledger counterpart. | Event never received, or ingestion failed. |
| Missing in statement | A ledger expectation has no external counterpart. | Processor has not paid it yet, or dropped it. |
| Duplicate | The same item appears more than once on one side. | Duplicate event delivery, or a duplicated file line. |
| Amount mismatch | Items match by reference but amounts differ. | Fee not modelled, partial capture, data error. |
| Timing | Item appears in a different settlement window than expected. | Cutoff differences between systems. |
| Currency mismatch | Items match by reference but currencies differ. | Conversion applied externally, or data error. |

Every expected item and every external line ends up either matched or in exactly one break
(INV-11). Breaks are resolved by a late match, a write-off, or an adjusting transaction; manual
adjustments require approval by a second person (maker-checker).

## External file roles

- **Processor payout report (CSV)**: lists the items the processor included in a payout, with
  gross amounts, fees and the net amount paid. It is reconciled against expected-settlement items
  from the ledger.
- **Bank statement (ISO 20022 camt.053)**: the bank's end-of-day account statement, with opening
  and closing balances and booked entries. Ledgerline parses only a documented subset of camt.053
  (statement identification, account, balances, and entry amount, currency, credit/debit
  indicator, booking and value dates, and references). It makes no claim of ISO 20022
  conformance. The statement confirms that the net payout actually reached the bank account.

Reconciling both closes the chain: ledger expectation, processor payout, bank receipt.

## Sources

No external references have been cited yet. Sources will be added here as specific claims are
checked, with a note of which section each one supports. Candidates to consult:

- ISO 20022 message definitions for camt.053 (BankToCustomerStatement).
- Card network and processor documentation on authorization, capture, clearing and settlement.
- Accounting references on double-entry bookkeeping and normal balances.
