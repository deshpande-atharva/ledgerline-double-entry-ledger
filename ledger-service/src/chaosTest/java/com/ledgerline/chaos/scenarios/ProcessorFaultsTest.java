package com.ledgerline.chaos.scenarios;

import com.ledgerline.chaos.env.Toxiproxy;
import java.time.Duration;
import java.util.Map;
import org.junit.jupiter.api.Test;

/**
 * Processor faults under load, on the primary simulator: outage, latency above the read timeout,
 * responses cut after the processor applied the request, black-holed responses, and a slow link
 * that delivers responses in small, delayed fragments.
 */
class ProcessorFaultsTest extends ChaosScenario {

  @Test
  void outage() {
    FaultRun run =
        runWithFault(
            501,
            6,
            Duration.ofSeconds(25),
            () -> toxiproxy.enabled(Toxiproxy.SIMULATOR_A, false),
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("5a-processor-outage", run));
  }

  @Test
  void latencyAboveReadTimeout() {
    FaultRun run =
        runWithFault(
            502,
            6,
            Duration.ofSeconds(25),
            () -> toxiproxy.latency(Toxiproxy.SIMULATOR_A, "downstream", 4_000, 0),
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("5b-processor-latency-above-timeout", run));
  }

  @Test
  void responseCutAfterProcessing() {
    FaultRun run =
        runWithFault(
            503,
            6,
            Duration.ofSeconds(25),
            () ->
                toxiproxy.add(
                    Toxiproxy.SIMULATOR_A, "cut", "limit_data", "downstream", Map.of("bytes", 1)),
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("5c-processor-reset-after-processing", run));
  }

  @Test
  void blackHoledResponses() {
    FaultRun run =
        runWithFault(
            504,
            6,
            Duration.ofSeconds(25),
            () ->
                toxiproxy.add(
                    Toxiproxy.SIMULATOR_A,
                    "blackhole",
                    "timeout",
                    "downstream",
                    Map.of("timeout", 0)),
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("5d-processor-black-holed-responses", run));
  }

  @Test
  void slowFragmentedLink() {
    FaultRun run =
        runWithFault(
            505,
            6,
            Duration.ofSeconds(25),
            () -> {
              toxiproxy.add(
                  Toxiproxy.SIMULATOR_A, "narrow", "bandwidth", "downstream", Map.of("rate", 1));
              toxiproxy.add(
                  Toxiproxy.SIMULATOR_A,
                  "fragments",
                  "slicer",
                  "downstream",
                  Map.of("average_size", 8, "size_variation", 4, "delay", 50_000));
            },
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("5e-processor-slow-fragmented-link", run));
  }
}
