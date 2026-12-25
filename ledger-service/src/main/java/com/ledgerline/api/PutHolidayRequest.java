package com.ledgerline.api;

import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;

record PutHolidayRequest(@NotNull @Size(min = 1, max = 200) String name) {}
