package com.ledgerline.webhooks;

import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Primary;

/** Test doubles of the webhook module, present in every API test context. */
@TestConfiguration(proxyBeanMethods = false)
public class WebhookTestBeans {

  @Bean
  @Primary
  public ScriptedHostResolver scriptedHostResolver() {
    return new ScriptedHostResolver();
  }

  @Bean
  public RecordingDispatchObserver recordingDispatchObserver() {
    return new RecordingDispatchObserver();
  }
}
