package com.ledgerline.outbox;

import com.ledgerline.events.v1.AccountingPeriodClosed;
import com.ledgerline.events.v1.ApprovalDecided;
import com.ledgerline.events.v1.ApprovalRequested;
import com.ledgerline.events.v1.FxConversionExecuted;
import com.ledgerline.events.v1.InboundFileIngested;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.PayoutCanceled;
import com.ledgerline.events.v1.PayoutCreated;
import com.ledgerline.events.v1.PayoutPaid;
import com.ledgerline.events.v1.PayoutReturned;
import com.ledgerline.events.v1.PayoutSubmitted;
import com.ledgerline.events.v1.PeriodClosingBalance;
import com.ledgerline.events.v1.ReconciliationBreakOpened;
import com.ledgerline.events.v1.ReconciliationBreakResolved;
import com.ledgerline.events.v1.RefundStatusChanged;
import com.ledgerline.events.v1.RefundsSummary;
import com.ledgerline.events.v1.SettlementBatchClosed;
import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import org.apache.avro.specific.SpecificRecord;

/** One populated instance of every event type, with extreme amounts and exact decimal strings. */
final class SampleEvents {

  private SampleEvents() {}

  static List<SpecificRecord> all() {
    return List.of(
        AvroJsonTest.sampleTransaction(),
        payment(),
        refund(),
        fxConversion(),
        periodClosed(),
        settlementBatchClosed(),
        payoutCreated(),
        payoutSubmitted(),
        payoutPaid(),
        payoutReturned(),
        payoutCanceled(),
        inboundFileIngested(),
        breakOpened(),
        breakResolved(),
        approvalRequested(),
        approvalDecided());
  }

  private static final String PAYOUT = "cccccccc-cccc-cccc-cccc-cccccccccccc";
  private static final String MERCHANT = "88888888-8888-8888-8888-888888888888";
  private static final String LEDGER = "22222222-2222-2222-2222-222222222222";
  private static final String PAYOUT_TXN = "dddddddd-dddd-dddd-dddd-dddddddddddd";
  private static final String REVERSAL_TXN = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee";
  private static final String FILE = "ffffffff-ffff-ffff-ffff-ffffffffffff";
  private static final LocalDate PAYOUT_DATE = LocalDate.of(2026, 12, 28);
  private static final LocalDate ARRIVAL = LocalDate.of(2026, 12, 29);
  private static final java.time.Instant AT =
      java.time.Instant.parse("2026-12-28T09:00:00.000001Z");

  static PayoutCreated payoutCreated() {
    return PayoutCreated.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("PayoutCreated"))
        .setPayoutId(PAYOUT)
        .setLedgerId(LEDGER)
        .setMerchantId(MERCHANT)
        .setCurrency("JPY")
        .setPayoutDate(PAYOUT_DATE)
        .setExpectedArrivalDate(ARRIVAL)
        .setAmountMinor(Long.MAX_VALUE)
        .setItemCount(3)
        .setDestinationLast4("6789")
        .setPayoutTransactionId(PAYOUT_TXN)
        .build();
  }

  static PayoutSubmitted payoutSubmitted() {
    return PayoutSubmitted.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("PayoutSubmitted"))
        .setPayoutId(PAYOUT)
        .setLedgerId(LEDGER)
        .setMerchantId(MERCHANT)
        .setCurrency("USD")
        .setPayoutDate(PAYOUT_DATE)
        .setExpectedArrivalDate(ARRIVAL)
        .setAmountMinor(1)
        .setItemCount(1)
        .setDestinationLast4("0000")
        .setPayoutTransactionId(PAYOUT_TXN)
        .setPayoutFileId(FILE)
        .setSubmittedAt(AT)
        .build();
  }

  static PayoutPaid payoutPaid() {
    return PayoutPaid.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("PayoutPaid"))
        .setPayoutId(PAYOUT)
        .setLedgerId(LEDGER)
        .setMerchantId(MERCHANT)
        .setCurrency("KWD")
        .setPayoutDate(PAYOUT_DATE)
        .setExpectedArrivalDate(ARRIVAL)
        .setAmountMinor(1005)
        .setItemCount(2)
        .setDestinationLast4("1234")
        .setPayoutTransactionId(PAYOUT_TXN)
        .setPayoutFileId(FILE)
        .setPaidAt(AT)
        .build();
  }

  static PayoutReturned payoutReturned() {
    return PayoutReturned.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("PayoutReturned"))
        .setPayoutId(PAYOUT)
        .setLedgerId(LEDGER)
        .setMerchantId(MERCHANT)
        .setCurrency("EUR")
        .setPayoutDate(PAYOUT_DATE)
        .setExpectedArrivalDate(ARRIVAL)
        .setAmountMinor(2500)
        .setItemCount(4)
        .setDestinationLast4("4321")
        .setPayoutTransactionId(PAYOUT_TXN)
        .setPayoutFileId(FILE)
        .setReturnReason("ACCOUNT_CLOSED")
        .setReversalTransactionId(REVERSAL_TXN)
        .setReturnedAt(AT)
        .build();
  }

  static PayoutCanceled payoutCanceled() {
    return PayoutCanceled.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("PayoutCanceled"))
        .setPayoutId(PAYOUT)
        .setLedgerId(LEDGER)
        .setMerchantId(MERCHANT)
        .setCurrency("GBP")
        .setPayoutDate(PAYOUT_DATE)
        .setExpectedArrivalDate(ARRIVAL)
        .setAmountMinor(100)
        .setItemCount(1)
        .setDestinationLast4("5555")
        .setPayoutTransactionId(PAYOUT_TXN)
        .setReversalTransactionId(REVERSAL_TXN)
        .setCanceledAt(AT)
        .build();
  }

  static PaymentStatusChanged payment() {
    return PaymentStatusChanged.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("PaymentStatusChanged"))
        .setPaymentId("77777777-7777-7777-7777-777777777777")
        .setLedgerId("22222222-2222-2222-2222-222222222222")
        .setMerchantId("88888888-8888-8888-8888-888888888888")
        .setMethod("CARD")
        .setFromStatus("CAPTURING")
        .setToStatus("CAPTURED")
        .setCause("PROCESSOR_RESPONSE")
        .setAmountMinor(Long.MAX_VALUE)
        .setCurrency("USD")
        .setCapturedAmountMinor(Long.MAX_VALUE)
        .setFeeMinor(0L)
        .setProcessorIntegrationCode("SIM-A")
        .setAttemptId("99999999-9999-9999-9999-999999999999")
        .setPrincipal("33333333-3333-3333-3333-333333333333")
        .setRefunds(
            RefundsSummary.newBuilder()
                .setCount(0)
                .setSucceededMinor(0)
                .setReservedMinor(0)
                .build())
        .build();
  }

  static RefundStatusChanged refund() {
    return RefundStatusChanged.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("RefundStatusChanged"))
        .setRefundId("aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")
        .setPaymentId("77777777-7777-7777-7777-777777777777")
        .setLedgerId("22222222-2222-2222-2222-222222222222")
        .setMerchantId("88888888-8888-8888-8888-888888888888")
        .setMethod("WALLET")
        .setRefundStatus("SUCCEEDED")
        .setAmountMinor(1)
        .setPaymentAmountMinor(1000)
        .setCurrency("KWD")
        .setReason("customer request")
        .setRefundTransactionId("bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")
        .setFromPaymentStatus("CAPTURED")
        .setPaymentStatus("PARTIALLY_REFUNDED")
        .setCause("REFUND_SUCCEEDED")
        .setCapturedAmountMinor(1000L)
        .setFeeMinor(29L)
        .setProcessorIntegrationCode(null)
        .setAttemptId(null)
        .setPrincipal("33333333-3333-3333-3333-333333333333")
        .setRefunds(
            RefundsSummary.newBuilder()
                .setCount(1)
                .setSucceededMinor(1)
                .setReservedMinor(0)
                .build())
        .setPaymentCreatedAt(Instant.parse("2026-12-01T09:59:58.123456Z"))
        .setExternalReference("order-42")
        .setRefundCreatedAt(Instant.parse("2026-12-01T10:00:00.654321Z"))
        .build();
  }

  static FxConversionExecuted fxConversion() {
    return FxConversionExecuted.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("FxConversionExecuted"))
        .setConversionId("cccccccc-cccc-cccc-cccc-cccccccccccc")
        .setLedgerId("22222222-2222-2222-2222-222222222222")
        .setTransactionId("11111111-1111-1111-1111-111111111111")
        .setSourceAccountId("dddddddd-dddd-dddd-dddd-dddddddddddd")
        .setTargetAccountId("eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee")
        .setSourceCurrency("USD")
        .setTargetCurrency("JPY")
        .setSourceAmountMinor(1)
        .setTargetAmountMinor(1)
        .setRate("149.500000000001")
        .setUnroundedTargetMinor("1.49500000000001")
        .setRoundingMode("HALF_EVEN")
        .setResidualMinor("0.49500000000001")
        .setRateSource("treasury-desk")
        .setQuoteReference("quote-1")
        .setEffectiveAt(Instant.parse("2026-12-01T10:00:00.000001Z"))
        .setCreatedBy("33333333-3333-3333-3333-333333333333")
        .build();
  }

  static AccountingPeriodClosed periodClosed() {
    return AccountingPeriodClosed.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("AccountingPeriodClosed"))
        .setPeriodId("ffffffff-ffff-ffff-ffff-ffffffffffff")
        .setLedgerId("22222222-2222-2222-2222-222222222222")
        .setStartsAt(Instant.parse("2026-11-01T00:00:00Z"))
        .setEndsAt(Instant.parse("2026-12-01T00:00:00Z"))
        .setClosedAt(Instant.parse("2026-12-02T08:30:00.654321Z"))
        .setClosedBy("33333333-3333-3333-3333-333333333333")
        .setClosingBalances(
            List.of(
                PeriodClosingBalance.newBuilder()
                    .setAccountId("66666666-6666-6666-6666-666666666666")
                    .setCurrency("USD")
                    .setPostedDebitsMinor(Long.MAX_VALUE)
                    .setPostedCreditsMinor(0)
                    .build()))
        .build();
  }

  static SettlementBatchClosed settlementBatchClosed() {
    return SettlementBatchClosed.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("SettlementBatchClosed"))
        .setBatchId("12121212-1212-1212-1212-121212121212")
        .setLedgerId("22222222-2222-2222-2222-222222222222")
        .setIntegrationCode("SIM-A")
        .setProcessorId("34343434-3434-3434-3434-343434343434")
        .setCurrency("USD")
        .setSettlementDate(LocalDate.of(2026, 12, 31))
        .setGrossMinor(Long.MIN_VALUE + 1)
        .setFeeMinor(0L)
        .setNetMinor(Long.MIN_VALUE + 1)
        .setItemCount(Integer.MAX_VALUE)
        .setLateItemCount(1)
        .setSettlementTransactionId("11111111-1111-1111-1111-111111111111")
        .setClosedAt(Instant.parse("2027-01-04T01:00:00.000001Z"))
        .setClosedBy("33333333-3333-3333-3333-333333333333")
        .build();
  }

  private static final String BREAK = "56565656-5656-5656-5656-565656565656";

  static InboundFileIngested inboundFileIngested() {
    return InboundFileIngested.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("InboundFileIngested"))
        .setFileId(FILE)
        .setLedgerId(LEDGER)
        .setKind("BANK_STATEMENT")
        .setSource("SIMBANK")
        .setSha256("0".repeat(64))
        .setStatus("RECONCILED")
        .setCurrency("KWD")
        .setBusinessDate(LocalDate.of(2026, 12, 31))
        .setLineCount(Integer.MAX_VALUE)
        .setMatchedLineCount(0)
        .setBreaksOpened(1)
        .setRejectReason(null)
        .setOccurredAt(Instant.parse("2027-01-04T01:00:00.000001Z"))
        .build();
  }

  static ReconciliationBreakOpened breakOpened() {
    return ReconciliationBreakOpened.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("ReconciliationBreakOpened"))
        .setBreakId(BREAK)
        .setLedgerId(LEDGER)
        .setCurrency("USD")
        .setFileKind("BANK_STATEMENT")
        .setKind("DEPOSIT_AMOUNT_MISMATCH")
        .setFileId(FILE)
        .setLineId("57575757-5757-5757-5757-575757575757")
        .setSubjectType("SETTLEMENT_BATCH")
        .setSubjectId("12121212-1212-1212-1212-121212121212")
        .setExpectedMinor(Long.MAX_VALUE)
        .setActualMinor(Long.MIN_VALUE + 1)
        .setOpenedAt(Instant.parse("2027-01-04T01:00:00.000001Z"))
        .build();
  }

  static ReconciliationBreakResolved breakResolved() {
    return ReconciliationBreakResolved.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("ReconciliationBreakResolved"))
        .setBreakId(BREAK)
        .setLedgerId(LEDGER)
        .setCurrency("USD")
        .setFileKind("BANK_STATEMENT")
        .setKind("UNEXPECTED_STATEMENT_LINE")
        .setResolution("WRITTEN_OFF")
        .setAdjustmentTransactionId(PAYOUT_TXN)
        .setResolvedAt(Instant.parse("2027-01-05T01:00:00.000001Z"))
        .setResolvedBy("33333333-3333-3333-3333-333333333333")
        .setApprovalRequestId(APPROVAL)
        .build();
  }

  private static final String APPROVAL = "abababab-abab-abab-abab-abababababab";

  static ApprovalRequested approvalRequested() {
    return ApprovalRequested.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("ApprovalRequested"))
        .setApprovalRequestId(APPROVAL)
        .setLedgerId(LEDGER)
        .setAction("MANUAL_MATCH")
        .setBreakId(BREAK)
        .setCandidateId("cdcdcdcd-cdcd-cdcd-cdcd-cdcdcdcdcdcd")
        .setReason("the merged deposit is batch 2027-01-04")
        .setRequestedBy("33333333-3333-3333-3333-333333333333")
        .setExpiresAt(Instant.parse("2027-01-08T01:00:00.000001Z"))
        .setRequestedAt(Instant.parse("2027-01-05T01:00:00.000001Z"))
        .setRuleSetVersion("recon-2")
        .build();
  }

  static ApprovalDecided approvalDecided() {
    return ApprovalDecided.newBuilder()
        .setEnvelope(AvroJsonTest.envelope("ApprovalDecided"))
        .setApprovalRequestId(APPROVAL)
        .setLedgerId(LEDGER)
        .setAction("WRITE_OFF")
        .setStatus("APPROVED")
        .setRequestedBy("33333333-3333-3333-3333-333333333333")
        .setDecidedBy("44444444-4444-4444-4444-444444444444")
        .setDecisionNote("checked against the bank's advice")
        .setExecutedTransactionId(PAYOUT_TXN)
        .setDecidedAt(Instant.parse("2027-01-05T02:00:00.000001Z"))
        .build();
  }
}
