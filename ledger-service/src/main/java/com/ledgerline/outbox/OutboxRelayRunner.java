package com.ledgerline.outbox;

import io.micrometer.core.instrument.MeterRegistry;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.context.SmartLifecycle;
import org.springframework.stereotype.Component;

/** Runs the outbox relay while the application runs, when publication is enabled. */
@Component
@ConditionalOnProperty(name = "ledgerline.events.relay.enabled", havingValue = "true")
class OutboxRelayRunner implements SmartLifecycle {

  private final OutboxRelay relay;

  OutboxRelayRunner(
      OutboxRepository outbox,
      EventSettings settings,
      TopicProvisioner topics,
      MeterRegistry registry,
      @Value("${spring.datasource.url}") String url,
      @Value("${spring.datasource.username}") String user,
      @Value("${spring.datasource.password}") String password) {
    this.relay =
        new OutboxRelay(
            outbox,
            new RelayLeadership(url, user, password),
            () -> new KafkaProducer<>(EventsConfiguration.producerProperties(settings)),
            topics::ensureTopics,
            settings,
            registry);
  }

  @Override
  public void start() {
    relay.start();
  }

  @Override
  public void stop() {
    relay.stop();
  }

  @Override
  public boolean isRunning() {
    return relay.isRunning();
  }

  OutboxRelay relay() {
    return relay;
  }
}
