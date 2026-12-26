package com.ledgerline.payouts.domain;

import java.time.LocalDate;
import java.util.UUID;

/** The position after which a payout listing continues. */
public record PayoutCursor(LocalDate payoutDate, UUID id) {}
