package com.ledgerline.payouts.application;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutCursor;
import com.ledgerline.payouts.domain.PayoutEligibility;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutFile;
import com.ledgerline.payouts.domain.PayoutFilter;
import com.ledgerline.payouts.domain.PayoutItem;
import com.ledgerline.payouts.domain.PayoutMerchant;
import com.ledgerline.payouts.domain.PayoutSettings;
import com.ledgerline.payouts.persistence.PayableItemRepository;
import com.ledgerline.payouts.persistence.PayableItemRepository.Unassigned;
import com.ledgerline.payouts.persistence.PayoutRepository;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.shared.money.CurrencyUnit;
import java.time.Clock;
import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/** Reads payouts, their items and files, and what merchants are owed. */
@Service
public class PayoutQueryService {

  private final PayoutRepository payouts;
  private final PayoutSettingsRepository settings;
  private final PayableItemRepository items;
  private final PayoutCalendars calendars;
  private final PayoutFileService files;
  private final LedgerQueryService ledger;
  private final Clock clock;

  PayoutQueryService(
      PayoutRepository payouts,
      PayoutSettingsRepository settings,
      PayableItemRepository items,
      PayoutCalendars calendars,
      PayoutFileService files,
      LedgerQueryService ledger,
      Clock clock) {
    this.payouts = payouts;
    this.settings = settings;
    this.items = items;
    this.calendars = calendars;
    this.files = files;
    this.ledger = ledger;
    this.clock = clock;
  }

  /**
   * What a merchant is owed: unpaid payable items eligible today, unpaid items not eligible yet
   * (card items before their batch closes, wallet items within their hold), and CREATED or
   * SUBMITTED payouts. Eligible and pending are signed sums; refunds and fees reduce them.
   */
  public record PayoutBalance(
      PayoutMerchant merchant,
      CurrencyUnit currency,
      long eligibleMinor,
      int eligibleItems,
      long pendingMinor,
      int pendingItems,
      long inTransitMinor,
      Optional<PayoutSettings> settings) {}

  @Transactional(readOnly = true)
  public List<Payout> list(
      LedgerId ledgerId, PayoutFilter filter, Optional<PayoutCursor> after, int limit) {
    return payouts.list(ledgerId.value(), filter, after, limit);
  }

  /** The payout, in the given ledger, or PAYOUT_NOT_FOUND. */
  @Transactional(readOnly = true)
  public Payout payout(LedgerId ledgerId, UUID payoutId) {
    return payouts
        .find(payoutId)
        .filter(p -> p.ledgerId().equals(ledgerId.value()))
        .orElseThrow(() -> notFound(payoutId));
  }

  /** The payout in whatever ledger it belongs to, or PAYOUT_NOT_FOUND. */
  @Transactional(readOnly = true)
  public Payout payout(UUID payoutId) {
    return payouts.find(payoutId).orElseThrow(() -> notFound(payoutId));
  }

  @Transactional(readOnly = true)
  public List<PayoutItem> items(UUID payoutId, Optional<UUID> after, int limit) {
    return payouts.items(payoutId, after, limit);
  }

  @Transactional(readOnly = true)
  public PayoutBalance balance(PayoutMerchant merchant) {
    Optional<PayoutSettings> s = settings.find(merchant.merchantId());
    CurrencyUnit unit = ledger.currency(merchant.currency()).orElseThrow();
    long eligible = 0;
    long pending = 0;
    int eligibleCount = 0;
    int pendingCount = 0;
    BusinessCalendar calendar = s.map(x -> calendars.calendar(x.calendarCode())).orElse(null);
    for (Unassigned u : items.unassigned(merchant.merchantId())) {
      boolean payable = false;
      if (calendar != null) {
        LocalDate today = clock.instant().atZone(calendar.zone()).toLocalDate();
        payable =
            PayoutEligibility.eligible(
                u.item(), u.settledAt(), s.get().walletHoldBusinessDays(), calendar, today);
      } else if (u.item().card()) {
        payable = u.settled();
      }
      if (payable) {
        eligible = Math.addExact(eligible, u.item().merchantAmountMinor());
        eligibleCount++;
      } else {
        pending = Math.addExact(pending, u.item().merchantAmountMinor());
        pendingCount++;
      }
    }
    return new PayoutBalance(
        merchant,
        unit,
        eligible,
        eligibleCount,
        pending,
        pendingCount,
        payouts.inTransitMinor(merchant.merchantId()),
        s);
  }

  /** The ledger of a recorded file, or PAYOUT_FILE_NOT_FOUND. */
  @Transactional(readOnly = true)
  public UUID fileLedger(UUID fileId) {
    return files.file(fileId).ledgerId();
  }

  /** A recorded file in the ledger and its content, rendered again from the database. */
  @Transactional(readOnly = true)
  public FileContent file(LedgerId ledgerId, UUID fileId) {
    PayoutFile file = files.file(fileId);
    if (!file.ledgerId().equals(ledgerId.value())) {
      throw new PayoutException(
          PayoutErrorCode.PAYOUT_FILE_NOT_FOUND, "payout file " + fileId + " does not exist");
    }
    CurrencyUnit unit = ledger.currency(file.currency()).orElseThrow();
    return new FileContent(file, PayoutFileService.fileName(file), files.content(file, unit));
  }

  /** A payout file, its name and its bytes. */
  public record FileContent(PayoutFile file, String name, byte[] content) {}

  private static PayoutException notFound(UUID payoutId) {
    return new PayoutException(
        PayoutErrorCode.PAYOUT_NOT_FOUND, "payout " + payoutId + " does not exist");
  }
}
