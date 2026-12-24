package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.PostgresTestSupport;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.payments.application.CreatePaymentCommand;
import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.application.PaymentRequest;
import com.ledgerline.payments.application.PaymentService;
import com.ledgerline.payments.domain.CaptureMode;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.PaymentMethod;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.Tuple;
import net.jqwik.api.lifecycle.AfterContainer;
import net.jqwik.api.lifecycle.BeforeContainer;
import net.jqwik.api.statistics.Statistics;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * Random interleavings of ledger postings, reversals and wallet payment operations (create,
 * capture, cancel, refund), including rejected ones, run through the application services.
 * Afterwards every posted transaction and every payment timeline row of the ledger has exactly one
 * outbox event, no outbox event lacks its fact, and each payment's event versions run 1..n in the
 * order of its timeline and of the outbox insertion sequence.
 */
class OutboxPropertiesIT extends PostgresTestSupport {

  static final int TRIES = 40;
  private static final int WALLETS = 3;
  private static final long OPENING_FUNDS = 5_000;
  private static final CurrencyCode USD = CurrencyCode.of("USD");

  private static ConfigurableApplicationContext context;
  private static PostingService posting;
  private static ReversalService reversals;
  private static LedgerSetupService setup;
  private static PaymentAdminService admin;
  private static PaymentService payments;
  private static JdbcClient jdbc;

  @BeforeContainer
  static void startApplicationContext() {
    context = startApplication();
    posting = context.getBean(PostingService.class);
    reversals = context.getBean(ReversalService.class);
    setup = context.getBean(LedgerSetupService.class);
    admin = context.getBean(PaymentAdminService.class);
    payments = context.getBean(PaymentService.class);
    jdbc = context.getBean(JdbcClient.class);
  }

  @AfterContainer
  static void stopApplicationContext() {
    if (context != null) {
      context.close();
    }
  }

  enum Kind {
    FUND,
    SPEND,
    REVERSE,
    PAY,
    CAPTURE,
    CANCEL,
    REFUND
  }

  /** {@code target} picks a wallet, payment or transaction by index modulo what exists. */
  record Op(Kind kind, int target, long amount, boolean automatic) {}

  @Property(tries = TRIES)
  void everyFactHasExactlyOneEventInAggregateOrder(@ForAll("operations") List<Op> ops) {
    LedgerChart chart = setup.createLedger("outbox-property", USD);
    LedgerId ledgerId = chart.ledger().id();
    AccountId cash = chart.account(ChartOfAccountsTemplate.BANK_CASH).id();
    AccountId sink = chart.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE).id();
    Merchant merchant =
        admin.createMerchant(TestPrincipals.SYSTEM, ledgerId, "M1", "Merchant", USD, 250, 10);
    List<AccountId> wallets = new ArrayList<>();
    List<TransactionId> transactions = new ArrayList<>();
    List<PaymentId> created = new ArrayList<>();
    List<Long> amounts = new ArrayList<>();
    for (int i = 0; i < WALLETS; i++) {
      AccountId wallet =
          setup
              .openAccount(
                  ledgerId,
                  new AccountSpec(
                      "W" + i,
                      "Wallet " + i,
                      AccountType.LIABILITY,
                      NormalBalance.CREDIT,
                      USD,
                      false))
              .id();
      wallets.add(wallet);
      transactions.add(transfer(ledgerId, cash, wallet, OPENING_FUNDS));
    }

    for (Op op : ops) {
      AccountId wallet = wallets.get(op.target() % WALLETS);
      try {
        switch (op.kind()) {
          case FUND -> transactions.add(transfer(ledgerId, cash, wallet, op.amount()));
          case SPEND -> transactions.add(transfer(ledgerId, wallet, sink, op.amount()));
          case REVERSE ->
              transactions.add(
                  reversals
                      .reverse(
                          TestPrincipals.SYSTEM,
                          transactions.get(op.target() % transactions.size()),
                          null,
                          null)
                      .id());
          case PAY -> {
            created.add(
                payments
                    .create(
                        request(),
                        new CreatePaymentCommand(
                            merchant.id(),
                            Money.of(op.amount(), USD),
                            PaymentMethod.WALLET,
                            null,
                            wallet,
                            op.automatic() ? CaptureMode.AUTOMATIC : CaptureMode.MANUAL,
                            null,
                            null))
                    .view()
                    .payment()
                    .id());
            amounts.add(op.amount());
          }
          case CAPTURE -> {
            if (created.isEmpty()) {
              continue;
            }
            int p = op.target() % created.size();
            payments.capture(request(), created.get(p), bounded(op.amount(), amounts.get(p)));
          }
          case CANCEL -> {
            if (created.isEmpty()) {
              continue;
            }
            payments.cancel(request(), created.get(op.target() % created.size()));
          }
          case REFUND -> {
            if (created.isEmpty()) {
              continue;
            }
            int p = op.target() % created.size();
            payments.refund(
                request(), created.get(p), bounded(op.amount(), amounts.get(p)), "property");
          }
        }
        Statistics.label("outcome").collect(op.kind() + " applied");
      } catch (LedgerException e) {
        Statistics.label("outcome").collect(op.kind() + " " + e.code());
      } catch (PaymentException e) {
        Statistics.label("outcome").collect(op.kind() + " " + e.code());
      }
    }

    assertOutboxComplete(ledgerId);
  }

  private static void assertOutboxComplete(LedgerId ledgerId) {
    UUID ledger = ledgerId.value();
    assertThat(
            jdbc.sql(
                    """
                    SELECT count(*) FROM ledger.ledger_transactions t
                     WHERE t.ledger_id = :ledger AND t.status = 'POSTED'
                       AND (SELECT count(*) FROM ledger.outbox_events o
                             WHERE o.source_table = 'ledger_transactions' AND o.source_id = t.id
                               AND o.aggregate_type = 'LEDGER_TRANSACTION'
                               AND o.aggregate_id = t.id AND o.aggregate_version = 1) <> 1
                    """)
                .param("ledger", ledger)
                .query(Long.class)
                .single())
        .as("posted transactions without exactly one event")
        .isZero();
    assertThat(
            jdbc.sql(
                    """
                    SELECT count(*) FROM ledger.payment_events e
                     WHERE e.ledger_id = :ledger
                       AND (SELECT count(*) FROM ledger.outbox_events o
                             WHERE o.source_table = 'payment_events' AND o.source_id = e.id
                               AND o.aggregate_type = 'PAYMENT'
                               AND o.aggregate_id = e.payment_id) <> 1
                    """)
                .param("ledger", ledger)
                .query(Long.class)
                .single())
        .as("payment timeline rows without exactly one event")
        .isZero();
    assertThat(
            jdbc.sql(
                    """
                    SELECT count(*) FROM ledger.outbox_events o
                     WHERE o.ledger_id = :ledger
                       AND NOT EXISTS (SELECT 1 FROM ledger.ledger_transactions t
                                        WHERE o.source_table = 'ledger_transactions'
                                          AND t.id = o.source_id AND t.status = 'POSTED')
                       AND NOT EXISTS (SELECT 1 FROM ledger.payment_events e
                                        WHERE o.source_table = 'payment_events'
                                          AND e.id = o.source_id)
                    """)
                .param("ledger", ledger)
                .query(Long.class)
                .single())
        .as("events without their fact")
        .isZero();
    assertThat(
            jdbc.sql(
                    """
                    SELECT count(*) FROM (
                        SELECT aggregate_id FROM ledger.outbox_events
                         WHERE ledger_id = :ledger
                         GROUP BY aggregate_type, aggregate_id
                        HAVING min(aggregate_version) <> 1
                            OR max(aggregate_version) <> count(*)) gaps
                    """)
                .param("ledger", ledger)
                .query(Long.class)
                .single())
        .as("aggregates whose versions are not 1..n")
        .isZero();

    List<Map<String, Object>> rows =
        jdbc.sql(
                """
                SELECT e.payment_id, e.seq AS timeline_seq, o.aggregate_version, o.seq AS outbox_seq
                  FROM ledger.payment_events e
                  JOIN ledger.outbox_events o
                    ON o.source_table = 'payment_events' AND o.source_id = e.id
                 WHERE e.ledger_id = :ledger
                 ORDER BY e.payment_id, e.seq
                """)
            .param("ledger", ledger)
            .query()
            .listOfRows();
    Object previousPayment = null;
    long previousVersion = 0;
    long previousOutboxSeq = 0;
    for (Map<String, Object> row : rows) {
      long version = ((Number) row.get("aggregate_version")).longValue();
      long outboxSeq = ((Number) row.get("outbox_seq")).longValue();
      if (!row.get("payment_id").equals(previousPayment)) {
        assertThat(version).as("first event of payment %s", row.get("payment_id")).isEqualTo(1);
      } else {
        assertThat(version).as("version after %d", previousVersion).isEqualTo(previousVersion + 1);
        assertThat(outboxSeq)
            .as("outbox order follows the timeline")
            .isGreaterThan(previousOutboxSeq);
      }
      previousPayment = row.get("payment_id");
      previousVersion = version;
      previousOutboxSeq = outboxSeq;
    }
    Statistics.label("payment events").collect(rows.size() > 10 ? ">10" : rows.size());
  }

  private static TransactionId transfer(
      LedgerId ledgerId, AccountId debit, AccountId credit, long amount) {
    return posting
        .post(
            TestPrincipals.SYSTEM,
            new PostingCommand(
                ledgerId,
                "transfer",
                null,
                List.of(
                    EntryLine.debit(debit, Money.of(amount, USD)),
                    EntryLine.credit(credit, Money.of(amount, USD)))))
        .transactionId();
  }

  private static long bounded(long amount, long limit) {
    return 1 + (amount - 1) % limit;
  }

  private static PaymentRequest request() {
    String key = UUID.randomUUID().toString();
    try {
      byte[] fingerprint =
          MessageDigest.getInstance("SHA-256").digest(key.getBytes(StandardCharsets.UTF_8));
      return new PaymentRequest(TestPrincipals.SYSTEM, new IdempotencyKey(key), fingerprint);
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException(e);
    }
  }

  @Provide
  Arbitrary<List<Op>> operations() {
    Arbitrary<Op> op =
        Combinators.combine(
                Arbitraries.frequency(
                    Tuple.of(2, Kind.FUND),
                    Tuple.of(2, Kind.SPEND),
                    Tuple.of(2, Kind.REVERSE),
                    Tuple.of(4, Kind.PAY),
                    Tuple.of(4, Kind.CAPTURE),
                    Tuple.of(2, Kind.CANCEL),
                    Tuple.of(5, Kind.REFUND)),
                Arbitraries.integers().between(0, 1_000),
                Arbitraries.longs().between(1, 1_500),
                Arbitraries.of(true, false))
            .as(Op::new);
    return op.list().ofMinSize(10).ofMaxSize(40);
  }
}
