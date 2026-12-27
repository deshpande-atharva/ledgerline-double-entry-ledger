package com.ledgerline.outbox;

import com.ledgerline.events.v1.AccountingPeriodClosed;
import com.ledgerline.events.v1.ApprovalDecided;
import com.ledgerline.events.v1.ApprovalRequested;
import com.ledgerline.events.v1.FxConversionExecuted;
import com.ledgerline.events.v1.InboundFileIngested;
import com.ledgerline.events.v1.LedgerTransactionPosted;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.events.v1.PayoutCanceled;
import com.ledgerline.events.v1.PayoutCreated;
import com.ledgerline.events.v1.PayoutPaid;
import com.ledgerline.events.v1.PayoutReturned;
import com.ledgerline.events.v1.PayoutSubmitted;
import com.ledgerline.events.v1.ReconciliationBreakOpened;
import com.ledgerline.events.v1.ReconciliationBreakResolved;
import com.ledgerline.events.v1.RefundStatusChanged;
import com.ledgerline.events.v1.SettlementBatchClosed;
import java.util.List;
import java.util.Map;
import java.util.function.Function;
import java.util.stream.Collectors;
import org.apache.avro.specific.SpecificRecord;

/** The published event types, by name. Schema subjects follow the record name strategy. */
public final class EventTypes {

  public static final int SCHEMA_VERSION = 1;

  public static final List<Class<? extends SpecificRecord>> ALL =
      List.of(
          LedgerTransactionPosted.class,
          PaymentStatusChanged.class,
          RefundStatusChanged.class,
          FxConversionExecuted.class,
          AccountingPeriodClosed.class,
          SettlementBatchClosed.class,
          PayoutCreated.class,
          PayoutSubmitted.class,
          PayoutPaid.class,
          PayoutReturned.class,
          PayoutCanceled.class,
          InboundFileIngested.class,
          ReconciliationBreakOpened.class,
          ReconciliationBreakResolved.class,
          ApprovalRequested.class,
          ApprovalDecided.class);

  private static final Map<String, Class<? extends SpecificRecord>> BY_NAME =
      ALL.stream().collect(Collectors.toUnmodifiableMap(Class::getSimpleName, Function.identity()));

  private EventTypes() {}

  public static Class<? extends SpecificRecord> byName(String eventType) {
    Class<? extends SpecificRecord> type = BY_NAME.get(eventType);
    if (type == null) {
      throw new IllegalArgumentException("unknown event type " + eventType);
    }
    return type;
  }

  public static String subject(Class<? extends SpecificRecord> type) {
    return type.getName();
  }
}
