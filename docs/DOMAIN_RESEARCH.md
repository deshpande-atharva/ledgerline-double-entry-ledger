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

## Balance formulas

Each account keeps four non-negative sums: posted debits (PD), posted credits (PC), and the
pending-only debits (pd) and credits (pc). Pending sums cover entries that are still pending; they
are not cumulative with the posted sums. Balances are signed so that a positive value is on the
account's normal side:

| Normal balance | Posted | Pending | Available |
|---|---|---|---|
| Credit | PC − PD | (PC + pc) − (PD + pd) | PC − (PD + pd) |
| Debit | PD − PC | (PD + pd) − (PC + pc) | PD − (PC + pc) |

Available balance counts pending entries against the account (a hold on a wallet is a pending
debit) but not pending entries in its favour, so funds are reserved before they move and are not
spendable before they arrive. The formulas are implemented once, in `BalanceSums.balances`, with
overflow-checked arithmetic.

Historical balances (as of an account version, or as of an effective time) are computed from
posted entries only. Pending amounts are not reconstructed for past points in time.

## Booking order is not commit order

Every transaction gets a `booking_seq` from a PostgreSQL identity column when it is inserted.
Values increase in the order transactions are *booked*, but they are not a commit order:

- a transaction that takes a lower value can commit after one that took a higher value, because
  values are assigned at insert time and commits happen later;
- values can have gaps, because a rolled-back transaction still consumes its value.

A reader that has seen everything up to `booking_seq = N` may later find a newly committed
transaction with a value below `N`. `booking_seq` must therefore never be used as a commit
watermark, for example to page through "new" transactions for event publication. Per-account
ordering uses `account_version`, which is assigned under the account row lock and is therefore
gap-free and in commit order for that account.

The outbox applies the same rule. `outbox_events.seq` is an identity column, so the relay selects
rows by `published_at IS NULL` and never resumes from the last published `seq`; a test commits a
row with a lower `seq` after a later row has been published and requires it to be published. The
per-aggregate order consumers rely on comes from `aggregate_version`, allocated under the
aggregate's lock, which plays the role `account_version` plays for accounts.

## Events and delivery guarantees

A message broker and a database cannot commit atomically together, so a system that writes to
both either loses messages or publishes facts that were rolled back, unless one of them is
derived from the other. Ledgerline derives the events from the database: the event is a row
written with the fact, and a relay copies it to the broker afterwards. The resulting guarantees:

- **At least once.** A relay that publishes and then crashes before recording the publication
  publishes again. Consumers therefore see duplicates and must recognise them by event id.
- **Per-aggregate order, not global order.** Events of one payment are in timeline order on one
  partition; events of different aggregates have no defined order relative to each other.
- **Effectively-once business effects.** At-least-once delivery plus idempotent consumers whose
  side effects and deduplication record commit in one database transaction. Delivery itself
  stays at least once end to end: a consumer whose effect is outside its database (an email, a
  webhook) cannot make it atomic with its inbox and must make the external call idempotent
  instead.
- **Eventual consistency of read models.** A projection lags its source; it is correct once it
  has consumed up to a known point, which is how its health is checked.

The ledger never reads events back to compute balances: balances come from the journal, and the
events are a copy for other systems.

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

### Hold lifecycle in Ledgerline

```
AUTHORIZED --capture (once, amount <= authorized)--> CAPTURED
AUTHORIZED --release---------------------------------> RELEASED
AUTHORIZED --expiry job, at or after expires_at------> EXPIRED
```

- **Authorize** records a `HOLD_AUTHORIZATION` transaction in `PENDING` status with a pending
  debit of the source (for example a customer wallet) and a pending credit of the destination
  (for example merchant payable). The source's available balance drops at once
  (`available = PC - (PD + pd)` for a credit-normal wallet); its posted balance is unchanged. A
  no-negative source must cover the hold.
- **Capture** archives the authorization (`PENDING -> ARCHIVED`, its entries
  `PENDING -> DISCARDED`) and posts a separate `HOLD_CAPTURE` transaction, effective at capture
  time, for the captured amount. Any uncaptured remainder is released by the archive. A hold is
  captured at most once; multiple partial captures are a non-goal.
- **Release** and **expiry** archive the authorization without posting anything. Expiry is done
  by a scheduled job attributed to the system principal; capture is refused from the moment the
  expiry time passes, even if the job has not run yet.

Why capture is a separate transaction rather than flipping the pending entries to posted: an
entry's effective time is pinned to its transaction's immutable effective time. Posting the
authorization's entries in place would value-date the captured money at authorization time,
possibly days earlier and possibly inside a period that has since closed. A separate capture
transaction is effective when the capture happens, carries the captured amount rather than the
authorized one, and leaves the authorization as an auditable record of what was reserved
([ADR-0013](adr/0013-capture-as-separate-transaction.md)).

Worked example (USD, cents): a wallet holds 10.00 posted. Authorizing 4.00 leaves posted 10.00,
available 6.00, and merchant payable pending +4.00. Capturing 2.50 discards the 4.00 pending pair
and posts 2.50 from wallet to merchant: the wallet ends with posted and available 7.50, the
merchant with posted 2.50, and no pending amounts remain.

Discarding a pending entry increments the account's balance version (the balance row changed)
but creates no entry and consumes no entry version. The verifier therefore expects an account's
version to equal its number of entries plus its number of discarded entries.

## Reversals and adjustments

Posted history is never edited (INV-02). Corrections are new transactions linked to the
original (INV-08):

- A **reversal** mirrors every posted entry of its target with the direction flipped, so the
  pair nets to zero on every account. It is effective no earlier than its target (by default
  now, in the current open period), is allowed at most once per transaction, and a reversal
  cannot itself be reversed; a mistaken reversal is corrected by posting the original movement
  again. A reversal is an ordinary posting for the no-negative rule: if the funds have been spent
  it is rejected rather than forced.
- An **adjustment** is a free-form balanced transaction with a mandatory reason and an optional
  reference to the transaction it corrects, for example a write-off against suspense. Approval by
  a second person (maker-checker) is a later requirement (FR-15).

## Chart of accounts and money flows

Every ledger starts with this chart, in the ledger's currency:

| Code | Type | Normal | No-negative | Purpose |
|---|---|---|---|---|
| `BANK_CASH` | Asset | Debit | No | Cash held at the settlement bank |
| `PROCESSOR_RECEIVABLE` | Asset | Debit | No | Captured card volume the processor owes the platform |
| `SETTLEMENT_CLEARING` | Asset | Debit | No | Settled volume expected to arrive in the bank |
| `MERCHANT_PAYABLE` | Liability | Credit | No | Amounts owed to merchants |
| `CUSTOMER_WALLETS` | Liability | Credit | Yes | Stored value owed to wallet customers |
| `FEE_REVENUE` | Revenue | Credit | No | Fees charged to merchants |
| `FX_POSITION_<CCY>` | Asset | Debit | No | Currency position used by FX conversions; carries the system role `FX_POSITION` |
| `SUSPENSE` | Liability | Credit | No | Money received that cannot yet be attributed |
| `WRITE_OFF_EXPENSE` | Expense | Debit | No | Amounts written off |

Only customer wallets forbid negative balances: the platform must never let a customer spend
money it does not hold. Asset and clearing accounts may go negative transiently (for example, when
a payout leaves the bank before a settlement arrives). Further accounts, such as per-customer
wallets, are opened with `LedgerSetupService.openAccount`.

### Worked example (USD, amounts in cents)

| # | Event | Debit | Credit |
|---|---|---|---|
| 1 | Card capture of $100.00 for a merchant; the platform keeps a $2.90 fee | `PROCESSOR_RECEIVABLE` 10000 | `MERCHANT_PAYABLE` 9710, `FEE_REVENUE` 290 |
| 2 | End-of-day settlement: the processor confirms the capture for payout | `SETTLEMENT_CLEARING` 10000 | `PROCESSOR_RECEIVABLE` 10000 |
| 3 | The processor payout arrives at the bank | `BANK_CASH` 10000 | `SETTLEMENT_CLEARING` 10000 |
| 4 | Merchant payout | `MERCHANT_PAYABLE` 9710 | `BANK_CASH` 9710 |
| 5 | Customer tops up a wallet with $50.00 by bank transfer | `BANK_CASH` 5000 | `CUSTOMER_WALLETS` 5000 |
| 6 | Customer spends $20.00 from the wallet at a merchant | `CUSTOMER_WALLETS` 2000 | `MERCHANT_PAYABLE` 2000 |
| 7 | An unidentified $7.00 bank credit arrives | `BANK_CASH` 700 | `SUSPENSE` 700 |

Resulting balances (positive on the normal side):

| Account | Balance |
|---|---|
| `BANK_CASH` | 5990 |
| `PROCESSOR_RECEIVABLE` | 0 |
| `SETTLEMENT_CLEARING` | 0 |
| `MERCHANT_PAYABLE` | 2000 |
| `CUSTOMER_WALLETS` | 3000 |
| `FEE_REVENUE` | 290 |
| `SUSPENSE` | 700 |

Assets (5990) equal liabilities (2000 + 3000 + 700) plus revenue (290), and the trial balance is
zero. A spend of more than $30.00 from the wallet after step 6 would be rejected with
`INSUFFICIENT_AVAILABLE_BALANCE`. The example is executed as an integration test
(`PostingServiceIT.documentedMoneyFlowsProduceDocumentedBalances`).

Processor fees charged *to* the platform, chargebacks and refunds are not modelled yet; they will
need their own expense and receivable accounts.

## Foreign exchange conversion

A ledger account has exactly one currency, and every transaction balances per currency, so money
cannot move directly from a USD account to a EUR account. A conversion is therefore two balanced
movements, one in each currency, joined through FX position accounts: the source currency moves
from the source account into its FX position account, and the target currency moves from its FX
position account into the target account. Each pair balances on its own; nothing balances across
currencies.

| Leg | Account | Direction | Currency |
|---|---|---|---|
| 1 | Source account | Debit | source |
| 2 | FX position account of the source currency | Credit | source |
| 3 | FX position account of the target currency | Debit | target |
| 4 | Target account | Credit | target |

FX position accounts are found by their system role (`FX_POSITION`) and currency, at most one per
ledger and currency, and always allow negative balances: a position can be long or short. The
ledger's template creates the one for its default currency; others are opened through the
accounts endpoint with `systemRole`.

### Rate convention and rounding

A rate is quoted as target currency units per one source currency unit (for USD to EUR at
1.0845, one dollar buys 1.0845 euros). Amounts are held in minor units, so the exponents enter the
product:

```
unrounded target minor = source minor x rate x 10^(target exponent - source exponent)
```

The product is exact (`BigDecimal` in Java, `numeric` in PostgreSQL). It is then rounded to a
whole minor unit with HALF_EVEN ("banker's rounding"): a fraction above one half rounds up, below
one half rounds down, and exactly one half rounds to the even neighbour. HALF_EVEN is chosen
because over many conversions ties round up and down equally often, so the rounding does not
drift systematically in either direction, which HALF_UP would.

The residual is `unrounded - rounded`, at most half a minor unit in magnitude. It is recorded with
the conversion, together with the rate, its source and quote reference, the unrounded result and
the rounding mode, but not posted: it is a fraction of a minor unit, which no entry can carry, and
both currencies already balance without it. The record lets anyone recompute the conversion and
sum the rounding effect over time.

### Worked example

Two conversions from a USD wallet, rates as quoted by a treasury desk:

| Conversion | Source | Rate | Unrounded target | Target | Residual |
|---|---|---|---|---|---|
| USD to EUR (2 to 2) | 1000 cents ($10.00) | 1.0845 | 1084.5 | 1084 (EUR 10.84; a tie, 1084 is even) | 0.5 |
| USD to JPY (2 to 0) | 10000 cents ($100.00) | 151.2345 | 15123.45 | 15123 (JPY 15,123) | 0.45 |
| KWD to USD (3 to 2) | 1000 fils (KWD 1.000) | 3.2567 | 325.67 | 326 ($3.26) | -0.33 |

The first conversion posts: debit USD wallet 1000, credit `FX_POSITION_USD` 1000, debit
`FX_POSITION_EUR` 1084, credit EUR wallet 1084. After it, the USD position account shows -10.00 and
the EUR position account 10.84 (on their debit side). These amounts are covered by
`FxConversionServiceIT` and `FxConversionApiIT`.

Reversing a conversion mirrors all four legs at the same amounts; it does not reconvert at a new
rate. The conversion record stays as the history of the original. Valuing open positions in a
reporting currency (revaluation) and FX profit and loss are not modelled.

## Payments over processors and wallets

A payment is the merchant-facing view of money movement: a payment intent records what the merchant
asked for, and each request to a processor is an attempt. Ledgerline posts to the ledger only what
is known to have happened.

### Card and wallet money movement

| Step | Card (external processor) | Wallet (stored value held by the platform) |
|---|---|---|
| Authorize | The processor reserves the cardholder's funds. Nothing is owed yet, so no ledger entry. | A hold moves the amount from the customer's wallet to the merchant payable as pending entries, reducing the wallet's available balance. |
| Capture | One `PAYMENT_CAPTURE` transaction: debit the processor's receivable account with the gross amount, credit the merchant payable with gross minus fee, credit fee revenue with the fee. | The hold is captured for the captured amount (a posted transaction from wallet to merchant payable). If a fee applies, a `PAYMENT_FEE` transaction moves it from the merchant payable to fee revenue, in the same database transaction. |
| Cancel | The processor voids the authorization. No ledger entry. | The hold is released; the pending entries are discarded. |

A partial capture charges less than was authorized. The remainder is released at the same time:
for a wallet through the hold capture, which discards the pending entries; for a card only on the
payment record, since its authorization never reached the ledger. Each payment is captured at most
once.

Registering a merchant opens its own payable account, and registering a processor opens its own
receivable account, both in the ledger and alongside the template chart.

The merchant payable may go negative: later refunds and chargebacks can take back more than the
merchant is currently owed.

### Authorization versus capture

Authorization asks whether the money can be taken and reserves it; capture takes it. Separating
them lets a merchant charge on shipment, charge less than reserved, or cancel without a refund.
Automatic capture mode runs both in one request, still as two processor operations with their
own attempts, so a failure between them leaves an authorized payment that can still be captured.

### Timeout ambiguity

A request that times out after it was sent may or may not have been processed. Treating it as
failed risks losing a charge that happened; resending it to another processor risks charging
twice. Ledgerline therefore distinguishes:

- **definite** answers: success, decline, or a rejection (4xx) without effect;
- **not sent**: the request provably never reached the processor (connection refused, connect
  timeout, open circuit breaker);
- **unknown**: anything after which the processor may have acted (read timeout, connection lost
  after sending, 5xx, malformed answer).

An unknown outcome is resolved only by the same processor: by asking it about the operation's
idempotency key, or by resending with the same key, which the processor answers with its recorded
result instead of processing again. The key is deterministic per payment and operation
(`pay_<payment>_<operation>_<n>`), so every resend of one operation carries it.

A processor that has no record of a request sent moments ago may still be processing it, so "no
record" decides nothing until a settle window (30 seconds by default) has passed since the request
was sent. After it, an unknown authorization fails rather than being resent, so a customer who has
already left is never authorized late; a capture or cancel is resent with the same key, which the
processor applies at most once.

### Authorization reversals and fencing

Card networks let an acquirer cancel an authorization it no longer wants (an authorization
reversal), which releases the cardholder's funds before the authorization would lapse. Ledgerline
uses the same idea defensively. When an authorization is given up as failed while the processor
might still act on it (no record after the settle window, a definite failure, or an unknown
outcome resolved to failure), the service sends a cancel under the authorization's own key to the
same processor. The processor records a tombstone for that key: an authorization arriving later
under it is refused, and a cancel of a key it never saw succeeds without effect. The fence is an
attempt of its own (operation `FENCE`) so it is retried like any other uncertain request; the
payment stays `FAILED` throughout. Without the fence, a delayed authorization could be applied
after Ledgerline had told the merchant the payment failed, leaving an orphan hold on the
cardholder's funds until it expired ([ADR-0021](adr/0021-authorization-fencing.md)).

If the service stops between sending and recording the answer, the attempt stays pending. A
recovery job moves such payments to the matching unknown state once the request timeouts plus a
margin have passed, and the resolver then asks the processor. The ledger effect is written only
when the outcome is recorded, so an interruption can delay it but never lose or duplicate it.

### Fees

The merchant fee is a rate in basis points plus a fixed amount, applied to the captured amount:

`fee = round_half_even(captured x fee_bps / 10000) + fee_fixed`, capped at the captured amount.

Half-even rounding avoids a systematic bias when many fees fall on an exact half cent: 0.5 cent
rounds to 0 and 1.5 cents to 2. The cap means a merchant is never charged more than the payment
itself; the merchant payable can still be reduced to zero by a fixed fee on a tiny payment.

### Refunds and the fee policy

A refund returns part or all of a captured payment to the customer. A payment can be refunded
several times; the refunds that have not failed never add up to more than the captured amount.
A refund still in progress, or whose outcome is unknown, keeps its amount reserved against that
limit, so two refunds racing each other cannot together exceed it; a refund that definitively
failed releases its amount. The payment's status follows from the total actually refunded:
`CAPTURED` while nothing is, `PARTIALLY_REFUNDED` while part is, `REFUNDED` once all of it is.

| Payment | Ledger effect of a confirmed refund (one `REFUND` transaction) |
|---|---|
| Card | Debit the merchant payable, credit the processor's receivable: the processor returns the money to the cardholder and will pay out that much less. |
| Wallet | Debit the merchant payable, credit the customer's wallet. No processor is involved, so the refund is confirmed when it is recorded. |

A card refund follows the same protocol as a capture: the refund is recorded with a pending
request in one database transaction, the processor is called with none open, and the answer is
recorded in another. Nothing is posted until the processor confirms; an unknown answer is
resolved with the same processor under the refund's own key (`pay_<payment>_refund_<refund>_1`,
fixed for the refund, since every refund is a new record).

Fees are not refunded: the merchant keeps paying the fee charged at capture, so a fully refunded
payment leaves the merchant payable short by the fee. This is a policy choice, common among card
acquirers, and the reason the merchant payable is allowed to go negative. Refunding the fee in
proportion would be a configurable policy; it is not offered.

### Worked example (USD, amounts in cents)

A merchant with `fee_bps = 290` and `fee_fixed = 30` takes a card payment of 100.00, authorized and
then captured in full. The fee is `round_half_even(10000 x 290 / 10000) + 30 = 290 + 30 = 320`.

| Account | Debit | Credit |
|---|---|---|
| processor receivable | 10000 | |
| merchant payable | | 9680 |
| `FEE_REVENUE` | | 320 |

The same payment from a customer wallet holding 150.00:

1. Authorization: a hold of 10000 makes the wallet's available balance 50.00; its posted balance
   stays 150.00.
2. Capture of 60.00: the hold is captured for 6000, the remaining 4000 is released, and the fee
   `round_half_even(6000 x 290 / 10000) + 30 = 174 + 30 = 204` moves from the merchant payable to
   fee revenue. The wallet ends at 90.00 posted and available, the merchant payable at 57.96 and
   fee revenue at 2.04.

Both payments were run against the local environment with the processor simulator: the merchant
payable ended at 154.76 (96.80 from the card payment plus 57.96) and the verifier and a balance
rebuild found nothing.

### Processor callbacks

Processors notify outcomes asynchronously as well as answering requests: a webhook-style
callback that names the operation, the idempotency key the request carried and how it ended.
Callbacks are a convenience for the processor's client, not an authority over it. They can arrive
before the synchronous answer, after a timeout, twice, or out of order (the callback of an
authorization after that of its capture), and in rare cases they disagree with an answer already
received.

Ledgerline treats a callback as one more piece of evidence about an operation, of the same kind
as an inquiry's answer, and applies it with the same rules:

- it settles an operation only while that operation is still awaiting its outcome (in flight or
  unknown) under the callback's key;
- otherwise it is checked against the recorded outcome: agreement changes nothing; disagreement
  about whether the operation took effect is set aside for an operator, because either side could
  be wrong and acting on it could move money twice or move a payment backwards;
- repeated deliveries of one event are recognized by the processor's event id and have no effect;
- a callback is stored durably before it is acknowledged, because a processor that receives a 2xx
  stops retrying.

The callback is authenticated by an HMAC over its timestamp and body under a secret shared with
the processor, with a short acceptance window around the timestamp so that a recorded delivery
cannot be replayed later.

### Authorization expiry

An authorization is a promise by the issuer, through the processor, to honour a capture for a
limited time; afterwards the reserved funds are freed and a capture is refused. Card schemes and
processors set this window; Ledgerline uses one configurable window. An expired authorization has moved no money in the
ledger, so expiring a card payment is only a status change.

A wallet payment's authorization is a ledger hold, so its expiry does move pending amounts: the
hold's pending entries are discarded and the wallet's available balance is restored. The hold
belongs to the payment, and the two expire together in one transaction; the generic hold-expiry
job leaves such holds alone, so a payment can never be `AUTHORIZED` over an expired hold.

The local expiry is computed from the first authorization request, which is sent before the
processor can have started its own window, so Ledgerline stops accepting captures no later than
the processor would. A processor that refuses a late capture anyway gives a definite rejection
with no effect.

## Card settlement

### T+N, cutoffs and business days

A processor does not pay each capture as it happens. It groups a day's captures and refunds and
pays their net amount a fixed number of business days later: T+1 means one business day after the
trade day. Which day an item trades on depends on a **cutoff**, a time of day in the processor's
time zone: an item recorded before the cutoff of a business day belongs to that day; one recorded
at or after it, or on a weekend or holiday, belongs to the next business day. Banks do not move
money on weekends and holidays, so business days are counted on a calendar of the market the
processor settles in. Ledgerline models this with a business calendar (time zone and holidays)
and settlement terms per processor integration and currency (calendar, cutoff, lag), and computes
`settlement date = trade day + lag business days` with a pure function
([ADR-0033](adr/0033-settlement-calendar-rules.md)). Cutoffs falling in a daylight-saving gap move
forward by the gap; in an overlap the earlier instant counts.

### Processor fees versus platform fees

Two different fees appear around a card payment:

- the **platform fee** is what Ledgerline's operator charges the merchant, posted at capture from
  the merchant payable to `FEE_REVENUE` (see "Fees" above);
- the **processor fee** is what the processor charges the platform, withheld from the payout. It
  is known from the processor's fee schedule (here basis points rounded HALF_EVEN plus a fixed
  amount, capped at the item's gross) and is booked at settlement to `PROCESSOR_FEE_EXPENSE`.

Whether a processor charges a fee on refunds varies; each fee schedule says so (`NONE` by default,
or `CHARGE` with the same formula on the refund's absolute amount).

### Settlement accounting and negative batches

Until settlement, the processor receivable holds what the processor owes for captures less
refunds. When a batch closes, the receivable is relieved of the batch's gross G, the processor's
fee F is expensed, and the net N = G - F is moved to settlement clearing, the amount the platform
expects to receive ([ADR-0032](adr/0032-settlement-accounting.md)). When refunds exceed captures,
G is negative: the receivable is debited, and clearing is credited because the platform owes the
processor; the processor will deduct it from a later payout or debit the platform's account.

Worked example (USD, cents; fee 250 bps + 10 per capture, no refund fee): captures of 10000 and
5001, a refund of 1000 on the same day give G = 14001; fees round_half_even(10000 x 0.025) + 10 =
260 and round_half_even(5001 x 0.025) + 10 = 125 + 10 = 135, so F = 395 and N = 13606. The
settlement transaction credits the receivable 14001, debits clearing 13606 and debits processor
fee expense 395.

### Why bank cash waits for reconciliation

Closing a batch fixes what the processor should pay, not what arrives. A payout can be short, late,
split or missing, and only the bank statement shows what reached the account. Posting bank cash at
settlement would book money the bank has not confirmed, so the expected net stays in settlement
clearing until reconciliation matches a statement line and moves it to bank cash; a difference
becomes a break to explain, not a silent error in the cash balance.

## Merchant payouts

### What the platform owes a merchant

A merchant's payable account (a credit-normal liability) holds what the platform owes it. A card
capture credits the captured amount less the platform fee; a wallet capture credits the gross and
the wallet fee debits it; a refund debits it. Processor fees are the platform's expense and do not
reduce what the merchant is owed. A payout pays part of that balance out; the merchant amount of
each payable item is exactly what its source transaction moved on the payable, signed, so payouts
add up to the payable movements by construction.

### Schedules and rolling availability

Platforms pay merchants on a schedule (daily, weekly) and only funds that have become available.
Availability rolls: each day some older items become payable while newer ones wait. Ledgerline
makes a card item available once its settlement batch is closed, that is once the processor's
obligation to pay is fixed, and a wallet item a configurable number of business days after its
effective day, a hold against early refunds and disputes. A payout date that falls on a holiday
moves to the next business day; the expected arrival adds the payout lag in business days. Items
below a minimum, a negative net (refunds exceeding captures) or a disabled merchant carry forward:
nothing is lost, the items wait for a later date.

Paying a merchant from a closed batch before the processor's deposit is reconciled is a business
choice: the platform advances money it expects but has not seen. Ledgerline makes that choice and
records it as a risk for reconciliation to revisit.

### In-transit accounting

Creating a payout moves its amount from the merchant payable to payouts in transit (a liability):
the platform no longer owes the merchant, it owes the bank instruction. When the bank pays, the
cash leaves the platform's bank account; the matching entry (in transit debited, bank cash
credited) belongs to bank statement reconciliation, for the same reason settlement cash waits for
it: only the statement shows what really left the account, and when.

Worked example (USD, cents): a merchant has a card capture of 10000 with a platform fee of 300
(payable +9700), a wallet capture of 5000 with a wallet fee of 150 (payable +5000, -150) and a
refund of 1000 (payable -1000). Once all are eligible, the payout is 9700 + 5000 - 150 - 1000 =
13550: PAYOUT debits the payable 13550 and credits in transit 13550. If the bank returns it,
PAYOUT_REVERSAL debits in transit 13550 and credits the payable 13550, and the four items are paid
again on the next date.

### Returns

A bank can return a payout days after accepting it: the account is closed, the destination is
invalid or frozen. The money comes back, so the platform owes the merchant again. Ledgerline posts
a reversal of the payout and releases its items, keeping the original payout as history; the next
payout pays them, normally after the destination is fixed. Cancelling before the file is sent works
the same way.

Terminology: a **return** is the receiving bank sending a payment back (for ACH, a return carries
a return reason code). An ACH **reversal** is something else: a correction the originator sends,
within a short window and only for a few permitted reasons. The two are never interchangeable.
Ledgerline's `PAYOUT_REVERSAL` is a ledger term: the reversing journal entry that undoes a `PAYOUT`
posting, used both for a bank return and for a cancellation before submission. It does not model
an ACH reversal. The return reasons are a small synthetic set (`ACCOUNT_CLOSED`,
`INVALID_DESTINATION`, `DESTINATION_FROZEN`, `OTHER`), not ACH return codes, and there is no
banking-day return window; ACH returns, reversals and reinitiation are planned (see
[KNOWN_LIMITATIONS.md](KNOWN_LIMITATIONS.md#what-ledgerline-does-not-claim)).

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

## Accounting periods

- A period is a half-open interval `[starts_at, ends_at)` of one ledger, in UTC: an instant
  exactly at `starts_at` belongs to the period, one exactly at `ends_at` belongs to the next.
  Periods of one ledger never overlap; gaps are allowed, and a posting into a gap is rejected
  (`PERIOD_NOT_FOUND`). Ledger reporting time zones are out of scope.
- Creating a ledger opens the current and the next UTC calendar month; further periods are opened
  explicitly. A period cannot be opened before a period that is already closed.
- Every new transaction, posted or pending, must be effective inside an open period and not more
  than a small tolerance (default 5 minutes) in the future.
- A period closes only after it has ended and only when no earlier period of the ledger is still
  open. Closing records, for every account, the cumulative posted debits and credits of entries
  effective before `ends_at`, and from then on no transaction can be effective inside it. A closed
  period is never reopened; corrections go into the open period.
- Discarding pending entries (capture, release or expiry of a hold whose authorization is
  effective in a closed period) is allowed: it changes no posted amount, so closed-period
  reporting, which uses posted sums only, is unaffected. The capture transaction itself is
  effective at capture time, in the open period.

## Reconciliation and breaks

Reconciliation compares what the ledger expects to have happened with what an external party
reports. A **break** is any item that does not match. The general break types are:

| Break type | Meaning | Typical cause |
|---|---|---|
| Missing in ledger | An external line has no ledger counterpart. | Event never received, or ingestion failed. |
| Missing in statement | A ledger expectation has no external counterpart. | Processor has not paid it yet, or dropped it. |
| Duplicate | The same item appears more than once on one side. | Duplicate event delivery, or a duplicated file line. |
| Amount mismatch | Items match by reference but amounts differ. | Fee not modelled, partial capture, data error. |
| Timing | Item appears in a different settlement window than expected. | Cutoff differences between systems. |
| Currency mismatch | Items match by reference but currencies differ. | Conversion applied externally, or data error. |

Ledgerline's concrete classes per file kind are listed in
[RECONCILIATION.md](api/RECONCILIATION.md). Every expected item and every external line ends up
either matched or in exactly one break (INV-11).

### Three-way reconciliation

A card payment's money passes three parties, and each pair is reconciled separately:

1. **Ledger against processor.** The processor's settlement report lists what it settled per
   item, with fees. It is matched against Ledgerline's settlement batch items by the processor
   key, which proves the processor agrees on which captures and refunds were settled, on which
   date, and at what fee.
2. **Processor against bank.** The processor pays the batch net in one deposit. The bank statement
   shows whether that amount arrived, which is the only evidence that the processor's obligation
   became cash.
3. **Ledger against bank for money paid out.** Payouts sent to merchants show up as bank debits
   and in the bank's payout status file; both confirm that money recorded as in transit left the
   account.

Each leg can be right while another is wrong: a processor can report every item correctly and
still deposit short. Matching all three closes the chain from capture to cash.

### Timing differences and real breaks

Many differences resolve themselves. An item captured just before a cutoff may be settled by the
processor a day later than the ledger expected; a deposit may land the business day after the
statement the ledger expected it on. Treating these as errors would flood the break register, so
Ledgerline separates them: an item reported on another date is a `TIMING` break that resolves
automatically when the other date's report matches it, and an expected item or deposit becomes
missing only after a grace period (one business day by default). A real break is one that
persists past that grace or that no later evidence can explain: a wrong amount, an item the
processor never saw, a deposit that never arrives.

### Why cash moves only on bank evidence

Bank cash in the ledger should equal what the bank says the account holds. Ledgerline therefore
posts bank cash only for a statement line that matches something it expected: a settlement
deposit of exactly the batch net, a debit of exactly a paid payout, or a fee line that a
configured rule recognizes. A line that matches nothing, or matches with a different amount,
opens a break and posts nothing. The cash check after each statement then compares the bank cash
balance (plus the opening balance and the open line breaks) with the statement's closing balance,
so a difference cannot hide inside an automatic posting.

### Write-off controls

Some breaks are real and final: a bank charge without a rule, a deposit short by an amount the
processor will not pay. Closing them requires an explicit correcting entry: an `ADJUSTMENT` that
moves bank cash, with a reason, linked to the break when it is resolved as `WRITTEN_OFF`. The
database rejects a write-off that names anything other than a posted adjustment moving bank cash
in the break's currency.

### Four-eyes control

A write-off, an adjustment of cash or of what is owed to merchants, and a manual match that books
cash are the actions best placed to hide a loss or a theft, because they change balances without
outside evidence. The usual control is four-eyes (maker-checker): one person proposes, a different
person approves, and the effect happens only on approval. Ledgerline enforces it in the database:
an approval request cannot be decided by the key that made it, the effect is executed in the
approval's own transaction, and a protected adjustment, a written-off break or a manually matched
line without an executed approval is rejected at commit. The control is only as strong as the
separation of credentials: Ledgerline's principals are API keys, so two keys held by one person
satisfy it formally while defeating its purpose. Binding approvals to people is future work.

### Matching when references degrade

Banks pass on the counterparty's reference, and references get lost on the way: cut to a field
length, mistyped when keyed by hand, dropped, or one reference left for two deposits the bank
booked together. When the reference no longer names a subject, the remaining evidence is the
amount, the date and whatever the reference still reveals (for example the processor of a
settlement deposit).

Matching on that evidence is safe only when it is unambiguous both ways. A line with exactly one
candidate is not enough: if that candidate is also the only candidate of another line, matching
either line may be wrong. Ledgerline therefore matches automatically only under mutual uniqueness:
the line has exactly one candidate, and the candidate has exactly one candidate line. Payment
platforms see many equal amounts (fixed prices, subscriptions, round payouts), so equal amounts
alone must never decide. Everything else goes to a queue with its candidates stored, where a
person decides; the cost is more manual work, the benefit is that cash is never booked against the
wrong subject automatically. A merged deposit is found by searching small combinations of
subjects whose amounts sum exactly to the line; such a combination is evidence for a person, never
an automatic match.

## External file roles

- **Processor settlement report (synthetic, pipe-delimited)**: lists the items the processor
  settled on a date, with gross amounts, fees and the net. It is reconciled against the ledger's
  settlement batch items.
- **Bank statement**: the bank's end-of-day account statement, with opening and closing balances
  and booked lines carrying a counterparty reference, either in a synthetic CSV format or as a
  subset of ISO 20022 camt.053.001.08 (bank-to-customer statement): balances `OPBD` and `CLBD`,
  booked entries (`Ntry`) with amount, credit or debit indicator, value date, the bank's reference
  (`AcctSvcrRef`) and the counterparty's reference (`EndToEndId` or unstructured remittance
  information). Pending and information-only entries are not booked. The statement confirms that
  the net settlement actually reached the bank account and that payouts left it.
- **Payout instruction file (synthetic)**: what the platform asks its bank to pay merchants, one
  line per payout with a destination token, never account numbers ([PAYOUTS.md](api/PAYOUTS.md)).
  The bank answers with a status file of paid and returned payouts, which Ledgerline applies to
  the payouts; an amount or state that does not fit is a break, never an applied transition.

Reconciling all three closes the chain: ledger expectation, processor settlement, bank receipt,
and for money paid out, payout instruction, bank status, bank debit.

## Sources

No external references have been cited yet. Sources will be added here as specific claims are
checked, with a note of which section each one supports. Candidates to consult:

- ISO 20022 message definitions for camt.053 (BankToCustomerStatement).
- Card network and processor documentation on authorization, capture, clearing and settlement.
- Accounting references on double-entry bookkeeping and normal balances.
