package com.ledgerline.payouts.persistence;

import com.ledgerline.payouts.domain.Movement;
import com.ledgerline.payouts.domain.PayableItem;
import com.ledgerline.payouts.domain.PayoutMerchant;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * What the payouts module reads of other modules, all through their published read-only views:
 * merchants (payments), the payment transactions that moved a merchant's payable (payments), the
 * card items in closed settlement batches (settlement), payable balances (ledger), and the matched
 * settlement deposits and per-ledger settings (reconciliation).
 */
@Repository
public class PayableItemRepository {

  private final JdbcClient jdbc;

  PayableItemRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * A source transaction with no active payout item and, for a card item, when its settlement batch
   * closed (empty while it is not settled).
   */
  public record Unassigned(PayableItem item, Optional<Instant> settledAt) {

    public boolean settled() {
      return settledAt.isPresent();
    }
  }

  public Optional<PayoutMerchant> merchant(UUID merchantId) {
    return jdbc.sql(
            "SELECT merchant_id, ledger_id, code, currency, payable_account_id"
                + " FROM ledger.merchants_view WHERE merchant_id = :m")
        .param("m", merchantId)
        .query((rs, row) ->
            new PayoutMerchant(
                rs.getObject("merchant_id", UUID.class),
                rs.getObject("ledger_id", UUID.class),
                rs.getString("code"),
                CurrencyCode.of(rs.getString("currency")),
                rs.getObject("payable_account_id", UUID.class)))
        .optional();
  }

  /**
   * The merchant's payable source transactions that are in no active payout, in (effective,
   * transaction) order, each with whether its card settlement batch is closed. When the ledger
   * requires reconciled settlement, a card item counts as settled only once its batch's bank
   * deposit is matched.
   */
  public List<Unassigned> unassigned(UUID merchantId) {
    return jdbc.sql(
            "SELECT v.transaction_id, v.movement, v.method, v.merchant_amount_minor,"
                + " v.effective_at,"
                + " (SELECT s.closed_at FROM ledger.settled_items_view s"
                + "  WHERE s.source_transaction_id = v.transaction_id"
                + "  AND (NOT EXISTS (SELECT 1 FROM ledger.reconciliation_settings_view r"
                + "                   WHERE r.ledger_id = v.ledger_id"
                + "                   AND r.require_reconciled_settlement)"
                + "       OR EXISTS (SELECT 1 FROM ledger.settlement_deposits_view d"
                + "                  WHERE d.batch_id = s.batch_id))) AS settled_at"
                + " FROM ledger.merchant_payable_movements_view v"
                + " WHERE v.merchant_id = :m AND v.merchant_amount_minor <> 0"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.payout_items i"
                + "                 WHERE i.source_transaction_id = v.transaction_id AND i.active)"
                + " ORDER BY v.effective_at, v.transaction_id")
        .param("m", merchantId)
        .query((rs, row) ->
            new Unassigned(
                new PayableItem(
                    rs.getObject("transaction_id", UUID.class),
                    Movement.valueOf(rs.getString("movement")),
                    "CARD".equals(rs.getString("method")),
                    rs.getLong("merchant_amount_minor"),
                    rs.getObject("effective_at", OffsetDateTime.class).toInstant()),
                Optional.ofNullable(rs.getObject("settled_at", OffsetDateTime.class))
                    .map(OffsetDateTime::toInstant)))
        .list();
  }
}
