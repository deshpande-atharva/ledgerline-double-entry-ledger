package com.ledgerline.payouts.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.shared.money.CurrencyUnit;
import java.time.LocalDate;

/** One run of a payout job: the ledger, currency and payout date it works on, and for whom. */
public record PayoutRun(
    LedgerId ledgerId, CurrencyUnit currency, LocalDate payoutDate, PrincipalId principal) {}
