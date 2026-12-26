package com.ledgerline.payouts.application;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.Destination;
import com.ledgerline.payouts.domain.DestinationStatus;
import com.ledgerline.payouts.domain.PayoutDates;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutMerchant;
import com.ledgerline.payouts.domain.PayoutSchedule;
import com.ledgerline.payouts.domain.PayoutSettings;
import com.ledgerline.payouts.persistence.PayableItemRepository;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository;
import com.ledgerline.shared.money.CurrencyUnit;
import java.time.Clock;
import java.time.DayOfWeek;
import java.util.Optional;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/** Creates, changes and reads merchants' payout settings. */
@Service
public class PayoutSettingsService {

  private final PayoutSettingsRepository settings;
  private final PayableItemRepository merchants;
  private final PayoutCalendars calendars;
  private final LedgerQueryService ledger;
  private final Clock clock;

  PayoutSettingsService(
      PayoutSettingsRepository settings,
      PayableItemRepository merchants,
      PayoutCalendars calendars,
      LedgerQueryService ledger,
      Clock clock) {
    this.settings = settings;
    this.merchants = merchants;
    this.calendars = calendars;
    this.ledger = ledger;
    this.clock = clock;
  }

  /** Requested settings; a null minimum means one major unit of the merchant's currency. */
  public record SettingsCommand(
      PayoutSchedule schedule,
      DayOfWeek weeklyDay,
      String calendarCode,
      int payoutLagBusinessDays,
      Long minimumPayoutMinor,
      String destinationToken,
      String destinationLast4,
      boolean payoutsEnabled,
      int walletHoldBusinessDays) {}

  /** The merchant a ledger-scoped caller may see, or MERCHANT_NOT_FOUND. */
  @Transactional(readOnly = true)
  public PayoutMerchant merchant(LedgerId ledgerId, UUID merchantId) {
    return merchants
        .merchant(merchantId)
        .filter(m -> m.ledgerId().equals(ledgerId.value()))
        .orElseThrow(() -> notFound(merchantId));
  }

  /** The merchant, in whatever ledger it belongs to, or MERCHANT_NOT_FOUND. */
  @Transactional(readOnly = true)
  public PayoutMerchant merchant(UUID merchantId) {
    return merchants.merchant(merchantId).orElseThrow(() -> notFound(merchantId));
  }

  /**
   * Saves the merchant's settings, replacing any it had. Takes effect for payouts assembled after
   * it commits; payouts already made keep the destination they were made with.
   *
   * @throws PayoutException MERCHANT_NOT_FOUND, CALENDAR_NOT_FOUND or INVALID_PAYOUT_SETTINGS
   */
  @Transactional
  public PayoutSettings save(UUID merchantId, SettingsCommand command, PrincipalId principal) {
    PayoutMerchant merchant = merchant(merchantId);
    CurrencyUnit unit =
        ledger
            .currency(merchant.currency())
            .orElseThrow(
                () -> new IllegalStateException("unknown currency " + merchant.currency()));
    long minimum =
        command.minimumPayoutMinor() == null
            ? PayoutDates.defaultMinimumMinor(unit.minorUnitExponent())
            : command.minimumPayoutMinor();
    if (command.schedule() == null || command.calendarCode() == null) {
      throw new PayoutException(
          PayoutErrorCode.INVALID_PAYOUT_SETTINGS, "schedule and calendarCode are required");
    }
    calendars.calendar(command.calendarCode());
    Destination destination =
        new Destination(command.destinationToken(), command.destinationLast4());
    PayoutSettings saved =
        new PayoutSettings(
            merchant.merchantId(),
            merchant.ledgerId(),
            merchant.currency(),
            command.schedule(),
            command.weeklyDay(),
            command.calendarCode(),
            command.payoutLagBusinessDays(),
            minimum,
            destination,
            command.payoutsEnabled(),
            command.walletHoldBusinessDays(),
            DestinationStatus.VALID);
    settings.save(saved, principal, clock.instant());
    return settings.find(merchantId).orElseThrow();
  }

  @Transactional(readOnly = true)
  public Optional<PayoutSettings> find(UUID merchantId) {
    return settings.find(merchantId);
  }

  private static PayoutException notFound(UUID merchantId) {
    return new PayoutException(
        PayoutErrorCode.MERCHANT_NOT_FOUND, "merchant " + merchantId + " does not exist");
  }
}
