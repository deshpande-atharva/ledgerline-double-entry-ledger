package com.ledgerline.payments.adapter;

import com.ledgerline.payments.application.PaymentSettings;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Duration;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import tools.jackson.databind.json.JsonMapper;

/**
 * The processor client and its two circuit breakers per processor: one guarding payment operations
 * (authorize, capture, cancel, refund, fence) and one guarding status inquiries, so a processor
 * failing its operations can still be asked about earlier ones.
 */
@Configuration(proxyBeanMethods = false)
class ProcessorClientConfiguration {

  @Bean
  HttpProcessorClient httpProcessorClient(
      PaymentSettings settings,
      JsonMapper json,
      MeterRegistry meterRegistry,
      @Value("${ledgerline.payments.circuit-breaker.failure-rate-threshold:50}")
          float failureRateThreshold,
      @Value("${ledgerline.payments.circuit-breaker.sliding-window-size:20}") int slidingWindow,
      @Value("${ledgerline.payments.circuit-breaker.minimum-calls:10}") int minimumCalls,
      @Value("${ledgerline.payments.circuit-breaker.wait-in-open:10s}") Duration waitInOpen,
      @Value("${ledgerline.payments.circuit-breaker.half-open-calls:2}") int halfOpenCalls,
      @Value("${ledgerline.payments.inquiry-circuit-breaker.failure-rate-threshold:50}")
          float inquiryFailureRateThreshold,
      @Value("${ledgerline.payments.inquiry-circuit-breaker.sliding-window-size:20}")
          int inquirySlidingWindow,
      @Value("${ledgerline.payments.inquiry-circuit-breaker.minimum-calls:10}")
          int inquiryMinimumCalls,
      @Value("${ledgerline.payments.inquiry-circuit-breaker.wait-in-open:30s}")
          Duration inquiryWaitInOpen,
      @Value("${ledgerline.payments.inquiry-circuit-breaker.half-open-calls:2}")
          int inquiryHalfOpenCalls) {
    return new HttpProcessorClient(
        settings,
        json,
        meterRegistry,
        new BreakerSettings(
            failureRateThreshold, slidingWindow, minimumCalls, waitInOpen, halfOpenCalls),
        new BreakerSettings(
            inquiryFailureRateThreshold,
            inquirySlidingWindow,
            inquiryMinimumCalls,
            inquiryWaitInOpen,
            inquiryHalfOpenCalls));
  }
}
