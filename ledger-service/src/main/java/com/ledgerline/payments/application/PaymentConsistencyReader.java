package com.ledgerline.payments.application;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.OverduePayment;
import com.ledgerline.payments.persistence.PaymentConsistencyQueries;
import java.time.Clock;
import java.util.List;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Payment checks for the verifier. Every method joins the caller's transaction, so they read the
 * same snapshot as the verifier's ledger checks.
 */
@Service
public class PaymentConsistencyReader {

  private final PaymentConsistencyQueries queries;
  private final PaymentSettings settings;
  private final Clock clock;

  PaymentConsistencyReader(
      PaymentConsistencyQueries queries, PaymentSettings settings, Clock clock) {
    this.queries = queries;
    this.settings = settings;
    this.clock = clock;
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

  /** Payments in flight for longer than the recovery threshold: recovery should have run. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<OverduePayment> overdueInFlight(LedgerId ledgerId, int limit) {
    return queries.overdueInFlight(
        ledgerId, clock.instant().minus(settings.interruptedAfter()), limit);
  }
}
