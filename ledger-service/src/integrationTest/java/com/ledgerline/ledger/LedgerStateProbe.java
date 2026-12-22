package com.ledgerline.ledger;

import com.ledgerline.ledger.domain.LedgerId;
import java.util.List;
import org.springframework.jdbc.core.simple.JdbcClient;

/** Reads a ledger's stored state so tests can show that a rejected posting changed nothing. */
final class LedgerStateProbe {

  record State(long transactions, long entries, List<String> balanceRows) {}

  private final JdbcClient jdbc;

  LedgerStateProbe(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  State capture(LedgerId ledgerId) {
    long transactions =
        jdbc.sql("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :id")
            .param("id", ledgerId.value())
            .query(Long.class)
            .single();
    long entries =
        jdbc.sql("SELECT count(*) FROM ledger.entries WHERE ledger_id = :id")
            .param("id", ledgerId.value())
            .query(Long.class)
            .single();
    List<String> balances =
        jdbc.sql(
                "SELECT concat_ws('|', b.account_id, b.posted_debits, b.posted_credits,"
                    + " b.pending_debits, b.pending_credits, b.version, b.updated_at)"
                    + " FROM ledger.account_balances b JOIN ledger.accounts a ON a.id = b.account_id"
                    + " WHERE a.ledger_id = :id ORDER BY b.account_id")
            .param("id", ledgerId.value())
            .query(String.class)
            .list();
    return new State(transactions, entries, balances);
  }
}
