package io.ledgerline.simulator;

import java.io.IOException;
import java.util.Map;
import org.springframework.boot.SpringApplication;
import org.springframework.boot.SpringBootConfiguration;
import org.springframework.boot.WebApplicationType;
import org.springframework.boot.context.logging.LoggingApplicationListener;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.ComponentScan;
import tools.jackson.databind.json.JsonMapper;

/**
 * A simulated card processor: an external system with in-memory state and configurable,
 * reproducible failures. It uses no auto-configuration, so it behaves the same whatever else is on
 * the classpath, and reads {@code processor-simulator.yaml} rather than {@code application.yaml}.
 */
@SpringBootConfiguration
@EnableConfigurationProperties(SimulatorProperties.class)
@ComponentScan
public class ProcessorSimulatorApplication {

  @Bean
  JsonMapper simulatorJsonMapper() {
    return JsonMapper.builder().build();
  }

  public static void main(String[] args) throws IOException {
    if ("webhook-receiver".equals(System.getenv("SIMULATOR_ROLE"))) {
      WebhookReceiver.main(args);
      return;
    }
    application(true).run(args);
  }

  /**
   * Starts an instance inside another application's JVM, for example a test. It leaves the host's
   * logging configuration and shutdown hooks alone; close the returned context to stop it.
   */
  public static ConfigurableApplicationContext startEmbedded(String... args) {
    return application(false).run(args);
  }

  private static SpringApplication application(boolean standalone) {
    SpringApplication app = new SpringApplication(ProcessorSimulatorApplication.class);
    app.setWebApplicationType(WebApplicationType.NONE);
    app.setDefaultProperties(Map.of("spring.config.name", "processor-simulator"));
    if (!standalone) {
      app.setRegisterShutdownHook(false);
      app.setBannerMode(org.springframework.boot.Banner.Mode.OFF);
      app.setListeners(
          app.getListeners().stream()
              .filter(listener -> !(listener instanceof LoggingApplicationListener))
              .toList());
    }
    return app;
  }
}
