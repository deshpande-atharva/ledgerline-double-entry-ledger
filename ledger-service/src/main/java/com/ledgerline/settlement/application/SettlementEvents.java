package com.ledgerline.settlement.application;

import com.ledgerline.events.v1.SettlementBatchClosed;
import com.ledgerline.outbox.AggregateType;
import com.ledgerline.outbox.OutboxWriter;
import com.ledgerline.settlement.domain.SettlementBatch;
import java.util.UUID;
import org.springframework.stereotype.Component;

/** Writes settlement events to the outbox, inside the transaction that closes each batch. */
@Component
class SettlementEvents {

  private final OutboxWriter outbox;

  SettlementEvents(OutboxWriter outbox) {
    this.outbox = outbox;
  }

  void batchClosed(SettlementBatch batch, int lateItems) {
    UUID id = batch.id();
    SettlementBatch.Totals totals = batch.totals().orElseThrow();
    outbox.append(
        AggregateType.SETTLEMENT_BATCH,
        SettlementBatchClosed.class,
        id,
        id,
        batch.ledgerId().value(),
        batch.closedAt().orElseThrow(),
        envelope ->
            SettlementBatchClosed.newBuilder()
                .setEnvelope(envelope)
                .setBatchId(id.toString())
                .setLedgerId(batch.ledgerId().value().toString())
                .setIntegrationCode(batch.integrationCode())
                .setProcessorId(batch.processorId().toString())
                .setCurrency(batch.currency().value())
                .setSettlementDate(batch.settlementDate())
                .setGrossMinor(totals.grossMinor())
                .setFeeMinor(totals.feeMinor())
                .setNetMinor(totals.netMinor())
                .setItemCount(totals.itemCount())
                .setLateItemCount(lateItems)
                .setSettlementTransactionId(
                    batch.settlementTransactionId().map(t -> t.value().toString()).orElse(null))
                .setClosedAt(batch.closedAt().orElseThrow())
                .setClosedBy(batch.closedBy().orElseThrow().value().toString())
                .build());
  }
}
