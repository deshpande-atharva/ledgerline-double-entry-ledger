package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.LocalDate;
import java.util.List;

@Schema(
    description =
        "A business calendar. Saturdays, Sundays and the listed holidays are not business days.")
record CalendarResponse(String code, String timeZone, List<Holiday> holidays) {

  record Holiday(LocalDate date, String name) {}
}
