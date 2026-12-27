package com.ledgerline.outbox;

/** The aggregates whose facts are published, with the topic and source table of each. */
public enum AggregateType {
  LEDGER_TRANSACTION(EventTopics.LEDGER_TRANSACTIONS, "ledger_transactions"),
  PAYMENT(EventTopics.PAYMENTS, "payment_events"),
  FX_CONVERSION(EventTopics.FX, "fx_conversions"),
  ACCOUNTING_PERIOD(EventTopics.PERIODS, "accounting_periods"),
  SETTLEMENT_BATCH(EventTopics.SETTLEMENT, "settlement_batches"),
  PAYOUT(EventTopics.PAYOUTS, "payout_events"),
  INBOUND_FILE(EventTopics.RECONCILIATION, "reconciliation_events"),
  RECONCILIATION_BREAK(EventTopics.RECONCILIATION, "reconciliation_events"),
  APPROVAL_REQUEST(EventTopics.APPROVALS, "approval_events");

  private final String topic;
  private final String sourceTable;

  AggregateType(String topic, String sourceTable) {
    this.topic = topic;
    this.sourceTable = sourceTable;
  }

  public String topic() {
    return topic;
  }

  public String sourceTable() {
    return sourceTable;
  }
}
