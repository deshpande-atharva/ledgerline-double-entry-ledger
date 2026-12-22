package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.LedgerTransaction;

/** Renders the response for a newly posted transaction; called inside the posting transaction. */
@FunctionalInterface
public interface ResponseRenderer {

  StoredResponse render(LedgerTransaction transaction);
}
