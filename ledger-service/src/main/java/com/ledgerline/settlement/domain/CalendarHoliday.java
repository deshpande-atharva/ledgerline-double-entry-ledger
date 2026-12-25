package com.ledgerline.settlement.domain;

import java.time.LocalDate;
import java.util.Objects;

public record CalendarHoliday(LocalDate date, String name) {

  public CalendarHoliday {
    Objects.requireNonNull(date, "date");
    Objects.requireNonNull(name, "name");
  }
}
