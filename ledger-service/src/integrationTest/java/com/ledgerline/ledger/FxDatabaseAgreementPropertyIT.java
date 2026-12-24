package com.ledgerline.ledger;

import static com.ledgerline.ledger.FxScenario.EUR;
import static com.ledgerline.ledger.FxScenario.JPY;
import static com.ledgerline.ledger.FxScenario.KWD;
import static com.ledgerline.ledger.FxScenario.USD;
import static com.ledgerline.ledger.RawLedgerSql.SYSTEM_PRINCIPAL;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.FxConversionService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxMath;
import com.ledgerline.ledger.domain.FxRate;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.math.BigDecimal;
import java.sql.Connection;
import java.sql.SQLException;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.Example;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.lifecycle.AfterContainer;
import net.jqwik.api.lifecycle.BeforeContainer;
import net.jqwik.api.statistics.Statistics;
import org.postgresql.util.PSQLException;
import org.springframework.context.ConfigurableApplicationContext;

/**
 * Agreement between the Java FX computation and the database's commit-time FX check, against the
 * real container: the service accepts a conversion exactly when the Java computation does and
 * stores what it computed, and a raw-SQL conversion commits with the Java amounts but is rejected
 * with either neighbouring target amount.
 */
class FxDatabaseAgreementPropertyIT extends PostgresTestSupport {

  static final int TRIES = 150;
  private static final Map<CurrencyCode, Integer> EXPONENTS =
      Map.of(USD, 2, EUR, 2, JPY, 0, KWD, 3);
  private static final List<CurrencyCode> CURRENCIES = List.of(USD, EUR, JPY, KWD);

  private static ConfigurableApplicationContext context;
  private static FxScenario serviceScenario;
  private static FxScenario rawScenario;
  private static long rawVersion = 1_000_000;

  record Case(CurrencyCode from, CurrencyCode to, long sourceMinor, FxRate rate) {}

  @BeforeContainer
  static void startApplicationContext() {
    context = startApplication();
    LedgerSetupService setup = context.getBean(LedgerSetupService.class);
    PostingService posting = context.getBean(PostingService.class);
    FxConversionService fx = context.getBean(FxConversionService.class);
    BalanceService balances = context.getBean(BalanceService.class);
    serviceScenario = new FxScenario(setup, posting, fx, balances);
    rawScenario = new FxScenario(setup, posting, fx, balances);
  }

  @AfterContainer
  static void stopApplicationContext() {
    if (context != null) {
      context.close();
    }
  }

  @Property(tries = TRIES)
  void serviceAcceptsExactlyWhatJavaComputes(@ForAll("cases") Case c) {
    FxMath.Amounts expected;
    try {
      expected = compute(c);
    } catch (LedgerException rejected) {
      Statistics.collect("java rejects " + rejected.code());
      assertThatThrownBy(() -> convertThroughService(c))
          .isInstanceOfSatisfying(
              LedgerException.class, e -> assertThat(e.code()).isEqualTo(rejected.code()));
      return;
    }
    Statistics.collect("java accepts");

    FxConversion stored = convertThroughService(c);

    assertThat(stored.targetAmount()).isEqualTo(Money.of(expected.targetMinor(), c.to()));
    assertThat(stored.unroundedTargetMinor()).isEqualByComparingTo(expected.unroundedTargetMinor());
    assertThat(stored.residualMinor()).isEqualByComparingTo(expected.residualMinor());
    assertThat(stored.rate()).isEqualByComparingTo(c.rate().value());
    assertThat(stored.roundingMode()).isEqualTo("HALF_EVEN");
  }

  @Property(tries = TRIES)
  void databaseAcceptsTheJavaResultAndRejectsItsNeighbours(@ForAll("cases") Case c)
      throws SQLException {
    FxMath.Amounts expected;
    try {
      expected = compute(c);
    } catch (LedgerException rejected) {
      Statistics.collect("skipped: java rejects " + rejected.code());
      return;
    }
    Statistics.collect("checked");
    long target = expected.targetMinor();
    BigDecimal unrounded = expected.unroundedTargetMinor();

    assertThatCode(() -> commitRaw(c, target, unrounded, expected.residualMinor()))
        .doesNotThrowAnyException();
    for (long neighbour : new long[] {target - 1, target + 1}) {
      if (neighbour <= 0) {
        continue;
      }
      BigDecimal residual = unrounded.subtract(BigDecimal.valueOf(neighbour));
      assertThatThrownBy(() -> commitRaw(c, neighbour, unrounded, residual))
          .isInstanceOfSatisfying(
              PSQLException.class, e -> assertThat(e.getSQLState()).isIn("LL084", "LL085"));
    }
  }

  @Example
  void halfUpRoundingOfATieIsRejected() {
    Case tie = new Case(USD, EUR, 1_000, FxRate.parse("1.0845"));

    assertThatThrownBy(
            () -> commitRaw(tie, 1_085, new BigDecimal("1084.5"), new BigDecimal("-0.5")))
        .isInstanceOfSatisfying(
            PSQLException.class,
            e -> {
              assertThat(e.getSQLState()).isEqualTo("LL085");
              assertThat(e.getMessage()).contains("HALF_EVEN");
            });
    assertThatCode(() -> commitRaw(tie, 1_084, new BigDecimal("1084.5"), new BigDecimal("0.5")))
        .doesNotThrowAnyException();
  }

  @Provide
  Arbitrary<Case> cases() {
    Arbitrary<List<CurrencyCode>> pair =
        Arbitraries.of(CURRENCIES).list().ofSize(2).uniqueElements();
    Arbitrary<Long> amount =
        Arbitraries.oneOf(
            Arbitraries.longs().between(1, 1_000),
            Arbitraries.longs().between(1, 10_000_000_000L),
            Arbitraries.longs().between(1, Long.MAX_VALUE / 1_000));
    Arbitrary<FxRate> rate =
        Combinators.combine(
                Arbitraries.longs().between(1, 999_999_999_999L),
                Arbitraries.integers().between(0, 12))
            .as((unscaled, scale) -> BigDecimal.valueOf(unscaled, scale))
            .filter(r -> r.compareTo(new BigDecimal("1e9")) < 0)
            .map(FxRate::new);
    return Combinators.combine(pair, amount, rate)
        .as((p, minor, r) -> new Case(p.get(0), p.get(1), minor, r));
  }

  private static FxMath.Amounts compute(Case c) {
    return FxMath.convert(
        c.sourceMinor(), EXPONENTS.get(c.from()), EXPONENTS.get(c.to()), c.rate());
  }

  private static FxConversion convertThroughService(Case c) {
    return serviceScenario.convert(
        serviceScenario.cash(c.from()),
        serviceScenario.wallet(c.to()),
        Money.of(c.sourceMinor(), c.from()),
        c.rate().toString());
  }

  private static void commitRaw(Case c, long target, BigDecimal unrounded, BigDecimal residual)
      throws SQLException {
    FxScenario s = rawScenario;
    UUID ledger = s.ledgerId().value();
    AccountId source = s.cash(c.from());
    AccountId destination = s.wallet(c.to());
    OffsetDateTime now = OffsetDateTime.now(ZoneOffset.UTC).truncatedTo(ChronoUnit.MICROS);
    try (Connection connection = connectAsOwner()) {
      connection.setAutoCommit(false);
      RawLedgerSql sql = new RawLedgerSql(connection);
      try {
        UUID txn = sql.transaction(ledger, "POSTED", "FX_CONVERSION", null, now);
        String from = c.from().toString();
        String to = c.to().toString();
        long amount = c.sourceMinor();
        sql.entry(txn, ledger, source.value(), from, "DEBIT", amount, "POSTED", ++rawVersion, now);
        sql.entry(
            txn,
            ledger,
            s.position(c.from()).value(),
            from,
            "CREDIT",
            amount,
            "POSTED",
            ++rawVersion,
            now);
        sql.entry(
            txn,
            ledger,
            s.position(c.to()).value(),
            to,
            "DEBIT",
            target,
            "POSTED",
            ++rawVersion,
            now);
        sql.entry(
            txn, ledger, destination.value(), to, "CREDIT", target, "POSTED", ++rawVersion, now);
        UUID conversion = UUID.randomUUID();
        sql.update(
            "INSERT INTO ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id,"
                + " target_account_id, source_currency, target_currency, source_amount_minor,"
                + " target_amount_minor, rate, unrounded_target_minor, rounding_mode,"
                + " residual_minor, rate_source, quote_reference, created_by_api_key_id)"
                + " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'HALF_EVEN', ?, 'desk', 'q', ?)",
            conversion,
            ledger,
            txn,
            source.value(),
            destination.value(),
            from,
            to,
            amount,
            target,
            c.rate().value(),
            unrounded,
            residual,
            SYSTEM_PRINCIPAL);
        sql.publish("fx_conversions", conversion, conversion, ledger);
        connection.commit();
      } catch (SQLException e) {
        connection.rollback();
        throw e;
      }
    }
  }
}
