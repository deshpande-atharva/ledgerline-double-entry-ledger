package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payments.PaymentsApiTest;
import com.ledgerline.webhooks.application.WebhookDispatcher;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.extension.ExtendWith;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.test.system.CapturedOutput;
import org.springframework.boot.test.system.OutputCaptureExtension;

/**
 * Neither webhook signing secrets nor the key that encrypts them reach the log output, with the
 * application, web, JDBC and HTTP client logging at TRACE.
 */
@SpringBootTest(
    webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT,
    properties = {
      "logging.level.com.ledgerline=TRACE",
      "logging.level.org.springframework.web=TRACE",
      "logging.level.org.springframework.jdbc=TRACE",
      "logging.level.org.apache.hc.client5=TRACE",
      "logging.level.org.apache.hc.core5=TRACE"
    })
@ExtendWith(OutputCaptureExtension.class)
class WebhookSecretLoggingIT extends PaymentsApiTest {

  @Autowired WebhookDispatcher dispatcher;

  @Test
  void signingSecretsAndEncryptionKeysAreNeverLogged(CapturedOutput output) {
    WebhookApi webhooks = new WebhookApi(this::call);
    PaymentFixture fixture = fixture(0, "0.00", null);
    List<String> secrets = new ArrayList<>();
    try (WebhookReceiver receiver = WebhookReceiver.start()) {
      WebhookApi.Endpoint endpoint =
          webhooks.register(
              admin, fixture.merchantId(), receiver.url("/logged"), "payment.captured");
      secrets.add(endpoint.secret());
      Response rotated = webhooks.rotate(admin, endpoint.id(), UUID.randomUUID().toString());
      assertThat(rotated.status()).as(rotated.text()).isEqualTo(201);
      secrets.add(rotated.json().path("secret").asString());
      assertThat(webhooks.test(admin, endpoint.id()).status()).isEqualTo(202);
      for (int i = 0; i < 20 && receiver.received("/logged").isEmpty(); i++) {
        dispatcher.dispatchBatch();
      }
      assertThat(receiver.received("/logged")).as("a signed webhook was sent").hasSize(1);
    }

    String logged = output.getAll();
    assertThat(logged).as("TRACE logging produced output").contains("TRACE");
    assertThat(logged).as("the HTTP client logged the request").contains("Ledgerline-Signature");
    for (String secret : secrets) {
      assertThat(logged).doesNotContain(secret).doesNotContain(secret.substring("whsec_".length()));
    }
    assertThat(logged).doesNotContain(WEBHOOK_KEY);
  }
}
