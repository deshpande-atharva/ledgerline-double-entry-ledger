package com.ledgerline.payments.application;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

/** Schedules {@link PaymentJobs} when {@code ledgerline.payments.jobs.enabled}. */
@Configuration(proxyBeanMethods = false)
@EnableScheduling
@ConditionalOnBooleanProperty("ledgerline.payments.jobs.enabled")
class PaymentScheduling {

  private static final Logger log = LoggerFactory.getLogger(PaymentScheduling.class);

  private final PaymentJobs jobs;

  PaymentScheduling(PaymentJobs jobs) {
    this.jobs = jobs;
  }

  @Scheduled(
      initialDelayString = "${ledgerline.payments.jobs.initial-delay:PT20S}",
      fixedDelayString = "${ledgerline.payments.jobs.interval:PT10S}")
  void run() {
    try {
      jobs.recoverInterrupted();
      jobs.resolveDue();
      jobs.retryCallbacks();
      jobs.captureLeftAuthorized();
      jobs.expireAuthorizations();
    } catch (RuntimeException e) {
      log.error("Payment jobs did not complete; the next run retries", e);
    }
  }
}
