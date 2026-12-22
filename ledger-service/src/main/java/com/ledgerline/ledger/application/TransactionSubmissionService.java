package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.persistence.TransactionRepository;
import org.springframework.stereotype.Service;

/** Idempotent posting of standard and adjustment transactions, with retries. */
@Service
public class TransactionSubmissionService {

  private final IdempotentSubmissions submissions;
  private final PostingService posting;
  private final TransactionRepository transactions;

  TransactionSubmissionService(
      IdempotentSubmissions submissions,
      PostingService posting,
      TransactionRepository transactions) {
    this.submissions = submissions;
    this.posting = posting;
    this.transactions = transactions;
  }

  /**
   * Posts {@code command} at most once for the key. The renderer is called inside the posting
   * transaction with the posted transaction; the response is recorded with the transaction's
   * Location.
   */
  public SubmissionOutcome submit(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] requestFingerprint,
      PostingCommand command,
      ResponseRenderer renderer) {
    IdempotentRequest request =
        new IdempotentRequest(
            principal,
            key,
            command.ledgerId(),
            IdempotentOperation.POST_TRANSACTION,
            requestFingerprint);
    return submissions.submit(
        request,
        () -> {
          PostingResult result = posting.post(principal, command);
          LedgerTransaction posted = read(result);
          return new OperationResult(
              OperationResult.ResourceType.TRANSACTION,
              posted.id().value(),
              posted.id(),
              renderer.render(posted).withLocation("/v1/transactions/" + posted.id()));
        });
  }

  private LedgerTransaction read(PostingResult result) {
    return transactions
        .find(result.transactionId())
        .orElseThrow(() -> new IllegalStateException("Posted transaction not readable"));
  }
}
