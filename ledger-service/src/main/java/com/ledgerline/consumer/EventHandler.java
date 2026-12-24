package com.ledgerline.consumer;

/**
 * The effect of one consumer. {@link #apply} runs inside the consumer's database transaction, after
 * the inbox row was written and only for events in aggregate version order.
 */
public interface EventHandler {

  /** The consumer's name, its inbox namespace. */
  String consumerName();

  void apply(IncomingEvent event);
}
