package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.TransactionId;
import java.util.Objects;

/** The response to return for a submission, and whether it replays an earlier one. */
public record SubmissionOutcome(
    TransactionId transactionId, StoredResponse response, boolean replayed) {

  public SubmissionOutcome {
    Objects.requireNonNull(transactionId, "transactionId");
    Objects.requireNonNull(response, "response");
  }
}
