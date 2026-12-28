package com.ledgerline.chaos.scenarios;

import com.ledgerline.chaos.env.Toxiproxy;
import java.time.Duration;
import java.util.Map;
import org.junit.jupiter.api.Test;

/** Merchant receiver faults: a black-holed receiver and a slow one. */
class WebhookReceiverFaultsTest extends ChaosScenario {

  @Test
  void blackHoledReceiver() {
    FaultRun run =
        runWithFault(
            701,
            6,
            Duration.ofSeconds(30),
            () ->
                toxiproxy.add(
                    Toxiproxy.RECEIVER, "blackhole", "timeout", "downstream", Map.of("timeout", 0)),
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("7a-webhook-receiver-black-hole", run));
  }

  @Test
  void slowReceiver() {
    FaultRun run =
        runWithFault(
            702,
            6,
            Duration.ofSeconds(30),
            () -> toxiproxy.latency(Toxiproxy.RECEIVER, "downstream", 4_000, 500),
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("7b-webhook-receiver-slow", run));
  }
}
