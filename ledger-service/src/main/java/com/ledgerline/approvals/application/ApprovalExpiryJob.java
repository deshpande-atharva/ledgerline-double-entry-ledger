package com.ledgerline.approvals.application;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

/**
 * Expires proposed approval requests past their expiry, in bounded batches, when {@code
 * ledgerline.approvals.expiry.enabled}. Each batch skips requests being decided, so the job never
 * waits for, or races, an approval.
 */
@Configuration(proxyBeanMethods = false)
@EnableScheduling
@ConditionalOnBooleanProperty("ledgerline.approvals.expiry.enabled")
class ApprovalExpiryJob {

  private static final Logger log = LoggerFactory.getLogger(ApprovalExpiryJob.class);

  private final ApprovalService approvals;
  private final int batchSize;
  private final int maxBatches;

  ApprovalExpiryJob(
      ApprovalService approvals,
      @Value("${ledgerline.approvals.expiry.batch-size:100}") int batchSize,
      @Value("${ledgerline.approvals.expiry.max-batches-per-run:20}") int maxBatches) {
    if (batchSize < 1 || maxBatches < 1) {
      throw new IllegalArgumentException("batch-size and max-batches-per-run must be positive");
    }
    this.approvals = approvals;
    this.batchSize = batchSize;
    this.maxBatches = maxBatches;
  }

  @Scheduled(
      initialDelayString = "${ledgerline.approvals.expiry.initial-delay:PT30S}",
      fixedDelayString = "${ledgerline.approvals.expiry.interval:PT1M}")
  void expireDueRequests() {
    try {
      for (int batch = 0; batch < maxBatches; batch++) {
        if (approvals.expireDue(batchSize) < batchSize) {
          return;
        }
      }
    } catch (RuntimeException e) {
      log.error("Approval expiry did not complete; the next run retries", e);
    }
  }
}
