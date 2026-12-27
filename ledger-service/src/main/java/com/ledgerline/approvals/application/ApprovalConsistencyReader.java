package com.ledgerline.approvals.application;

import com.ledgerline.approvals.domain.ApprovalRequest;
import com.ledgerline.approvals.persistence.ApprovalRepository;
import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.application.ReviewItemSource;
import com.ledgerline.payments.domain.ReviewSeverity;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Approval checks for the verifier and the review-items gauge. Violation: a request decided by the
 * key that requested it. Review item (MEDIUM): a proposed request expiring within the warning
 * window.
 */
@Component
public class ApprovalConsistencyReader implements ReviewItemSource {

  private static final int REVIEW_LIMIT = 10_000;

  private final ApprovalRepository requests;
  private final Clock clock;
  private final Duration expiryWarning;

  ApprovalConsistencyReader(
      ApprovalRepository requests,
      Clock clock,
      @Value("${ledgerline.approvals.expiry-warning:PT12H}") Duration expiryWarning) {
    if (expiryWarning.isNegative()) {
      throw new IllegalArgumentException(
          "ledgerline.approvals.expiry-warning must not be negative");
    }
    this.requests = requests;
    this.clock = clock;
    this.expiryWarning = expiryWarning;
  }

  @Override
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Map<ReviewSeverity, Long> reviewItemCounts() {
    return Map.of(ReviewSeverity.MEDIUM, (long) expiring(null, REVIEW_LIMIT).size());
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> selfDecidedIssues(LedgerId ledgerId, int limit) {
    return requests.selfDecided(ledgerId.value(), limit).stream()
        .map(id ->
            new ConsistencyIssue(
                "DECIDED_BY_REQUESTER", Map.of("approvalRequestId", id.toString())))
        .toList();
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ApprovalRequest> expiringRequests(LedgerId ledgerId, int limit) {
    return expiring(ledgerId.value(), limit);
  }

  private List<ApprovalRequest> expiring(java.util.UUID ledgerId, int limit) {
    Instant now = clock.instant();
    return requests.expiringBefore(ledgerId, now, now.plus(expiryWarning), limit);
  }
}
