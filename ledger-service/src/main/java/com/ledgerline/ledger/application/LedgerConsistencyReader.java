package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.AccountState;
import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.EntryTotals;
import com.ledgerline.ledger.domain.IdempotencyKeyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionIssue;
import com.ledgerline.ledger.persistence.ConsistencyQueries;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Raw ledger data for independent verification. Every method must run inside a transaction opened
 * by the caller, so that a caller combining several results reads them all from one snapshot.
 */
@Service
@Transactional(propagation = Propagation.MANDATORY, readOnly = true)
public class LedgerConsistencyReader {

  private final ConsistencyQueries queries;

  LedgerConsistencyReader(ConsistencyQueries queries) {
    this.queries = queries;
  }

  public String isolationLevel() {
    return queries.isolationLevel();
  }

  public List<AccountState> accountStates(LedgerId ledgerId) {
    return queries.accountStates(ledgerId);
  }

  public List<EntryTotals> entryTotals(LedgerId ledgerId) {
    return queries.entryTotals(ledgerId);
  }

  public Map<CurrencyCode, Long> postedNetByCurrency(LedgerId ledgerId) {
    return queries.netByCurrency(ledgerId, "POSTED");
  }

  public Map<CurrencyCode, Long> pendingNetByCurrency(LedgerId ledgerId) {
    return queries.netByCurrency(ledgerId, "PENDING");
  }

  public long transactionCount(LedgerId ledgerId) {
    return queries.transactionCount(ledgerId);
  }

  public List<TransactionIssue> transactionIssues(LedgerId ledgerId, int limit) {
    return queries.transactionIssues(ledgerId, limit);
  }

  public List<IdempotencyKeyIssue> idempotencyKeyIssues(LedgerId ledgerId, int limit) {
    return queries.idempotencyKeyIssues(ledgerId, limit);
  }

  public List<TransactionId> unattributedPostedTransactions(LedgerId ledgerId, int limit) {
    return queries.unattributedPostedTransactions(ledgerId, limit);
  }

  public void setStatementTimeout(Duration timeout) {
    queries.setStatementTimeout(timeout);
  }

  public List<ConsistencyIssue> holdIssues(LedgerId ledgerId, int limit) {
    return queries.holdIssues(ledgerId, limit);
  }

  public List<ConsistencyIssue> reversalIssues(LedgerId ledgerId, int limit) {
    return queries.reversalIssues(ledgerId, limit);
  }

  public List<ConsistencyIssue> closedPeriodIssues(LedgerId ledgerId, int limit) {
    return queries.closedPeriodIssues(ledgerId, limit);
  }

  public List<ConsistencyIssue> closingBalanceIssues(LedgerId ledgerId, int limit) {
    return queries.closingBalanceIssues(ledgerId, limit);
  }

  public List<ConsistencyIssue> fxConversionIssues(LedgerId ledgerId, int limit) {
    return queries.fxConversionIssues(ledgerId, limit);
  }

  public List<ConsistencyIssue> protectedAdjustmentIssues(LedgerId ledgerId, int limit) {
    return queries.protectedAdjustmentIssues(ledgerId, limit);
  }
}
