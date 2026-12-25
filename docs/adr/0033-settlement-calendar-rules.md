# ADR-0033: Settlement calendar rules

- Status: Accepted
- Date: 2026-12-25

## Context

A processor settles each day's activity a fixed number of business days later (T+N). What counts
as "a day's activity" depends on a cutoff time in the processor's time zone, and "business day"
depends on weekends and the holidays of the market the processor settles in. These rules decide
which batch an item belongs to, so they must be deterministic, testable without a database and
identical wherever they are evaluated (the job reader's bound and the per-item check).

## Decision

- **Reference data.** `business_calendars` (code, IANA time zone) and `calendar_holidays`
  (calendar, date, name). `settlement_terms` per processor integration and currency: calendar,
  cutoff local time, lag in business days (0 to 30). Saturdays and Sundays are never business
  days; there is no per-calendar weekend.
- **Trade day.** In the calendar's zone, an item recorded on a business day strictly before that
  day's cutoff trades that day. An item recorded at or after the cutoff, or on a weekend or
  holiday, trades on the next business day.
- **Settlement date.** `settlementDate(t) = addBusinessDays(tradeDay(t), lag)`.
- **Cutoff instant.** The local date and cutoff time resolved in the zone with
  `ZonedDateTime.of`: a cutoff inside a daylight-saving gap moves forward by the gap's length; in
  an overlap the earlier instant counts.
- **Job bound.** `settledBefore(D)` is the cutoff of `subtractBusinessDays(D', lag)`, where D' is D
  if D is a business day and otherwise the previous business day. For every instant t,
  `settlementDate(t) <= D` exactly when `t < settledBefore(D)`. The reader selects items recorded
  before that instant; the pricer recomputes each item's own settlement date, and an item whose
  date is earlier than the batch's is marked late.
- **Recorded time.** An item's time is its ledger transaction's `effective_at` (the capture or
  refund posting), which is immutable.
- **Changes.** A calendar's code and zone cannot change once created (`LL140`). Holidays can be
  added and removed, and terms and fee schedules updated in their mutable columns. Closed batches
  and their items are immutable, and an item already assigned to an open batch stays there, so a
  change applies only to items not yet assigned. Operators change a calendar only for dates whose
  batches have not been assembled (see OPERATIONS.md).
- **Bounded search.** Business-day stepping searches at most 3,660 days, so a calendar whose days
  are all holidays fails with `INVALID_CALENDAR` instead of looping.
- **Pure functions.** `BusinessCalendar` and `SettlementDates` are plain Java with no Spring or
  JDBC. A jqwik property (2,000 tries in each of two properties, six zones including a
  half-hour offset (Asia/Kolkata) and a 30-minute DST shift (Australia/Lord_Howe)) compares them
  with a naive day-walking reference and checks the `settledBefore` equivalence.

## Worked examples (America/New_York, cutoff 17:00; holidays 2026-12-25, 2027-01-01, 2027-01-18)

| Recorded (UTC) | Local | Lag | Settlement date | Why |
|---|---|---|---|---|
| 2026-12-16 21:59:59.999999 | Wed 16:59:59 | 1 | Thu 12-17 | before cutoff: trades Wed |
| 2026-12-16 22:00:00 | Wed 17:00 | 1 | Fri 12-18 | at cutoff: trades Thu |
| 2026-12-18 23:00 | Fri 18:00 | 1 | Tue 12-22 | after Friday's cutoff: trades Mon |
| 2026-12-19 15:00 | Sat 10:00 | 0 | Mon 12-21 | weekend: trades Mon |
| 2027-01-15 23:30 | Fri 18:30 | 1 | Wed 01-20 | Mon 01-18 is a holiday: trades Tue |
| 2026-12-31 20:00 | Thu 15:00 | 1 | Mon 2027-01-04 | trades Thu; Fri 01-01 is a holiday |
| 2026-12-31 22:30 | Thu 17:30 | 1 | Tue 2027-01-05 | trades Mon 01-04 |

The unit tests `SettlementDatesTest` encode these and the DST cases.

## Consequences

- One function decides batch membership everywhere; the database does not recompute dates, it
  checks the item's source, amount and processor (the batch's date is the job's input).
- The simulator keeps its own copy of the rules (an external system with its own configuration),
  so a calendar mismatch between the two shows up as a timing difference in reconciliation rather
  than being hidden.

## Revisit when

- A market with a non-Saturday/Sunday weekend is added: store weekend days per calendar.
- A processor settles more than once a day: allow several cutoffs per terms row.
