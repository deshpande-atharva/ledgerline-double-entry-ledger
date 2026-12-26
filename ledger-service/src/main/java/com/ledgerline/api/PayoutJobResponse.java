package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.List;
import java.util.UUID;

@Schema(
    description =
        "A payout job execution. alreadyComplete is true when the job had completed before and"
            + " was not run again; the last execution is returned. Timestamps are the job"
            + " repository's local time.")
record PayoutJobResponse(
    long executionId,
    long instanceId,
    String job,
    String status,
    String exitCode,
    String exitDescription,
    UUID ledgerId,
    String currency,
    LocalDate payoutDate,
    Integer fileSequence,
    UUID payoutFileId,
    LocalDateTime startedAt,
    LocalDateTime endedAt,
    List<SettlementJobResponse.Step> steps,
    boolean alreadyComplete) {}
