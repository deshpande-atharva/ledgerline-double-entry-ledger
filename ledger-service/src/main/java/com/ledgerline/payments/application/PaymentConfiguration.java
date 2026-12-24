package com.ledgerline.payments.application;

import java.time.Duration;
import java.util.Map;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.context.properties.bind.Bindable;
import org.springframework.boot.context.properties.bind.Binder;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.env.Environment;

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
      @Value("${ledgerline.payments.wallet-hold-expiry:7d}") Duration walletHoldExpiry,
      @Value("${ledgerline.payments.card-authorization-validity:7d}")
          Duration cardAuthorizationValidity) {
    return new PaymentSettings(
        connectTimeout,
        readTimeout,
        recoveryMargin,
        settleWindow,
        resolutionDelay,
        resolutionMaxDelay,
        resolutionLease,
        lockTimeout,
        walletHoldExpiry,
        cardAuthorizationValidity);
  }

  @Bean
  CallbackSettings callbackSettings(
      Environment environment,
      @Value("${ledgerline.payments.callbacks.allowed-skew:5m}") Duration allowedSkew,
      @Value("${ledgerline.payments.callbacks.retry-delay:30s}") Duration retryDelay,
      @Value("${ledgerline.payments.callbacks.unmatched-window:1h}") Duration unmatchedWindow) {
    Map<String, String> secrets =
        Binder.get(environment)
            .bind(
                "ledgerline.payments.callbacks.secrets", Bindable.mapOf(String.class, String.class))
            .orElse(Map.of());
    return new CallbackSettings(secrets, allowedSkew, retryDelay, unmatchedWindow);
  }
}
