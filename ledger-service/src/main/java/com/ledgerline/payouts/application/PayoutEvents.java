package com.ledgerline.payouts.application;

import com.ledgerline.events.v1.PayoutCanceled;
import com.ledgerline.events.v1.PayoutCreated;
import com.ledgerline.events.v1.PayoutPaid;
import com.ledgerline.events.v1.PayoutReturned;
import com.ledgerline.events.v1.PayoutSubmitted;
import com.ledgerline.outbox.AggregateType;
import com.ledgerline.outbox.OutboxWriter;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.persistence.PayoutRepository;
import java.util.UUID;
import org.springframework.stereotype.Component;

/**
 * Records each payout state reached as a payout event and writes its outbox event, in the
 * transaction that reaches the state. The payout row is locked (or new) in that transaction, so its
 * aggregate versions are allocated in order.
 */
@Component
class PayoutEvents {

  private final PayoutRepository payouts;
  private final OutboxWriter outbox;

  PayoutEvents(PayoutRepository payouts, OutboxWriter outbox) {
    this.payouts = payouts;
    this.outbox = outbox;
  }

  void reached(Payout p) {
    UUID source =
        payouts.insertEvent(p.id(), p.ledgerId(), p.merchantId(), p.status(), p.statusAt());
    switch (p.status()) {
      case CREATED ->
          outbox.append(
              AggregateType.PAYOUT,
              PayoutCreated.class,
              p.id(),
              source,
              p.ledgerId(),
              p.statusAt(),
              envelope ->
                  PayoutCreated.newBuilder()
                      .setEnvelope(envelope)
                      .setPayoutId(p.id().toString())
                      .setLedgerId(p.ledgerId().toString())
                      .setMerchantId(p.merchantId().toString())
                      .setCurrency(p.currency().value())
                      .setPayoutDate(p.payoutDate())
                      .setExpectedArrivalDate(p.expectedArrivalDate())
                      .setAmountMinor(p.amountMinor())
                      .setItemCount(p.itemCount())
                      .setDestinationLast4(p.destinationLast4())
                      .setPayoutTransactionId(p.payoutTransactionId().toString())
                      .build());
      case SUBMITTED ->
          outbox.append(
              AggregateType.PAYOUT,
              PayoutSubmitted.class,
              p.id(),
              source,
              p.ledgerId(),
              p.statusAt(),
              envelope ->
                  PayoutSubmitted.newBuilder()
                      .setEnvelope(envelope)
                      .setPayoutId(p.id().toString())
                      .setLedgerId(p.ledgerId().toString())
                      .setMerchantId(p.merchantId().toString())
                      .setCurrency(p.currency().value())
                      .setPayoutDate(p.payoutDate())
                      .setExpectedArrivalDate(p.expectedArrivalDate())
                      .setAmountMinor(p.amountMinor())
                      .setItemCount(p.itemCount())
                      .setDestinationLast4(p.destinationLast4())
                      .setPayoutTransactionId(p.payoutTransactionId().toString())
                      .setPayoutFileId(p.payoutFileId().orElseThrow().toString())
                      .setSubmittedAt(p.submittedAt().orElseThrow())
                      .build());
      case PAID ->
          outbox.append(
              AggregateType.PAYOUT,
              PayoutPaid.class,
              p.id(),
              source,
              p.ledgerId(),
              p.statusAt(),
              envelope ->
                  PayoutPaid.newBuilder()
                      .setEnvelope(envelope)
                      .setPayoutId(p.id().toString())
                      .setLedgerId(p.ledgerId().toString())
                      .setMerchantId(p.merchantId().toString())
                      .setCurrency(p.currency().value())
                      .setPayoutDate(p.payoutDate())
                      .setExpectedArrivalDate(p.expectedArrivalDate())
                      .setAmountMinor(p.amountMinor())
                      .setItemCount(p.itemCount())
                      .setDestinationLast4(p.destinationLast4())
                      .setPayoutTransactionId(p.payoutTransactionId().toString())
                      .setPayoutFileId(p.payoutFileId().orElseThrow().toString())
                      .setPaidAt(p.paidAt().orElseThrow())
                      .build());
      case RETURNED ->
          outbox.append(
              AggregateType.PAYOUT,
              PayoutReturned.class,
              p.id(),
              source,
              p.ledgerId(),
              p.statusAt(),
              envelope ->
                  PayoutReturned.newBuilder()
                      .setEnvelope(envelope)
                      .setPayoutId(p.id().toString())
                      .setLedgerId(p.ledgerId().toString())
                      .setMerchantId(p.merchantId().toString())
                      .setCurrency(p.currency().value())
                      .setPayoutDate(p.payoutDate())
                      .setExpectedArrivalDate(p.expectedArrivalDate())
                      .setAmountMinor(p.amountMinor())
                      .setItemCount(p.itemCount())
                      .setDestinationLast4(p.destinationLast4())
                      .setPayoutTransactionId(p.payoutTransactionId().toString())
                      .setPayoutFileId(p.payoutFileId().orElseThrow().toString())
                      .setReturnReason(p.returnReason().orElseThrow().name())
                      .setReversalTransactionId(p.reversalTransactionId().orElseThrow().toString())
                      .setReturnedAt(p.returnedAt().orElseThrow())
                      .build());
      case CANCELED ->
          outbox.append(
              AggregateType.PAYOUT,
              PayoutCanceled.class,
              p.id(),
              source,
              p.ledgerId(),
              p.statusAt(),
              envelope ->
                  PayoutCanceled.newBuilder()
                      .setEnvelope(envelope)
                      .setPayoutId(p.id().toString())
                      .setLedgerId(p.ledgerId().toString())
                      .setMerchantId(p.merchantId().toString())
                      .setCurrency(p.currency().value())
                      .setPayoutDate(p.payoutDate())
                      .setExpectedArrivalDate(p.expectedArrivalDate())
                      .setAmountMinor(p.amountMinor())
                      .setItemCount(p.itemCount())
                      .setDestinationLast4(p.destinationLast4())
                      .setPayoutTransactionId(p.payoutTransactionId().toString())
                      .setReversalTransactionId(p.reversalTransactionId().orElseThrow().toString())
                      .setCanceledAt(p.canceledAt().orElseThrow())
                      .build());
    }
  }
}
