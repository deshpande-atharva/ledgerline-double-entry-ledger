package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.catchThrowableOfType;

import ch.qos.logback.classic.Level;
import ch.qos.logback.classic.Logger;
import ch.qos.logback.classic.spi.ILoggingEvent;
import ch.qos.logback.core.read.ListAppender;
import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.ledger.application.DatabaseRejections;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.shared.money.CurrencyCode;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * Real database rejections, raised as the runtime role, go through the shared translation: a
 * backstop for a domain rule becomes its ledger error, is counted by constraint and logged once; a
 * violation with no domain meaning is returned unchanged but still counted; a rule the database is
 * meant to detect first is translated without being counted.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class DatabaseBackstopIT extends SpringIntegrationTest {

  @Autowired DatabaseRejections rejections;
  @Autowired MeterRegistry registry;
  @Autowired LedgerSetupService setup;
  @Autowired JdbcClient jdbc;

  private final ListAppender<ILoggingEvent> logs = new ListAppender<>();
  private Logger logger;
  private LedgerChart chart;

  @BeforeEach
  void setUp() {
    logger = (Logger) LoggerFactory.getLogger(DatabaseRejections.class);
    logs.start();
    logger.addAppender(logs);
    chart = setup.createLedger("backstop-" + UUID.randomUUID(), CurrencyCode.of("USD"));
  }

  @AfterEach
  void tearDown() {
    logger.detachAppender(logs);
  }

  @Test
  void mappedBackstopBecomesItsLedgerErrorAndIsCountedOnce() {
    double before = count("accounting_periods_range_valid", true);
    DataAccessException violation =
        violate(
            "INSERT INTO ledger.accounting_periods (id, ledger_id, starts_at, ends_at)"
                + " VALUES (:id, :ledger, '2031-02-01T00:00:00Z', '2031-01-01T00:00:00Z')");

    RuntimeException translated = rejections.translate(violation);
    rejections.translate(violation);

    assertThat(translated)
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.INVALID_PERIOD));
    assertThat(count("accounting_periods_range_valid", true)).isEqualTo(before + 1);
    assertThat(count("accounting_periods_range_valid", false)).isZero();
    assertThat(logs.list)
        .singleElement()
        .satisfies(event -> {
          assertThat(event.getLevel()).isEqualTo(Level.WARN);
          assertThat(event.getFormattedMessage())
              .contains("constraint=accounting_periods_range_valid")
              .contains("sqlState=23514")
              .contains("ledgerError=INVALID_PERIOD")
              .doesNotContain("2031")
              .doesNotContain(chart.ledger().id().value().toString());
        });
  }

  @Test
  void unmappedViolationIsReturnedUnchangedAndCounted() {
    double before = count("entries_account_fk", false);
    UUID transaction = UUID.randomUUID();
    DataAccessException violation =
        violate(
            "WITH t AS (INSERT INTO ledger.ledger_transactions (id, ledger_id, status,"
                + " effective_at, created_by_api_key_id)"
                + " VALUES ('"
                + transaction
                + "', :ledger, 'POSTED', now(), '00000000-0000-0000-0000-000000000000')"
                + " RETURNING id)"
                + " INSERT INTO ledger.entries (id, transaction_id, ledger_id, account_id, currency,"
                + " direction, amount_minor, status, effective_at, account_version)"
                + " SELECT :id, t.id, :ledger, gen_random_uuid(), 'USD', 'DEBIT', 1, 'POSTED',"
                + " now(), 1 FROM t");

    RuntimeException translated = rejections.translate(violation);

    assertThat(translated).isSameAs(violation);
    assertThat(count("entries_account_fk", false)).isEqualTo(before + 1);
    assertThat(count("entries_account_fk", true)).isZero();
    assertThat(logs.list)
        .singleElement()
        .extracting(ILoggingEvent::getFormattedMessage)
        .asString()
        .contains("ledgerError=none");
  }

  @Test
  void ruleTheDatabaseDetectsFirstIsTranslatedWithoutCounting() {
    double before = count("accounts_ledger_code_key", true);
    DataAccessException violation =
        violate(
            "INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance,"
                + " currency, allow_negative) VALUES (:id, :ledger, 'BANK_CASH', 'dup', 'ASSET',"
                + " 'DEBIT', 'USD', true)");

    RuntimeException translated = rejections.translate(violation);

    assertThat(translated)
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.DUPLICATE_ACCOUNT_CODE));
    assertThat(count("accounts_ledger_code_key", true)).isEqualTo(before);
    assertThat(count("accounts_ledger_code_key", false)).isZero();
    assertThat(logs.list).isEmpty();
  }

  private DataAccessException violate(String sql) {
    return catchThrowableOfType(
        DataAccessException.class,
        () ->
            jdbc.sql(sql)
                .param("id", UUID.randomUUID())
                .param("ledger", chart.ledger().id().value())
                .update());
  }

  private double count(String constraint, boolean mapped) {
    Counter counter =
        registry
            .find("ledger.database.backstop.rejections")
            .tag("constraint", constraint)
            .tag("mapped", Boolean.toString(mapped))
            .counter();
    return counter == null ? 0 : counter.count();
  }
}
