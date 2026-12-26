package com.ledgerline.payouts.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.time.LocalDate;
import java.util.UUID;

/** A recorded payout instruction file. */
public record PayoutFile(
    UUID id,
    UUID ledgerId,
    CurrencyCode currency,
    LocalDate payoutDate,
    int fileSequence,
    String formatVersion,
    int payoutCount,
    long totalMinor,
    String sha256,
    Instant createdAt) {}
