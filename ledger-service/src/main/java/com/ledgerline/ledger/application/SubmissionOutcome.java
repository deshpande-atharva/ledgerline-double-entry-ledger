package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.TransactionId;
import java.util.Objects;
import java.util.UUID;

/**
 * The response to return for a submission, and whether it replays an earlier one. The transaction
 * id is null for operations that create no transaction.
 */
public record SubmissionOutcome(
    TransactionId transactionId, UUID resourceId, StoredResponse response, boolean replayed) {

  public SubmissionOutcome {
    Objects.requireNonNull(resourceId, "resourceId");
    Objects.requireNonNull(response, "response");
  }
}
