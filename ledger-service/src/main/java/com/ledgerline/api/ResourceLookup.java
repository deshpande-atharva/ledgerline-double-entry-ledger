package com.ledgerline.api;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.security.ApiKeyPrincipal;
import java.util.UUID;
import org.springframework.stereotype.Component;

/** Loads path resources and applies the caller's ledger scope; anything out of scope is 404. */
@Component
class ResourceLookup {

  private final LedgerQueryService queries;

  ResourceLookup(LedgerQueryService queries) {
    this.queries = queries;
  }

  LedgerId ledger(ApiKeyPrincipal principal, UUID ledgerId) {
    LedgerId id = LedgerId.of(ledgerId);
    LedgerAccess.require(principal, id, "ledger");
    if (queries.ledger(id).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + id + " does not exist");
    }
    return id;
  }

  Account account(ApiKeyPrincipal principal, UUID accountId) {
    Account account =
        queries
            .account(AccountId.of(accountId))
            .orElseThrow(() -> ApiException.notFound("account"));
    LedgerAccess.require(principal, account.ledgerId(), "account");
    return account;
  }

  LedgerTransaction transaction(ApiKeyPrincipal principal, UUID transactionId) {
    LedgerTransaction transaction =
        queries
            .transaction(TransactionId.of(transactionId))
            .orElseThrow(() -> ApiException.notFound("transaction"));
    LedgerAccess.require(principal, transaction.ledgerId(), "transaction");
    return transaction;
  }
}
