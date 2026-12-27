package com.ledgerline.reconciliation.application;

import com.ledgerline.events.v1.InboundFileIngested;
import com.ledgerline.events.v1.ReconciliationBreakOpened;
import com.ledgerline.events.v1.ReconciliationBreakResolved;
import com.ledgerline.outbox.AggregateType;
import com.ledgerline.outbox.OutboxWriter;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.persistence.ReconciliationRecordRepository;
import java.time.Instant;
import java.util.Optional;
import java.util.UUID;
import org.springframework.stereotype.Component;

/**
 * Records each file reaching a final state and each break transition as a reconciliation event and
 * writes its outbox event, in the transaction that makes the change. The file row or break row is
 * locked (or new) in that transaction, so aggregate versions are allocated in order.
 */
@Component
class ReconciliationEvents {

  private final ReconciliationRecordRepository records;
  private final OutboxWriter outbox;

  ReconciliationEvents(ReconciliationRecordRepository records, OutboxWriter outbox) {
    this.records = records;
    this.outbox = outbox;
  }

  void fileFinished(
      InboundFile f, Optional<Integer> matched, Optional<Integer> breaks, Instant at) {
    UUID source =
        records.insertEvent(
            f.ledgerId(), "FILE_INGESTED", Optional.of(f.id()), Optional.empty(), at);
    outbox.append(
        AggregateType.INBOUND_FILE,
        InboundFileIngested.class,
        f.id(),
        source,
        f.ledgerId(),
        at,
        envelope ->
            InboundFileIngested.newBuilder()
                .setEnvelope(envelope)
                .setFileId(f.id().toString())
                .setLedgerId(f.ledgerId().toString())
                .setKind(f.kind().name())
                .setSource(f.source())
                .setSha256(f.sha256())
                .setStatus(f.status().name())
                .setCurrency(f.currency().orElse(null))
                .setBusinessDate(f.businessDate().orElse(null))
                .setLineCount(f.lineCount().orElse(null))
                .setMatchedLineCount(matched.orElse(null))
                .setBreaksOpened(breaks.orElse(null))
                .setRejectReason(f.rejectReason().map(Enum::name).orElse(null))
                .setOccurredAt(at)
                .build());
  }

  void breakOpened(ReconciliationBreak b) {
    UUID source =
        records.insertEvent(
            b.ledgerId(), "BREAK_OPENED", Optional.empty(), Optional.of(b.id()), b.openedAt());
    outbox.append(
        AggregateType.RECONCILIATION_BREAK,
        ReconciliationBreakOpened.class,
        b.id(),
        source,
        b.ledgerId(),
        b.openedAt(),
        envelope ->
            ReconciliationBreakOpened.newBuilder()
                .setEnvelope(envelope)
                .setBreakId(b.id().toString())
                .setLedgerId(b.ledgerId().toString())
                .setCurrency(b.currency())
                .setFileKind(b.fileKind().name())
                .setKind(b.kind().name())
                .setFileId(b.fileId().map(UUID::toString).orElse(null))
                .setLineId(b.lineId().map(UUID::toString).orElse(null))
                .setSubjectType(b.subjectType().name())
                .setSubjectId(b.subjectId().map(UUID::toString).orElse(null))
                .setExpectedMinor(
                    b.expectedMinor().isPresent() ? b.expectedMinor().getAsLong() : null)
                .setActualMinor(b.actualMinor().isPresent() ? b.actualMinor().getAsLong() : null)
                .setOpenedAt(b.openedAt())
                .setRuleSetVersion(b.ruleSetVersion())
                .build());
  }

  void breakResolved(ReconciliationBreak b) {
    Instant at = b.resolvedAt().orElseThrow();
    UUID source =
        records.insertEvent(
            b.ledgerId(), "BREAK_RESOLVED", Optional.empty(), Optional.of(b.id()), at);
    outbox.append(
        AggregateType.RECONCILIATION_BREAK,
        ReconciliationBreakResolved.class,
        b.id(),
        source,
        b.ledgerId(),
        at,
        envelope ->
            ReconciliationBreakResolved.newBuilder()
                .setEnvelope(envelope)
                .setBreakId(b.id().toString())
                .setLedgerId(b.ledgerId().toString())
                .setCurrency(b.currency())
                .setFileKind(b.fileKind().name())
                .setKind(b.kind().name())
                .setResolution(b.resolution().orElseThrow().name())
                .setAdjustmentTransactionId(
                    b.adjustmentTransactionId().map(UUID::toString).orElse(null))
                .setResolvedAt(at)
                .setResolvedBy(b.resolvedBy().orElseThrow().toString())
                .setRuleSetVersion(b.ruleSetVersion())
                .setApprovalRequestId(b.approvalRequestId().map(UUID::toString).orElse(null))
                .build());
  }
}
