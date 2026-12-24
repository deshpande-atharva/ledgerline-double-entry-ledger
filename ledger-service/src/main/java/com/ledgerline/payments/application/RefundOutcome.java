package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.Refund;

/**
 * The result of a refund request: the refund as it stands, and whether the request was a replay.
 */
public record RefundOutcome(Refund refund, boolean replayed) {}
