package com.ledgerline.payments.application;

import java.time.Duration;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration(proxyBeanMethods = false)
class PaymentConfiguration {

  @Bean
  PaymentSettings paymentSettings(
      @Value("${ledgerline.payments.processor.connect-timeout:1s}") Duration connectTimeout,
      @Value("${ledgerline.payments.processor.read-timeout:3s}") Duration readTimeout,
      @Value("${ledgerline.payments.recovery.margin:5s}") Duration recoveryMargin,
      @Value("${ledgerline.payments.resolver.settle-window:30s}") Duration settleWindow,
      @Value("${ledgerline.payments.resolver.retry-delay:10s}") Duration resolutionDelay,
      @Value("${ledgerline.payments.resolver.max-delay:5m}") Duration resolutionMaxDelay,
      @Value("${ledgerline.payments.resolver.lease:30s}") Duration resolutionLease,
      @Value("${ledgerline.payments.idempotency-lock-timeout:5s}") Duration lockTimeout,
      @Value("${ledgerline.payments.wallet-hold-expiry:7d}") Duration walletHoldExpiry) {
    return new PaymentSettings(
        connectTimeout,
        readTimeout,
        recoveryMargin,
        settleWindow,
        resolutionDelay,
        resolutionMaxDelay,
        resolutionLease,
        lockTimeout,
        walletHoldExpiry);
  }
}
