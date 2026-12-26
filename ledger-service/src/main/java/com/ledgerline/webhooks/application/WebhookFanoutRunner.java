package com.ledgerline.webhooks.application;

import com.ledgerline.consumer.ConsumerContainers;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.outbox.TopicProvisioner;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.SmartLifecycle;
import org.springframework.kafka.listener.ConcurrentMessageListenerContainer;
import org.springframework.stereotype.Component;

/** Runs the webhook fan-out consumer on the payments topic, in its own consumer group. */
@Component
@ConditionalOnProperty(name = "ledgerline.events.consumers.enabled", havingValue = "true")
class WebhookFanoutRunner implements SmartLifecycle {

  private static final Logger log = LoggerFactory.getLogger(WebhookFanoutRunner.class);

  private final ConsumerContainers containers;
  private final TopicProvisioner topics;
  private final WebhookFanout fanout;
  private final int concurrency;
  private ConcurrentMessageListenerContainer<byte[], byte[]> container;

  WebhookFanoutRunner(
      ConsumerContainers containers,
      TopicProvisioner topics,
      WebhookFanout fanout,
      @Value("${ledgerline.events.consumers.concurrency:1}") int concurrency) {
    this.containers = containers;
    this.topics = topics;
    this.fanout = fanout;
    this.concurrency = concurrency;
  }

  @Override
  public synchronized void start() {
    try {
      topics.ensureTopics();
    } catch (RuntimeException e) {
      log.warn("Could not provision topics before starting the webhook fan-out: {}", e.toString());
    }
    container =
        containers.create(
            fanout,
            WebhookFanout.GROUP_ID,
            List.of(EventTopics.PAYMENTS, EventTopics.PAYOUTS),
            concurrency);
    container.start();
  }

  @Override
  public synchronized void stop() {
    if (container != null) {
      container.stop();
      container = null;
    }
  }

  @Override
  public synchronized boolean isRunning() {
    return container != null;
  }
}
