package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.TransactionId;
import java.util.Objects;
import java.util.UUID;

/**
 * What an idempotent operation did: the resource it produced or changed, the transaction it created
 * (absent for operations that create none, such as releasing a hold) and the response to record.
 */
public record OperationResult(
    ResourceType resourceType,
    UUID resourceId,
    TransactionId transactionId,
    StoredResponse response) {

  public enum ResourceType {
    TRANSACTION,
    HOLD,
    FX_CONVERSION,
    APPROVAL_REQUEST
  }

  public OperationResult {
    Objects.requireNonNull(resourceType, "resourceType");
    Objects.requireNonNull(resourceId, "resourceId");
    Objects.requireNonNull(response, "response");
    if (response.location() == null) {
      throw new IllegalArgumentException("A recorded response needs a Location");
    }
  }
}
