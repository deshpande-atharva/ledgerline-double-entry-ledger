package com.ledgerline.payments.application;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.OverduePayment;
import com.ledgerline.payments.domain.PaymentSnapshot;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.payments.persistence.PaymentConsistencyQueries;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Payment checks for the verifier. Every method joins the caller's transaction, so they read the
 * same snapshot as the verifier's ledger checks.
 */
@Service
public class PaymentConsistencyReader implements ReviewItemSource {

  private final PaymentConsistencyQueries queries;
  private final PaymentSettings settings;
  private final Clock clock;
  private final Duration callbackPendingWarning;
  private final Duration fenceWarning;
  private final Duration inFlightEscalation;

  PaymentConsistencyReader(
      PaymentConsistencyQueries queries,
      PaymentSettings settings,
      Clock clock,
      @Value("${ledgerline.payments.verification.callback-pending-warning:5m}")
          Duration callbackPendingWarning,
      @Value("${ledgerline.payments.verification.fence-warning:15m}") Duration fenceWarning,
      @Value("${ledgerline.payments.verification.in-flight-escalation:2h}")
          Duration inFlightEscalation) {
    if (inFlightEscalation.compareTo(settings.interruptedAfter()) <= 0) {
      throw new IllegalArgumentException(
          "ledgerline.payments.verification.in-flight-escalation must exceed the recovery"
              + " threshold of "
              + settings.interruptedAfter());
    }
    this.inFlightEscalation = inFlightEscalation;
    this.queries = queries;
    this.settings = settings;
    this.clock = clock;
    this.callbackPendingWarning = callbackPendingWarning;
    this.fenceWarning = fenceWarning;
  }

  /**
   * Status and amounts of every payment, or of one merchant's payments, for comparison with read
   * models built from events. Joins the caller's transaction.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<PaymentSnapshot> snapshots(Optional<MerchantId> merchantId) {
    return queries.snapshots(merchantId.map(MerchantId::value));
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> refundLimitIssues(LedgerId ledgerId, int limit) {
    return queries.refundLimitIssues(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> refundEffectIssues(LedgerId ledgerId, int limit) {
    return queries.refundEffectIssues(ledgerId, limit);
  }

  /**
   * Callbacks of the ledger's payments for review: contradicting a recorded outcome, or still
   * pending after the warning threshold.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> callbackReviewItems(LedgerId ledgerId, int limit) {
    return queries.callbackReviewItems(
        ledgerId, clock.instant().minus(callbackPendingWarning), limit);
  }

  /**
   * Callbacks of a processor integration that match no payment and need review, in a transaction of
   * their own: unmatched after their retry window, or pending after the warning threshold.
   */
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<ConsistencyIssue> integrationReviewItems(String integrationCode, int limit) {
    return queries.integrationReviewItems(
        integrationCode, clock.instant().minus(callbackPendingWarning), limit);
  }

  /** Open review items across the database by severity, in a transaction of their own. */
  @Override
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Map<ReviewSeverity, Long> reviewItemCounts() {
    Instant now = clock.instant();
    return queries.reviewItemCounts(
        now.minus(callbackPendingWarning),
        now.minus(fenceWarning),
        now.minus(settings.interruptedAfter()),
        now.minus(inFlightEscalation));
  }

  /** Failed card authorizations whose fence is still unconfirmed after the warning threshold. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> incompleteFences(LedgerId ledgerId, int limit) {
    return queries.incompleteFences(ledgerId, clock.instant().minus(fenceWarning), limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> cardCaptureIssues(LedgerId ledgerId, int limit) {
    return queries.cardCaptureIssues(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> unconfirmedEffectIssues(LedgerId ledgerId, int limit) {
    return queries.unconfirmedEffectIssues(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> walletIssues(LedgerId ledgerId, int limit) {
    return queries.walletIssues(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> processorAssignmentIssues(LedgerId ledgerId, int limit) {
    return queries.processorAssignmentIssues(ledgerId, limit);
  }

  /**
   * Payments in flight for longer than the recovery threshold: recovery should have run. Those in
   * flight for longer than the escalation threshold are marked escalated.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<OverduePayment> overdueInFlight(LedgerId ledgerId, int limit) {
    Instant now = clock.instant();
    return queries.overdueInFlight(
        ledgerId, now.minus(settings.interruptedAfter()), now.minus(inFlightEscalation), limit);
  }
}
