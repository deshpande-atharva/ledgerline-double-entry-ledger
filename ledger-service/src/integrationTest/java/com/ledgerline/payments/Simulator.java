package com.ledgerline.payments;

import io.ledgerline.simulator.CallbackSender;
import io.ledgerline.simulator.ProcessorEngine;
import io.ledgerline.simulator.ProcessorSimulatorApplication;
import io.ledgerline.simulator.SimulatorHttpServer;
import org.springframework.context.ConfigurableApplicationContext;

/** A processor simulator running inside the test JVM on free ports. */
public final class Simulator {

  private final ConfigurableApplicationContext context;
  private final ProcessorEngine engine;
  private final SimulatorHttpServer server;

  private Simulator(ConfigurableApplicationContext context) {
    this.context = context;
    this.engine = context.getBean(ProcessorEngine.class);
    this.server = context.getBean(SimulatorHttpServer.class);
  }

  /**
   * Starts an instance whose TIMEOUT_AFTER answers arrive well after the client's read timeout and
   * whose LATE_ARRIVAL requests are processed after the settle window has passed.
   */
  public static Simulator start(long seed) {
    return new Simulator(
        ProcessorSimulatorApplication.startEmbedded(
            "--simulator.port=0",
            "--simulator.admin-port=0",
            "--simulator.seed=" + seed,
            "--simulator.scenario-selection=true",
            "--simulator.timeout-after-delay=3s",
            "--simulator.late-arrival-delay=5s"));
  }

  public String url() {
    return "http://localhost:" + server.apiPort();
  }

  public ProcessorEngine engine() {
    return engine;
  }

  public CallbackSender callbacks() {
    return context.getBean(CallbackSender.class);
  }

  public void refuseConnections(boolean refuse) {
    server.refuseConnections(refuse);
  }

  public void reset() {
    server.refuseConnections(false);
    engine.reset();
  }

  public void close() {
    context.close();
  }
}
