package com.ledgerline.api;

import com.ledgerline.approvals.domain.ApprovalException;
import com.ledgerline.ledger.application.TransientPostingFailureException;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.reconciliation.domain.ReconciliationException;
import com.ledgerline.settlement.domain.SettlementException;
import com.ledgerline.webhooks.domain.WebhookException;
import java.util.EnumSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.TypeMismatchException;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpStatus;
import org.springframework.http.HttpStatusCode;
import org.springframework.http.ProblemDetail;
import org.springframework.http.ResponseEntity;
import org.springframework.http.converter.HttpMessageNotReadableException;
import org.springframework.web.ErrorResponse;
import org.springframework.web.HttpMediaTypeNotAcceptableException;
import org.springframework.web.HttpMediaTypeNotSupportedException;
import org.springframework.web.HttpRequestMethodNotSupportedException;
import org.springframework.web.bind.MethodArgumentNotValidException;
import org.springframework.web.bind.ServletRequestBindingException;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.RestControllerAdvice;
import org.springframework.web.context.request.WebRequest;
import org.springframework.web.method.annotation.HandlerMethodValidationException;
import org.springframework.web.servlet.mvc.method.annotation.ResponseEntityExceptionHandler;
import org.springframework.web.servlet.resource.NoResourceFoundException;

/**
 * Renders every error as RFC 9457 problem details with a stable {@code code} property. Ledger rule
 * violations are 422, or 409 when they conflict with a resource's current state; a ledger that does
 * not exist (or is outside the key's scope) is 404.
 */
@RestControllerAdvice
class ApiExceptionHandler extends ResponseEntityExceptionHandler {

  private static final Logger log = LoggerFactory.getLogger(ApiExceptionHandler.class);

  /** Rule violations that conflict with the current state of a resource rather than the request. */
  private static final Set<LedgerErrorCode> CONFLICTS =
      EnumSet.of(
          LedgerErrorCode.DUPLICATE_ACCOUNT_CODE,
          LedgerErrorCode.DUPLICATE_SYSTEM_ROLE,
          LedgerErrorCode.PERIOD_OVERLAP,
          LedgerErrorCode.PERIOD_BEFORE_CLOSED_PERIOD,
          LedgerErrorCode.PERIOD_ALREADY_CLOSED,
          LedgerErrorCode.PERIOD_CLOSE_OUT_OF_ORDER,
          LedgerErrorCode.PERIOD_NOT_ENDED,
          LedgerErrorCode.HOLD_NOT_AUTHORIZED,
          LedgerErrorCode.HOLD_EXPIRED,
          LedgerErrorCode.HOLD_MANAGED_BY_PAYMENT,
          LedgerErrorCode.TRANSACTION_ALREADY_REVERSED,
          LedgerErrorCode.NO_BALANCE_DRIFT);

  @ExceptionHandler(LedgerException.class)
  ResponseEntity<Object> ledgerRule(LedgerException e, WebRequest request) {
    if (e.code() == LedgerErrorCode.LEDGER_NOT_FOUND) {
      return problem(
          HttpStatus.NOT_FOUND, e.code().name(), "ledger not found", request, new HttpHeaders());
    }
    HttpStatus status =
        CONFLICTS.contains(e.code()) ? HttpStatus.CONFLICT : HttpStatus.UNPROCESSABLE_CONTENT;
    return problem(status, e.code().name(), e.getMessage(), request, new HttpHeaders());
  }

  private static final Set<PaymentErrorCode> PAYMENT_CONFLICTS =
      Set.of(
          PaymentErrorCode.DUPLICATE_MERCHANT_CODE,
          PaymentErrorCode.DUPLICATE_PROCESSOR_CODE,
          PaymentErrorCode.DUPLICATE_PROCESSOR_INTEGRATION,
          PaymentErrorCode.PAYMENT_OPERATION_IN_PROGRESS,
          PaymentErrorCode.PAYMENT_OUTCOME_UNKNOWN,
          PaymentErrorCode.PAYMENT_NOT_AUTHORIZED,
          PaymentErrorCode.PAYMENT_AUTHORIZATION_EXPIRED,
          PaymentErrorCode.PAYMENT_NOT_REFUNDABLE);

  @ExceptionHandler(PaymentException.class)
  ResponseEntity<Object> paymentRule(PaymentException e, WebRequest request) {
    HttpStatus status =
        switch (e.code()) {
          case MERCHANT_NOT_FOUND, PROCESSOR_NOT_FOUND, PAYMENT_NOT_FOUND, REFUND_NOT_FOUND ->
              HttpStatus.NOT_FOUND;
          case NO_PROCESSOR_AVAILABLE -> HttpStatus.SERVICE_UNAVAILABLE;
          case CALLBACK_MALFORMED -> HttpStatus.BAD_REQUEST;
          default ->
              PAYMENT_CONFLICTS.contains(e.code())
                  ? HttpStatus.CONFLICT
                  : HttpStatus.UNPROCESSABLE_CONTENT;
        };
    return problem(status, e.code().name(), e.getMessage(), request, new HttpHeaders());
  }

  @ExceptionHandler(WebhookException.class)
  ResponseEntity<Object> webhookRule(WebhookException e, WebRequest request) {
    HttpStatus status =
        switch (e.code()) {
          case MERCHANT_NOT_FOUND, WEBHOOK_ENDPOINT_NOT_FOUND, WEBHOOK_DELIVERY_NOT_FOUND ->
              HttpStatus.NOT_FOUND;
          case INVALID_WEBHOOK_URL, INVALID_WEBHOOK_EVENT_TYPES -> HttpStatus.BAD_REQUEST;
          case WEBHOOK_ENDPOINT_DISABLED,
              WEBHOOK_DELIVERY_NOT_REDELIVERABLE,
              IDEMPOTENCY_KEY_IN_USE ->
              HttpStatus.CONFLICT;
          case WEBHOOK_ENCRYPTION_NOT_CONFIGURED -> HttpStatus.SERVICE_UNAVAILABLE;
          case WEBHOOK_URL_NOT_ALLOWED, IDEMPOTENCY_KEY_REUSED -> HttpStatus.UNPROCESSABLE_CONTENT;
        };
    return problem(status, e.code().name(), e.getMessage(), request, new HttpHeaders());
  }

  @ExceptionHandler(SettlementException.class)
  ResponseEntity<Object> settlementRule(SettlementException e, WebRequest request) {
    return problem(
        SettlementController.statusOf(e.code()),
        e.code().name(),
        e.getMessage(),
        request,
        new HttpHeaders());
  }

  @ExceptionHandler(PayoutException.class)
  ResponseEntity<Object> payoutRule(PayoutException e, WebRequest request) {
    return problem(
        PayoutController.statusOf(e.code()),
        e.code().name(),
        e.getMessage(),
        request,
        new HttpHeaders());
  }

  @ExceptionHandler(ReconciliationException.class)
  ResponseEntity<Object> reconciliationRule(ReconciliationException e, WebRequest request) {
    return problem(
        ReconciliationController.statusOf(e.code()),
        e.code().name(),
        e.getMessage(),
        request,
        new HttpHeaders());
  }

  @ExceptionHandler(ApprovalException.class)
  ResponseEntity<Object> approvalRule(ApprovalException e, WebRequest request) {
    return problem(
        ApprovalController.statusOf(e.code()),
        e.code().name(),
        e.getMessage(),
        request,
        new HttpHeaders());
  }

  @ExceptionHandler(ApiException.class)
  ResponseEntity<Object> api(ApiException e, WebRequest request) {
    return problem(e.status(), e.code(), e.getMessage(), request, new HttpHeaders());
  }

  @ExceptionHandler(RequestValidationException.class)
  ResponseEntity<Object> validation(RequestValidationException e, WebRequest request) {
    ProblemDetail body =
        ProblemDetail.forStatusAndDetail(HttpStatus.BAD_REQUEST, "The request is invalid");
    body.setProperty("code", "VALIDATION_FAILED");
    body.setProperty("errors", e.errors());
    return createResponseEntity(body, new HttpHeaders(), HttpStatus.BAD_REQUEST, request);
  }

  @ExceptionHandler(TransientPostingFailureException.class)
  ResponseEntity<Object> transientFailure(TransientPostingFailureException e, WebRequest request) {
    HttpHeaders headers = new HttpHeaders();
    headers.set(HttpHeaders.RETRY_AFTER, "1");
    return problem(
        HttpStatus.SERVICE_UNAVAILABLE,
        "TRANSIENT_FAILURE",
        "The operation could not acquire its locks after "
            + e.attempts()
            + " attempts (SQLSTATE "
            + e.sqlState()
            + "); retry with the same Idempotency-Key",
        request,
        headers);
  }

  @ExceptionHandler(Exception.class)
  ResponseEntity<Object> unexpected(Exception e, WebRequest request) {
    log.error("Unhandled exception while processing {}", request.getDescription(false), e);
    return problem(
        HttpStatus.INTERNAL_SERVER_ERROR,
        "INTERNAL_ERROR",
        "An unexpected error occurred",
        request,
        new HttpHeaders());
  }

  @Override
  protected ResponseEntity<Object> handleExceptionInternal(
      Exception ex, Object body, HttpHeaders headers, HttpStatusCode status, WebRequest request) {
    if (body == null && ex instanceof ErrorResponse errorResponse) {
      body = errorResponse.getBody();
    }
    if (body instanceof ProblemDetail problem
        && (problem.getProperties() == null || !problem.getProperties().containsKey("code"))) {
      if (ex instanceof HttpMessageNotReadableException && RequestSizeLimitFilter.isTooLarge(ex)) {
        return problem(
            HttpStatus.CONTENT_TOO_LARGE,
            "REQUEST_TOO_LARGE",
            "The request body exceeds the size limit",
            request,
            headers);
      }
      problem.setProperty("code", codeFor(ex));
      if (ex instanceof MethodArgumentNotValidException invalid) {
        problem.setProperty(
            "errors",
            invalid.getBindingResult().getFieldErrors().stream()
                .map(f ->
                    Map.of("field", f.getField(), "message", String.valueOf(f.getDefaultMessage())))
                .toList());
      }
      if (ex instanceof HttpMessageNotReadableException) {
        problem.setDetail("The request body is not valid JSON for this operation");
      }
    }
    return super.handleExceptionInternal(ex, body, headers, status, request);
  }

  private static String codeFor(Exception ex) {
    return switch (ex) {
      case HttpMessageNotReadableException e -> "MALFORMED_REQUEST";
      case MethodArgumentNotValidException e -> "VALIDATION_FAILED";
      case HandlerMethodValidationException e -> "VALIDATION_FAILED";
      case TypeMismatchException e -> "INVALID_PARAMETER";
      case ServletRequestBindingException e -> "MISSING_PARAMETER";
      case NoResourceFoundException e -> "NOT_FOUND";
      case HttpRequestMethodNotSupportedException e -> "METHOD_NOT_ALLOWED";
      case HttpMediaTypeNotSupportedException e -> "UNSUPPORTED_MEDIA_TYPE";
      case HttpMediaTypeNotAcceptableException e -> "NOT_ACCEPTABLE";
      default -> "REQUEST_ERROR";
    };
  }

  private ResponseEntity<Object> problem(
      HttpStatus status, String code, String detail, WebRequest request, HttpHeaders headers) {
    ProblemDetail body = ProblemDetail.forStatusAndDetail(status, detail);
    body.setProperty("code", code);
    return createResponseEntity(body, headers, status, request);
  }

  /** Field-level validation failures found outside Spring's argument binding. */
  static final class RequestValidationException extends RuntimeException {

    private static final long serialVersionUID = 1L;

    private final transient List<Map<String, String>> errors;

    RequestValidationException(List<Map<String, String>> errors) {
      super("validation failed");
      this.errors = List.copyOf(errors);
    }

    List<Map<String, String>> errors() {
      return errors;
    }
  }
}
