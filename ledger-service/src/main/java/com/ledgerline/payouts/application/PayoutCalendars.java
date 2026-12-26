package com.ledgerline.payouts.application;

import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.settlement.application.SettlementAdminService;
import com.ledgerline.settlement.domain.BusinessCalendar;
import org.springframework.stereotype.Component;

/** The business calendars payouts are scheduled on, read through the settlement module. */
@Component
class PayoutCalendars {

  private final SettlementAdminService settlement;

  PayoutCalendars(SettlementAdminService settlement) {
    this.settlement = settlement;
  }

  BusinessCalendar calendar(String code) {
    return settlement
        .calendar(code)
        .map(SettlementAdminService.CalendarView::calendar)
        .orElseThrow(() ->
            new PayoutException(
                PayoutErrorCode.CALENDAR_NOT_FOUND, "calendar " + code + " does not exist"));
  }
}
