package com.ledgerline.payments.adapter;

import static com.github.tomakehurst.wiremock.client.WireMock.aResponse;
import static com.github.tomakehurst.wiremock.client.WireMock.equalTo;
import static com.github.tomakehurst.wiremock.client.WireMock.equalToJson;
import static com.github.tomakehurst.wiremock.client.WireMock.get;
import static com.github.tomakehurst.wiremock.client.WireMock.post;
import static com.github.tomakehurst.wiremock.client.WireMock.postRequestedFor;
import static com.github.tomakehurst.wiremock.client.WireMock.urlEqualTo;
import static com.github.tomakehurst.wiremock.core.WireMockConfiguration.options;
import static org.assertj.core.api.Assertions.assertThat;

import com.github.tomakehurst.wiremock.WireMockServer;
import com.github.tomakehurst.wiremock.client.ResponseDefinitionBuilder;
import com.github.tomakehurst.wiremock.http.Fault;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.PaymentSettings;
import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorId;
import com.ledgerline.payments.domain.ProcessorResult;
import com.ledgerline.shared.money.CurrencyCode;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import java.io.IOException;
import java.net.ServerSocket;
import java.time.Duration;
import java.time.Instant;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import tools.jackson.databind.json.JsonMapper;

/**
 * Contract of the processor adapter: every class of processor answer, and every way a request can
 * fail, maps to the outcome class that decides whether the processor may have acted.
 */
class HttpProcessorClientContractTest {

  private static final String KEY = "pay_1_authorize_1";

  private WireMockServer server;
  private HttpProcessorClient client;
  private Processor processor;

  @BeforeEach
  void start() {
    server = new WireMockServer(options().dynamicPort());
    server.start();
    client = client(4);
    processor = processor("http://localhost:" + server.port());
  }

  @AfterEach
  void stop() {
    server.stop();
  }

  @Test
  void authorizationAnswerWithAReferenceSucceeds() {
    server.stubFor(
        post("/authorizations")
            .withHeader("Idempotency-Key", equalTo(KEY))
            .withRequestBody(
                equalToJson(
                    "{\"amountMinor\":1234,\"currency\":\"USD\",\"cardToken\":\"tok_visa_ok\"}"))
            .willReturn(json(201, "{\"status\":\"AUTHORIZED\",\"reference\":\"auth_9\"}")));

    ProcessorResult result = authorize();

    assertThat(result.outcome()).isEqualTo(AttemptOutcome.SUCCEEDED);
    assertThat(result.reference()).contains("auth_9");
    assertThat(result.httpStatus()).contains(201);
  }

  @Test
  void declineIsDefinite() {
    stubAuthorize(json(200, "{\"status\":\"DECLINED\",\"declineCode\":\"insufficient_funds\"}"));

    ProcessorResult result = authorize();

    assertThat(result.outcome()).isEqualTo(AttemptOutcome.DECLINED);
    assertThat(result.declineCode()).contains("insufficient_funds");
  }

  @Test
  void captureAndCancelAnswersSucceed() {
    server.stubFor(
        post("/captures")
            .withRequestBody(
                equalToJson("{\"authorizationReference\":\"auth_9\",\"amountMinor\":500}"))
            .willReturn(json(201, "{\"status\":\"CAPTURED\",\"reference\":\"cap_1\"}")));
    server.stubFor(
        post("/cancels")
            .withRequestBody(equalToJson("{\"authorizationReference\":\"auth_9\"}"))
            .willReturn(json(201, "{\"status\":\"CANCELED\"}")));

    assertThat(client.capture(processor, "k1", "auth_9", 500).outcome())
        .isEqualTo(AttemptOutcome.SUCCEEDED);
    assertThat(client.cancel(processor, "k2", "auth_9").outcome())
        .isEqualTo(AttemptOutcome.SUCCEEDED);
  }

  @Test
  void onlyAnAuthorizationCanBeDeclined() {
    server.stubFor(post("/captures").willReturn(json(200, "{\"status\":\"DECLINED\"}")));

    assertUnknown(client.capture(processor, "k1", "auth_9", 500), "MALFORMED_RESPONSE");
  }

  @Test
  void successWithoutAnAuthorizationReferenceIsUnknown() {
    stubAuthorize(json(201, "{\"status\":\"AUTHORIZED\"}"));

    assertUnknown(authorize(), "MALFORMED_RESPONSE");
  }

  @Test
  void successThatIsNotJsonIsUnknown() {
    stubAuthorize(aResponse().withStatus(200).withBody("<html>ok</html>"));

    assertUnknown(authorize(), "MALFORMED_RESPONSE");
  }

  @ParameterizedTest
  @ValueSource(ints = {400, 401, 402, 404, 409, 422})
  void clientErrorsAreDefiniteRejections(int status) {
    stubAuthorize(json(status, "{\"error\":\"rejected\"}"));

    ProcessorResult result = authorize();

    assertThat(result.outcome()).isEqualTo(AttemptOutcome.FAILED_DEFINITE);
    assertThat(result.errorClass()).contains("HTTP_" + status);
  }

  @ParameterizedTest
  @ValueSource(ints = {408, 500, 502, 503, 504, 302})
  void serverErrorsTimeoutsAndOtherStatusesAreUnknown(int status) {
    stubAuthorize(json(status, "{}"));

    assertUnknown(authorize(), "HTTP_" + status);
  }

  @Test
  void readTimeoutIsUnknown() {
    stubAuthorize(
        json(201, "{\"status\":\"AUTHORIZED\",\"reference\":\"a\"}").withFixedDelay(4_000));

    assertUnknown(authorize(), "READ_TIMEOUT");
  }

  @Test
  void connectionResetAfterSendingIsUnknown() {
    stubAuthorize(aResponse().withFault(Fault.CONNECTION_RESET_BY_PEER));

    assertUnknown(authorize(), "CONNECTION_LOST");
  }

  @Test
  void connectionClosedWithoutAnAnswerIsUnknown() {
    stubAuthorize(aResponse().withFault(Fault.EMPTY_RESPONSE));

    assertUnknown(authorize(), "CONNECTION_LOST");
  }

  @Test
  void garbledAnswerIsUnknown() {
    stubAuthorize(aResponse().withFault(Fault.RANDOM_DATA_THEN_CLOSE));

    assertThat(authorize().outcome()).isEqualTo(AttemptOutcome.UNKNOWN);
  }

  @Test
  void refusedConnectionWasNeverSent() throws IOException {
    int closedPort;
    try (ServerSocket socket = new ServerSocket(0)) {
      closedPort = socket.getLocalPort();
    }
    Processor unreachable = processor("http://localhost:" + closedPort);

    ProcessorResult result =
        client.authorize(unreachable, KEY, 1_234, CurrencyCode.of("USD"), "tok_visa_ok");

    assertThat(result.outcome()).isEqualTo(AttemptOutcome.FAILED_NOT_SENT);
    assertThat(result.errorClass()).contains("CONNECT_FAILED");
  }

  @Test
  void openCircuitSendsNothing() {
    stubAuthorize(json(503, "{}"));
    for (int i = 0; i < 4; i++) {
      assertThat(authorize().outcome()).isEqualTo(AttemptOutcome.UNKNOWN);
    }
    assertThat(client.accepting(processor)).isFalse();

    ProcessorResult result = authorize();

    assertThat(result.outcome()).isEqualTo(AttemptOutcome.FAILED_NOT_SENT);
    assertThat(result.errorClass()).contains("CIRCUIT_OPEN");
    server.verify(4, postRequestedFor(urlEqualTo("/authorizations")));
  }

  @Test
  void definiteAnswersKeepTheCircuitClosed() {
    stubAuthorize(json(422, "{}"));
    for (int i = 0; i < 8; i++) {
      assertThat(authorize().outcome()).isEqualTo(AttemptOutcome.FAILED_DEFINITE);
    }

    assertThat(client.accepting(processor)).isTrue();
  }

  @Test
  void inquiryReturnsTheRecordedResultClassifiedAsTheOriginal() {
    stubInquiry(
        json(
            200,
            "{\"idempotencyKey\":\""
                + KEY
                + "\",\"operation\":\"AUTHORIZE\",\"httpStatus\":201,"
                + "\"response\":{\"status\":\"AUTHORIZED\",\"reference\":\"auth_9\"}}"));

    ProcessorResult result = client.inquire(processor, KEY, PaymentOperation.AUTHORIZE);

    assertThat(result.outcome()).isEqualTo(AttemptOutcome.SUCCEEDED);
    assertThat(result.reference()).contains("auth_9");
  }

  @Test
  void inquiryFindingARecordedServerErrorIsInconclusive() {
    stubInquiry(
        json(
            200,
            "{\"idempotencyKey\":\""
                + KEY
                + "\",\"operation\":\"AUTHORIZE\",\"httpStatus\":500,"
                + "\"response\":{\"error\":\"internal\"}}"));

    assertUnknown(
        client.inquire(processor, KEY, PaymentOperation.AUTHORIZE), "INQUIRY_RECORDED_UNKNOWN");
  }

  @Test
  void inquiryWithNoRecordIsNotFound() {
    stubInquiry(json(404, "{\"error\":\"operation_not_found\"}"));

    assertThat(client.inquire(processor, KEY, PaymentOperation.AUTHORIZE).outcome())
        .isEqualTo(AttemptOutcome.NOT_FOUND);
  }

  @Test
  void anyOther404IsInconclusive() {
    stubInquiry(json(404, "{\"error\":\"no_such_route\"}"));

    assertUnknown(client.inquire(processor, KEY, PaymentOperation.AUTHORIZE), "INQUIRY_HTTP_404");
  }

  @Test
  void inquiryAboutAnotherOperationIsInconclusive() {
    stubInquiry(
        json(
            200,
            "{\"idempotencyKey\":\""
                + KEY
                + "\",\"operation\":\"CAPTURE\",\"httpStatus\":201,"
                + "\"response\":{\"status\":\"CAPTURED\"}}"));

    assertUnknown(client.inquire(processor, KEY, PaymentOperation.AUTHORIZE), "INQUIRY_MALFORMED");
  }

  @Test
  void inquiryKeyIsUrlEncoded() {
    server.stubFor(
        get(urlEqualTo("/operations/a%2Fb%3Fc"))
            .willReturn(json(404, "{\"error\":\"operation_not_found\"}")));

    assertThat(client.inquire(processor, "a/b?c", PaymentOperation.CAPTURE).outcome())
        .isEqualTo(AttemptOutcome.NOT_FOUND);
  }

  private ProcessorResult authorize() {
    return client.authorize(processor, KEY, 1_234, CurrencyCode.of("USD"), "tok_visa_ok");
  }

  private void stubAuthorize(ResponseDefinitionBuilder response) {
    server.stubFor(post("/authorizations").willReturn(response));
  }

  private void stubInquiry(ResponseDefinitionBuilder response) {
    server.stubFor(get(urlEqualTo("/operations/" + KEY)).willReturn(response));
  }

  private static ResponseDefinitionBuilder json(int status, String body) {
    return aResponse()
        .withStatus(status)
        .withHeader("Content-Type", "application/json")
        .withBody(body);
  }

  private static void assertUnknown(ProcessorResult result, String errorClass) {
    assertThat(result.outcome()).isEqualTo(AttemptOutcome.UNKNOWN);
    assertThat(result.errorClass()).contains(errorClass);
  }

  private static HttpProcessorClient client(int minimumCalls) {
    PaymentSettings settings =
        new PaymentSettings(
            Duration.ofMillis(500),
            Duration.ofSeconds(2),
            Duration.ofMillis(500),
            Duration.ofSeconds(2),
            Duration.ofMillis(100),
            Duration.ofSeconds(1),
            Duration.ofSeconds(5),
            Duration.ofSeconds(5),
            Duration.ofDays(7),
            Duration.ofDays(7));
    return new HttpProcessorClient(
        settings,
        JsonMapper.builder().build(),
        new SimpleMeterRegistry(),
        new BreakerSettings(50, minimumCalls, minimumCalls, Duration.ofSeconds(60), 1),
        new BreakerSettings(50, minimumCalls, minimumCalls, Duration.ofSeconds(60), 1));
  }

  private static Processor processor(String baseUrl) {
    return new Processor(
        ProcessorId.of(UUID.randomUUID()),
        LedgerId.of(UUID.randomUUID()),
        "SIM",
        UUID.randomUUID(),
        baseUrl,
        CurrencyCode.of("USD"),
        AccountId.of(UUID.randomUUID()),
        0,
        true,
        PrincipalId.of(new UUID(0, 0)),
        Instant.now());
  }
}
