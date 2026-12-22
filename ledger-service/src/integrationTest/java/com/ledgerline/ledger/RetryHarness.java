package com.ledgerline.ledger;

import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.application.SubmissionOutcome;
import com.ledgerline.ledger.application.TransactionSubmissionService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.List;
import java.util.UUID;

/** Submits single transfers through the retrying submission path and reads retry counters. */
final class RetryHarness {

  private final TransactionSubmissionService submissions;
  private final MeterRegistry meters;

  RetryHarness(TransactionSubmissionService submissions, MeterRegistry meters) {
    this.submissions = submissions;
    this.meters = meters;
  }

  SubmissionOutcome transfer(
      PrincipalId principal, LedgerId ledger, AccountId debit, AccountId credit, long amount) {
    String key = "retry-" + UUID.randomUUID();
    PostingCommand command =
        new PostingCommand(
            ledger,
            "retry harness",
            null,
            List.of(
                EntryLine.debit(debit, Money.of(amount, CurrencyCode.of("USD"))),
                EntryLine.credit(credit, Money.of(amount, CurrencyCode.of("USD")))));
    return submissions.submit(
        principal,
        new IdempotencyKey(key),
        sha256(key),
        command,
        transaction -> new StoredResponse(201, "{\"id\":\"" + transaction.id().value() + "\"}"));
  }

  double retries(String sqlState) {
    Counter counter = meters.find("ledger.posting.retries").tag("sqlstate", sqlState).counter();
    return counter == null ? 0 : counter.count();
  }

  private static byte[] sha256(String value) {
    try {
      return MessageDigest.getInstance("SHA-256").digest(value.getBytes(StandardCharsets.UTF_8));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException(e);
    }
  }
}
