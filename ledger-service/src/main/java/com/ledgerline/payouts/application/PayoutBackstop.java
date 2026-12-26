package com.ledgerline.payouts.application;

import com.ledgerline.ledger.application.DatabaseRejections;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.persistence.PayoutRepository;
import java.sql.SQLException;
import java.util.Optional;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

/**
 * Runs the payout checks the database defers to commit at the end of each payout write and turns
 * their rejections into payout errors. Reaching either means the application's own checks let a
 * violation through, so both are counted as backstop rejections.
 *
 * <ul>
 *   <li>LL155, a payout that would leave the merchant payable negative or without a balance:
 *       INSUFFICIENT_MERCHANT_BALANCE (409).
 *   <li>LL152, a payout inconsistent with its items, postings, file or events:
 *       PAYOUT_INTEGRITY_VIOLATION (500), logged at ERROR and recorded as an integrity incident,
 *       which is a CRITICAL review item until resolved.
 * </ul>
 *
 * Any other failure is rethrown unchanged.
 */
@Component
public class PayoutBackstop {

  static final String UNFUNDED = "LL155";
  static final String INCONSISTENT = "LL152";

  private static final Logger log = LoggerFactory.getLogger(PayoutBackstop.class);

  private final PayoutRepository payouts;
  private final PayoutIntegrityIncidents incidents;
  private final DatabaseRejections rejections;

  PayoutBackstop(
      PayoutRepository payouts, PayoutIntegrityIncidents incidents, DatabaseRejections rejections) {
    this.payouts = payouts;
    this.incidents = incidents;
    this.rejections = rejections;
  }

  /** The payout write being checked, recorded with an incident. */
  public enum Operation {
    ASSEMBLE,
    MARK_PAID,
    MARK_RETURNED,
    CANCEL,
    RECORD_FILE
  }

  /** Runs the deferred payout checks now, in the caller's transaction. */
  void checkNow(LedgerId ledgerId, UUID payoutId, Operation operation) {
    try {
      payouts.checkConstraints();
    } catch (RuntimeException e) {
      throw translate(ledgerId, payoutId, operation, e);
    }
  }

  RuntimeException translate(
      LedgerId ledgerId, UUID payoutId, Operation operation, RuntimeException e) {
    Optional<SQLException> sql = sqlException(e);
    String state = sql.map(SQLException::getSQLState).orElse("");
    if (UNFUNDED.equals(state)) {
      rejections.recordBackstop(
          "payouts_funded", state, PayoutErrorCode.INSUFFICIENT_MERCHANT_BALANCE.name());
      return new PayoutException(
          PayoutErrorCode.INSUFFICIENT_MERCHANT_BALANCE,
          "the payout would leave the merchant payable without enough balance");
    }
    if (INCONSISTENT.equals(state)) {
      rejections.recordBackstop(
          "payouts_consistent", state, PayoutErrorCode.PAYOUT_INTEGRITY_VIOLATION.name());
      UUID incident =
          incidents.record(ledgerId, payoutId, operation.name(), state, sql.get().getMessage());
      log.error(
          "Payout integrity violation rejected at commit: operation={} ledgerId={} payoutId={}"
              + " sqlState={} incidentId={}",
          operation,
          ledgerId.value(),
          payoutId,
          state,
          incident);
      return new PayoutException(
          PayoutErrorCode.PAYOUT_INTEGRITY_VIOLATION,
          "the payout write was rejected as inconsistent; incident " + incident + " was recorded");
    }
    return e;
  }

  private static Optional<SQLException> sqlException(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof SQLException s && s.getSQLState() != null) {
        return Optional.of(s);
      }
    }
    return Optional.empty();
  }
}
