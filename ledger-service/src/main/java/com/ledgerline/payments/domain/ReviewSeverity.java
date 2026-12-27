package com.ledgerline.payments.domain;

/**
 * How urgently a review item needs a person. Review items flag conditions the system cannot settle
 * by itself; they are never invariant violations, which stay reserved for rules the system
 * guarantees.
 *
 * <ul>
 *   <li>{@code CRITICAL}: a processor contradicts a recorded definite outcome, so money may have
 *       moved differently from what the ledger says; or a webhook delivery used up its attempts
 *       with its last attempt sent but never recorded, so whether the merchant received it is
 *       unknown; or a payout write passed the application's checks and was rejected at commit as
 *       inconsistent, and the incident is not yet resolved.
 *   <li>{@code HIGH}: a failed authorization's fence is unconfirmed past its threshold, a callback
 *       stayed unmatched past its retry window, or a payment is still in flight past the escalation
 *       threshold, or a captured or refunded card item is unassigned to a settlement batch past its
 *       settlement date by more than the overdue threshold, or a payout is SUBMITTED past its
 *       threshold without an outcome, or an enabled merchant's payable items wait past the payout
 *       date that should have paid them by more than the threshold, or a closed settlement batch
 *       has no matched bank deposit or a PAID payout no matched bank debit past its threshold, or a
 *       reconciliation break is open past its threshold, or a bank statement's closing balance
 *       differs from the ledger's bank cash; a processor may hold funds or know of an operation the
 *       ledger does not, recovery has not run for far longer than it should, settlement or payouts
 *       are not running, or cash is unexplained.
 *   <li>{@code MEDIUM}: a callback is still unprocessed past its threshold, or a payment is still
 *       in flight past the recovery threshold but not yet past the escalation threshold; automatic
 *       handling is late. Also bank cash moved by transactions other than bank reconciliation and
 *       adjustments, which the bank statement cannot confirm.
 * </ul>
 */
public enum ReviewSeverity {
  CRITICAL,
  HIGH,
  MEDIUM;

  public static final String CALLBACK_NEEDS_REVIEW = "callback_needs_review";
  public static final String FENCE_NOT_CONFIRMED = "fence_not_confirmed";
  public static final String PAYMENT_IN_FLIGHT_OVERDUE = "payment_in_flight_overdue";
  public static final String WEBHOOK_DELIVERY_UNRECORDED = "webhook_delivery_unrecorded";
  public static final String SETTLEMENT_ITEMS_OVERDUE = "settlement_items_overdue";
  public static final String PAYOUT_SUBMITTED_OVERDUE = "payout_submitted_overdue";
  public static final String PAYOUT_ITEMS_OVERDUE = "payout_items_overdue";
  public static final String PAYOUT_INTEGRITY_INCIDENT = "payout_integrity_incident";
  public static final String DEPOSIT_NOT_RECONCILED = "deposit_not_reconciled";
  public static final String PAYOUT_DEBIT_NOT_RECONCILED = "payout_debit_not_reconciled";
  public static final String RECONCILIATION_BREAK_OVERDUE = "reconciliation_break_overdue";
  public static final String CASH_BALANCE_DIFFERENCE = "cash_balance_difference";
  public static final String BANK_CASH_OTHER_MOVEMENTS = "bank_cash_other_movements";
  public static final String AMBIGUOUS_MATCH_OVERDUE = "ambiguous_match_overdue";
  public static final String APPROVAL_EXPIRING = "approval_expiring";

  /** Reason of an in-flight payment past the recovery threshold. */
  public static final String OVERDUE = "OVERDUE";

  /** Reason of an in-flight payment past the longer escalation threshold. */
  public static final String ESCALATED = "ESCALATED";

  /** The severity of a review item, from its check and, for callbacks, the callback status. */
  public static ReviewSeverity of(String check, String reason) {
    return switch (check) {
      case CALLBACK_NEEDS_REVIEW ->
          switch (reason == null ? "" : reason) {
            case "CONFLICT" -> CRITICAL;
            case "UNMATCHED" -> HIGH;
            default -> MEDIUM;
          };
      case FENCE_NOT_CONFIRMED -> HIGH;
      case WEBHOOK_DELIVERY_UNRECORDED, PAYOUT_INTEGRITY_INCIDENT -> CRITICAL;
      case SETTLEMENT_ITEMS_OVERDUE, PAYOUT_SUBMITTED_OVERDUE, PAYOUT_ITEMS_OVERDUE -> HIGH;
      case DEPOSIT_NOT_RECONCILED,
          PAYOUT_DEBIT_NOT_RECONCILED,
          RECONCILIATION_BREAK_OVERDUE,
          CASH_BALANCE_DIFFERENCE,
          AMBIGUOUS_MATCH_OVERDUE ->
          HIGH;
      case PAYMENT_IN_FLIGHT_OVERDUE -> ESCALATED.equals(reason) ? HIGH : MEDIUM;
      default -> MEDIUM;
    };
  }
}
