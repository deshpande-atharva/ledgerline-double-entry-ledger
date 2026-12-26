package com.ledgerline.payouts.domain;

import java.time.LocalDate;
import java.util.UUID;

/** Filters of a payout listing; null means any. */
public record PayoutFilter(UUID merchantId, PayoutStatus status, LocalDate from, LocalDate to) {}
