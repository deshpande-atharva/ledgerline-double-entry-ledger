package com.ledgerline.payments.domain;

import java.time.Instant;

/** A payment that has been in flight since before the recovery threshold. */
public record OverduePayment(String paymentId, String status, Instant since) {}
