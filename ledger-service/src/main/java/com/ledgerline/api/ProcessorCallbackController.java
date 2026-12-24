package com.ledgerline.api;

import com.ledgerline.payments.application.CallbackService;
import com.ledgerline.payments.application.CallbackSignature;
import com.ledgerline.payments.application.PaymentMetrics;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.enums.ParameterIn;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.security.SecurityRequirements;
import io.swagger.v3.oas.annotations.tags.Tag;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Processor callbacks")
class ProcessorCallbackController {

  static final int MAX_BODY_BYTES = 16384;

  /** How a callback was stored. */
  record CallbackReceiptResponse(UUID callbackId, String status) {}

  private final CallbackService callbacks;
  private final PaymentMetrics metrics;

  ProcessorCallbackController(CallbackService callbacks, PaymentMetrics metrics) {
    this.callbacks = callbacks;
    this.metrics = metrics;
  }

  @Operation(
      summary = "Receive a processor callback",
      description =
          "Called by a processor, not by API clients: no API key. The body must be signed:"
              + " Processor-Signature is the hex HMAC-SHA256 of Processor-Timestamp + \".\" +"
              + " body under the secret the processor integration refers to, and the timestamp"
              + " (epoch seconds)"
              + " must be within 5 minutes of the server's time. A verified callback is stored"
              + " before it is answered; a repeated delivery of an event is answered 200 and"
              + " stored as DUPLICATE without effect. The answer's status says how it was"
              + " processed: APPLIED, NO_OP, CONFLICT (kept for review, no effect), UNMATCHED"
              + " (retried for a while) or PENDING (processing failed and is retried).")
  @SecurityRequirements
  @Parameter(
      name = "Processor-Timestamp",
      in = ParameterIn.HEADER,
      required = true,
      description = "Epoch seconds at signing")
  @Parameter(
      name = "Processor-Signature",
      in = ParameterIn.HEADER,
      required = true,
      description = "Hex HMAC-SHA256 of timestamp + \".\" + body")
  @ApiResponse(
      responseCode = "200",
      description = "Stored; the status says how it was processed",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = CallbackReceiptResponse.class)))
  @ApiResponse(
      responseCode = "401",
      description =
          "Missing or invalid signature, timestamp outside 5 minutes, or unknown integration",
      content = @Content(mediaType = "application/problem+json"))
  @ApiResponse(
      responseCode = "413",
      description = "Body larger than 16 KiB",
      content = @Content(mediaType = "application/problem+json"))
  @PostMapping(
      path = "/v1/processor-callbacks/{integrationCode}",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  CallbackReceiptResponse receive(
      @PathVariable String integrationCode,
      @RequestHeader(name = "Processor-Timestamp", required = false) String timestamp,
      @RequestHeader(name = "Processor-Signature", required = false) String signature,
      @RequestBody String body) {
    if (body.getBytes(StandardCharsets.UTF_8).length > MAX_BODY_BYTES) {
      metrics.callbackRejected("TOO_LARGE");
      throw new ApiException(
          HttpStatus.CONTENT_TOO_LARGE,
          "CALLBACK_TOO_LARGE",
          "A callback body may have at most " + MAX_BODY_BYTES + " bytes");
    }
    CallbackSignature.Verdict verdict =
        callbacks.verify(integrationCode, timestamp, signature, body);
    if (verdict != CallbackSignature.Verdict.VALID) {
      metrics.callbackRejected(verdict.name());
      throw new ApiException(
          HttpStatus.UNAUTHORIZED,
          "CALLBACK_SIGNATURE_INVALID",
          "The callback signature or timestamp is not valid");
    }
    CallbackService.Receipt receipt = callbacks.receive(integrationCode, body);
    return new CallbackReceiptResponse(receipt.callbackId(), receipt.status().name());
  }
}
