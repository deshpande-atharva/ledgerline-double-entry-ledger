package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.List;
import java.util.UUID;

@Schema(
    description =
        "A settlement job execution. alreadyComplete is true when the job of this batch had"
            + " completed before and was not run again; the last execution is returned."
            + " Timestamps are the job repository's local time.")
record SettlementJobResponse(
    long executionId,
    long instanceId,
    String status,
    String exitCode,
    String exitDescription,
    String integration,
    UUID ledgerId,
    String currency,
    LocalDate settlementDate,
    LocalDateTime startedAt,
    LocalDateTime endedAt,
    List<Step> steps,
    boolean alreadyComplete) {

  record Step(
      String name,
      String status,
      long readCount,
      long writeCount,
      long commitCount,
      long rollbackCount) {}
}
