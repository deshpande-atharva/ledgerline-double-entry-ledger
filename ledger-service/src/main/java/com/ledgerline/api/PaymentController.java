package com.ledgerline.api;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.CreatePaymentCommand;
import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.application.PaymentOutcome;
import com.ledgerline.payments.application.PaymentRequest;
import com.ledgerline.payments.application.PaymentService;
import com.ledgerline.payments.application.PaymentView;
import com.ledgerline.payments.application.RefundOutcome;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.Refund;
import com.ledgerline.payments.domain.RefundId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.shared.money.Money;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.enums.ParameterIn;
import io.swagger.v3.oas.annotations.headers.Header;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
import java.net.URI;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ProblemDetail;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;
import tools.jackson.databind.JsonNode;

@RestController
@Tag(name = "Payments")
class PaymentController {

  private static final String KEY_DESCRIPTION =
      "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key";
  private static final String NO_PROCESSOR_AVAILABLE = "NO_PROCESSOR_AVAILABLE";

  private final PaymentService payments;
  private final PaymentAdminService admin;
  private final IdempotentEndpoint endpoint;
  private final MoneyFormat money;
  private final PaymentViews views;

  PaymentController(
      PaymentService payments,
      PaymentAdminService admin,
      IdempotentEndpoint endpoint,
      MoneyFormat money,
      PaymentViews views) {
    this.payments = payments;
    this.admin = admin;
    this.endpoint = endpoint;
    this.money = money;
    this.views = views;
  }

  @Operation(
      summary = "Create a payment",
      description =
          "Requires scope ledger:post and an Idempotency-Key. A CARD payment is routed to the"
              + " highest-priority enabled processor whose circuit is closed and authorized there;"
              + " a WALLET payment is authorized as a hold on the wallet. With AUTOMATIC capture"
              + " the payment is then captured in full. 201 when every step reached a definite"
              + " outcome, 202 when a processor outcome is unknown or still in flight, 503"
              + " NO_PROCESSOR_AVAILABLE when no processor could be tried (the payment is recorded"
              + " as FAILED). A replay never re-executes: it returns the payment's current state"
              + " with Idempotent-Replayed: true, after asking the processor about an unknown"
              + " outcome.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = KEY_DESCRIPTION,
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Payment created with a definite outcome",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the payment")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = PaymentResponse.class)))
  @ApiResponse(
      responseCode = "202",
      description = "Payment created; a processor outcome is unknown or in flight",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = PaymentResponse.class)))
  @PostMapping(
      path = "/v1/payments",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<Object> create(
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    CreatePaymentRequest request = endpoint.parse(body, CreatePaymentRequest.class);
    Merchant merchant =
        admin
            .merchant(MerchantId.of(request.merchantId()))
            .orElseThrow(() -> ApiException.notFound("merchant"));
    LedgerAccess.require(principal, merchant.ledgerId(), "merchant");
    Money amount = money.parse(request.amount());
    CreatePaymentCommand command =
        new CreatePaymentCommand(
            merchant.id(),
            amount,
            request.method(),
            request.cardToken(),
            request.walletAccountId() == null ? null : AccountId.of(request.walletAccountId()),
            request.captureMode(),
            request.description(),
            request.externalReference());
    PaymentOutcome outcome =
        payments.create(paymentRequest(principal, key, "/v1/payments", body), command);
    return respond(outcome, true);
  }

  @Operation(
      summary = "Capture a payment",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Captures up to the authorized"
              + " amount, once; the remainder is released. The merchant's fee is computed at"
              + " capture. A payment with an operation in flight is rejected with 409"
              + " PAYMENT_OPERATION_IN_PROGRESS, one with an unknown outcome with 409"
              + " PAYMENT_OUTCOME_UNKNOWN, one at or after authorizationExpiresAt with 409"
              + " PAYMENT_AUTHORIZATION_EXPIRED. 201 when the capture reached a definite outcome"
              + " (the body's status says which), 202 when it is unknown.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = KEY_DESCRIPTION,
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Capture reached a definite outcome",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = PaymentResponse.class)))
  @PostMapping(
      path = "/v1/payments/{paymentId}/capture",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<Object> capture(
      @PathVariable UUID paymentId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    Payment existing = lookup(principal, paymentId).payment();
    CapturePaymentRequest request = endpoint.parse(body, CapturePaymentRequest.class);
    Money amount = money.parse(request.amount());
    if (!amount.currency().equals(existing.currency())) {
      throw new PaymentException(
          PaymentErrorCode.PAYMENT_CURRENCY_MISMATCH,
          "payment " + paymentId + " is in " + existing.currency());
    }
    PaymentOutcome outcome =
        payments.capture(
            paymentRequest(principal, key, "/v1/payments/" + paymentId + "/capture", body),
            existing.id(),
            amount.amountMinor());
    return respond(outcome, false);
  }

  @Operation(
      summary = "Cancel a payment",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Voids an authorized payment; a"
              + " WALLET payment's hold is released. The body may be omitted. 201 when the cancel"
              + " reached a definite outcome, 202 when it is unknown.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = KEY_DESCRIPTION,
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Cancel reached a definite outcome",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = PaymentResponse.class)))
  @PostMapping(
      path = "/v1/payments/{paymentId}/cancel",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<Object> cancel(
      @PathVariable UUID paymentId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody(required = false) JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    Payment existing = lookup(principal, paymentId).payment();
    JsonNode requestBody = endpoint.bodyOrEmpty(body);
    endpoint.parse(requestBody, CancelPaymentRequest.class);
    PaymentOutcome outcome =
        payments.cancel(
            paymentRequest(principal, key, "/v1/payments/" + paymentId + "/cancel", requestBody),
            existing.id());
    return respond(outcome, false);
  }

  @Operation(
      summary = "Refund a payment",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Refunds part or all of a captured"
              + " payment; a payment may be refunded several times while the refunds that have not"
              + " failed stay within the captured amount (REFUND_EXCEEDS_CAPTURED otherwise)."
              + " Refunds in progress or of unknown outcome keep their amount reserved. A CARD"
              + " refund goes to the payment's processor; a WALLET refund credits the wallet at"
              + " once. Fees are not refunded. 409 PAYMENT_NOT_REFUNDABLE for a payment that was"
              + " not captured, 409 PAYMENT_OUTCOME_UNKNOWN or PAYMENT_OPERATION_IN_PROGRESS while"
              + " an operation on it is unresolved. 201 when the refund reached a definite outcome"
              + " (the body's status says which), 202 when it is in progress or unknown. A replay"
              + " returns the refund's current state with Idempotent-Replayed: true.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = KEY_DESCRIPTION,
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Refund reached a definite outcome",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the refund")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = RefundResponse.class)))
  @ApiResponse(
      responseCode = "202",
      description = "Refund in progress or of unknown outcome",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = RefundResponse.class)))
  @PostMapping(
      path = "/v1/payments/{paymentId}/refunds",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<RefundResponse> refund(
      @PathVariable UUID paymentId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    Payment existing = lookup(principal, paymentId).payment();
    RefundPaymentRequest request = endpoint.parse(body, RefundPaymentRequest.class);
    Money amount = money.parse(request.amount());
    if (!amount.currency().equals(existing.currency())) {
      throw new PaymentException(
          PaymentErrorCode.PAYMENT_CURRENCY_MISMATCH,
          "payment " + paymentId + " is in " + existing.currency());
    }
    RefundOutcome outcome =
        payments.refund(
            paymentRequest(principal, key, "/v1/payments/" + paymentId + "/refunds", body),
            existing.id(),
            amount.amountMinor(),
            request.reason());
    Refund refund = outcome.refund();
    return ResponseEntity.status(
            refund.status().terminal() ? HttpStatus.CREATED : HttpStatus.ACCEPTED)
        .location(URI.create("/v1/refunds/" + refund.id()))
        .header(IdempotentEndpoint.REPLAYED, Boolean.toString(outcome.replayed()))
        .contentType(MediaType.APPLICATION_JSON)
        .body(views.refund(refund, existing.currency()));
  }

  @Operation(summary = "Get a refund", description = "Requires scope ledger:read.")
  @GetMapping(path = "/v1/refunds/{refundId}", produces = MediaType.APPLICATION_JSON_VALUE)
  RefundResponse getRefund(
      @PathVariable UUID refundId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Refund refund =
        payments.refund(RefundId.of(refundId)).orElseThrow(() -> ApiException.notFound("refund"));
    LedgerAccess.require(principal, refund.ledgerId(), "refund");
    Payment payment = lookup(principal, refund.paymentId().value()).payment();
    return views.refund(refund, payment.currency());
  }

  @Operation(
      summary = "Get a payment",
      description =
          "Requires scope ledger:read. Includes processor attempts, the timeline and refunds.")
  @GetMapping(path = "/v1/payments/{paymentId}", produces = MediaType.APPLICATION_JSON_VALUE)
  PaymentResponse get(
      @PathVariable UUID paymentId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return views.payment(lookup(principal, paymentId));
  }

  private PaymentView lookup(ApiKeyPrincipal principal, UUID paymentId) {
    PaymentView view =
        payments.find(PaymentId.of(paymentId)).orElseThrow(() -> ApiException.notFound("payment"));
    LedgerAccess.require(principal, view.payment().ledgerId(), "payment");
    return view;
  }

  private PaymentRequest paymentRequest(
      ApiKeyPrincipal principal, IdempotencyKey key, String path, JsonNode body) {
    return new PaymentRequest(
        PrincipalId.of(principal.keyId()), key, endpoint.fingerprint(path, body));
  }

  /**
   * The response follows from the payment's state, so a replay renders the same way as the first
   * request would have for the payment as it now stands.
   */
  private ResponseEntity<Object> respond(PaymentOutcome outcome, boolean create) {
    Payment payment = outcome.view().payment();
    URI location = URI.create("/v1/payments/" + payment.id());
    ResponseEntity.BodyBuilder builder =
        ResponseEntity.status(statusFor(payment, create))
            .location(location)
            .header(IdempotentEndpoint.REPLAYED, Boolean.toString(outcome.replayed()));
    if (create
        && payment.status() == PaymentStatus.FAILED
        && payment.failureCode().filter(NO_PROCESSOR_AVAILABLE::equals).isPresent()) {
      ProblemDetail problem =
          ProblemDetail.forStatusAndDetail(
              HttpStatus.SERVICE_UNAVAILABLE,
              "No processor is available for this payment; it was recorded as FAILED");
      problem.setProperty("code", NO_PROCESSOR_AVAILABLE);
      problem.setProperty("paymentId", payment.id().value());
      return builder.contentType(MediaType.APPLICATION_PROBLEM_JSON).body(problem);
    }
    return builder.contentType(MediaType.APPLICATION_JSON).body(views.payment(outcome.view()));
  }

  private static HttpStatus statusFor(Payment payment, boolean create) {
    if (create
        && payment.status() == PaymentStatus.FAILED
        && payment.failureCode().filter(NO_PROCESSOR_AVAILABLE::equals).isPresent()) {
      return HttpStatus.SERVICE_UNAVAILABLE;
    }
    return payment.status().inFlight() || payment.status().unknown()
        ? HttpStatus.ACCEPTED
        : HttpStatus.CREATED;
  }
}
