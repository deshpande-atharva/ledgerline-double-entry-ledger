package io.ledgerline.simulator;

import static org.assertj.core.api.Assertions.assertThat;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

class WebhookReceiverTest {

  private final HttpClient http = HttpClient.newHttpClient();
  private WebhookReceiver receiver;

  @BeforeEach
  void start() throws Exception {
    receiver = new WebhookReceiver(0);
    receiver.start();
  }

  @AfterEach
  void stop() {
    receiver.stop();
  }

  private int deliver(String deliveryId, String eventId) throws Exception {
    return http.send(
            HttpRequest.newBuilder(URI.create("http://127.0.0.1:" + receiver.port() + "/hooks"))
                .header("Ledgerline-Delivery-Id", deliveryId)
                .header("Ledgerline-Event-Id", eventId)
                .POST(HttpRequest.BodyPublishers.ofString("{\"id\":\"" + eventId + "\"}"))
                .build(),
            HttpResponse.BodyHandlers.discarding())
        .statusCode();
  }

  @Test
  void countsEveryRequestByDeliveryAndEvent() throws Exception {
    assertThat(deliver("dlv_1", "evt_1")).isEqualTo(200);
    assertThat(deliver("dlv_1", "evt_1")).isEqualTo(200);
    assertThat(deliver("dlv_2", "evt_1")).isEqualTo(200);

    String received =
        http.send(
                HttpRequest.newBuilder(
                        URI.create("http://127.0.0.1:" + receiver.port() + "/received"))
                    .build(),
                HttpResponse.BodyHandlers.ofString())
            .body();

    assertThat(received)
        .isEqualTo(
            "{\"requests\":3,\"deliveries\":{\"dlv_1\":2,\"dlv_2\":1},\"events\":{\"evt_1\":3}}");
  }
}
