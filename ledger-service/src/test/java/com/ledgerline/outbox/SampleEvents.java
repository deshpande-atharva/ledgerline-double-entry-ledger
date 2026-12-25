package com.ledgerline.outbox;

import com.ledgerline.events.v1.AccountingPeriodClosed;
import com.ledgerline.events.v1.FxConversionExecuted;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.PeriodClosingBalance;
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
        settlementBatchClosed());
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
}
