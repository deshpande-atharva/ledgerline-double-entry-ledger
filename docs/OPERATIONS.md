# Operations

How to watch Ledgerline and what to do when a signal fires. Metrics are scraped from
`/actuator/prometheus` (scope `ledger:admin`); the expressions below are PromQL. Thresholds are
starting points for a single deployment and should be tuned against observed traffic.

## Violations and review items

Ledgerline separates two kinds of findings:

- **Invariant violations** break a rule the system itself guarantees (double entry, balance
  materialization, refund limits, payment and ledger agreement; see
  [ENGINEERING_INVARIANTS](ENGINEERING_INVARIANTS.md)). Every violation is a defect or tampering
  and pages someone.
- **Review items** are conditions the system cannot settle by itself and that need a person, with
  a severity ([SYSTEM_ARCHITECTURE](SYSTEM_ARCHITECTURE.md#invariant-verifier)). They are reported
  as verifier warnings of a ledger, or per processor integration by
  `GET /v1/processor-integrations/{code}/review-items`, and counted by
  `ledger_review_items{severity}`.

## Alert conditions

| Alert | Condition | Severity | First response |
|---|---|---|---|
| Invariant violation | `max(ledger_invariant_violations) > 0` | Page | Open the ledger's latest verification run (`GET /v1/verification-runs/{id}`), stop manual changes to that ledger, and investigate the listed subjects. A balance drift can be checked with a `VERIFY` balance rebuild; `REPAIR` only after the cause is understood. |
| Contradicting callback | `delta(ledger_review_items{severity="CRITICAL"}[15m]) > 0`, or `ledger_review_items{severity="CRITICAL"} > 0` while the backlog is being worked | Page | A processor reports an outcome that contradicts a recorded definite one. Compare the callback (`processor_callbacks.raw_body`) with the payment's attempts and the processor's own records; the ledger was not changed by the callback. Correct a confirmed discrepancy with a reversal or adjustment. |
| Unconfirmed fence or unmatched callback | `ledger_review_items{severity="HIGH"} > 0` for 30 minutes | Ticket, same day | For a fence: the processor may still hold an authorization for a failed payment; ask the processor to void the authorization key. For an unmatched callback: find whether the processor key belongs to a payment of another integration or to a request Ledgerline never sent. |
| Late automatic handling | `ledger_review_items{severity="MEDIUM"} > 0` for 30 minutes | Ticket | Callbacks stay `PENDING` or payments stay in flight when the payment jobs are not running or keep failing: check `ledgerline.payments.jobs.enabled`, the application log for job errors, and processor reachability (`ledger_payments_processor_calls_seconds` by outcome). |
| Verifier not running | `sum(increase(ledger_verification_duration_seconds_count[30m])) == 0` | Ticket | The scheduled verification (`ledgerline.verification.schedule.*`) has stopped; check the scheduler log. |

CRITICAL items do not clear by themselves: a `CONFLICT` callback stays recorded, and there is no
review workflow yet, so alert on new ones (`delta`) once existing ones are known.
