package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorResult;
import com.ledgerline.shared.money.CurrencyCode;

/**
 * Requests to a card processor. Every call is made outside any database transaction and returns a
 * classified result rather than throwing: whether the processor certainly did not act, certainly
 * answered, or may have acted.
 */
public interface ProcessorClient {

  ProcessorResult authorize(
      Processor processor,
      String idempotencyKey,
      long amountMinor,
      CurrencyCode currency,
      String cardToken);

  ProcessorResult capture(
      Processor processor, String idempotencyKey, String authorizationReference, long amountMinor);

  ProcessorResult cancel(Processor processor, String idempotencyKey, String authorizationReference);

  /**
   * Asks the processor what happened to the request sent with {@code idempotencyKey}: its recorded
   * result classified as for {@code operation}, NOT_FOUND if it has no record, or UNKNOWN (or
   * FAILED_NOT_SENT) if the inquiry itself got no usable answer.
   */
  ProcessorResult inquire(Processor processor, String idempotencyKey, PaymentOperation operation);

  /** Refunds part or all of a captured authorization. */
  ProcessorResult refund(
      Processor processor, String idempotencyKey, String authorizationReference, long amountMinor);

  /**
   * Fences an authorization key: a cancel without an authorization reference, sent under the key of
   * an authorization the processor had no record of. The processor voids any authorization created
   * under the key and rejects any later one.
   */
  ProcessorResult fence(Processor processor, String idempotencyKey);

  /** False while the processor's circuit is open, so new payments are routed elsewhere. */
  boolean accepting(Processor processor);

  /**
   * False while the processor's inquiry circuit is open; resolution of unknown outcomes is then
   * deferred, never sent to another processor.
   */
  boolean acceptingInquiries(Processor processor);
}
