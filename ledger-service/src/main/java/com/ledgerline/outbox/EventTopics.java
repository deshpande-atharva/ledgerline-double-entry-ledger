package com.ledgerline.outbox;

import java.util.List;

/** Kafka topics that carry Ledgerline events. Each topic has a dead-letter topic. */
public final class EventTopics {

  public static final String LEDGER_TRANSACTIONS = "ledgerline.ledger.transactions";
  public static final String PAYMENTS = "ledgerline.payments";
  public static final String FX = "ledgerline.fx";
  public static final String PERIODS = "ledgerline.periods";
  public static final String SETTLEMENT = "ledgerline.settlement";
  public static final String PAYOUTS = "ledgerline.payouts";
  public static final String RECONCILIATION = "ledgerline.reconciliation";
  public static final String APPROVALS = "ledgerline.approvals";

  public static final List<String> ALL =
      List.of(
          LEDGER_TRANSACTIONS,
          PAYMENTS,
          FX,
          PERIODS,
          SETTLEMENT,
          PAYOUTS,
          RECONCILIATION,
          APPROVALS);

  private static final String DEAD_LETTER_SUFFIX = ".dlt";

  private EventTopics() {}

  public static String deadLetter(String topic) {
    return topic + DEAD_LETTER_SUFFIX;
  }

  public static boolean isDeadLetter(String topic) {
    return topic.endsWith(DEAD_LETTER_SUFFIX);
  }

  public static String original(String deadLetterTopic) {
    if (!isDeadLetter(deadLetterTopic)) {
      throw new IllegalArgumentException(deadLetterTopic + " is not a dead-letter topic");
    }
    return deadLetterTopic.substring(0, deadLetterTopic.length() - DEAD_LETTER_SUFFIX.length());
  }
}
