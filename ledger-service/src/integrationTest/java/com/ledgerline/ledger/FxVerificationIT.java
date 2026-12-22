package com.ledgerline.ledger;

import static com.ledgerline.ledger.FxScenario.EUR;
import static com.ledgerline.ledger.FxScenario.USD;
import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.FxConversionService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

/**
 * Each FX check in the verifier detects its own kind of tampering: the database triggers that would
 * reject the change are disabled for that one statement.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class FxVerificationIT extends SpringIntegrationTest {

  private static final List<String> ENTRY_TRIGGERS =
      List.of(
          "entries entries_immutable",
          "entries entries_transaction_balanced",
          "entries entries_linked_transaction_consistent");
  private static final List<String> RECORD_TRIGGERS =
      List.of(
          "fx_conversions fx_conversions_append_only",
          "fx_conversions fx_conversions_consistent_with_transaction");

  @Autowired LedgerSetupService setup;
  @Autowired PostingService posting;
  @Autowired FxConversionService fx;
  @Autowired BalanceService balances;
  @Autowired VerificationService verification;

  private FxScenario s;

  @BeforeEach
  void scenario() {
    s = new FxScenario(setup, posting, fx, balances);
    s.fund(USD, 10_000);
  }

  @Test
  void consistentConversionsVerifyClean() {
    s.convert(USD, EUR, 1_000, "1.0845");
    s.convert(USD, EUR, 1_000, "1.0835");

    assertThat(verify().violations()).isEmpty();
  }

  @Test
  void conversionWithoutItsRecordIsReported() throws SQLException {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0845");

    tamper(RECORD_TRIGGERS, "DELETE FROM ledger.fx_conversions WHERE id = ?", c.id().value());

    assertReported("RECORD_MISSING", c.transactionId().value());
  }

  @Test
  void recordOnATransactionOfAnotherKindIsReported() throws SQLException {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0845");

    tamper(
        List.of("ledger_transactions ledger_transactions_immutable"),
        "UPDATE ledger.ledger_transactions SET kind = 'STANDARD' WHERE id = ?",
        c.transactionId().value());

    assertReported("RECORD_FOR_OTHER_KIND", c.transactionId().value());
  }

  @Test
  void conversionWhosePositionAccountLostItsRoleIsReported() throws SQLException {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0845");

    tamper(
        List.of("accounts accounts_system_role_immutable"),
        "UPDATE ledger.accounts SET system_role = NULL WHERE id = ?",
        s.position(EUR).value());

    assertReported("POSITION_ACCOUNT_MISSING", c.transactionId().value());
  }

  @Test
  void legsNoLongerMatchingTheRecordAreReported() throws SQLException {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0845");

    tamper(
        ENTRY_TRIGGERS,
        "UPDATE ledger.entries SET amount_minor = 1085 WHERE transaction_id = ? AND currency = 'EUR'",
        c.transactionId().value());

    assertReported("LEGS_MISMATCH", c.transactionId().value());
  }

  @Test
  void unroundedTargetThatIsNotTheExactProductIsReported() throws SQLException {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0845");

    tamper(
        RECORD_TRIGGERS,
        "UPDATE ledger.fx_conversions SET unrounded_target_minor = 1084.4, residual_minor = 0.4"
            + " WHERE id = ?",
        c.id().value());

    assertReported("UNROUNDED_MISMATCH", c.transactionId().value());
  }

  @Test
  void residualThatDoesNotAccountForTheRoundingIsReported() throws SQLException {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0845");

    tamper(
        RECORD_TRIGGERS,
        "UPDATE ledger.fx_conversions SET residual_minor = 0.4 WHERE id = ?",
        c.id().value());

    assertReported("RESIDUAL_MISMATCH", c.transactionId().value());
  }

  @Test
  void roundingThatIsNotHalfEvenIsReported() throws SQLException {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0853");
    assertThat(c.targetAmount().amountMinor()).isEqualTo(1_085);

    tamper(
        RECORD_TRIGGERS,
        "UPDATE ledger.fx_conversions SET rate = 1.0855, unrounded_target_minor = 1085.5,"
            + " residual_minor = 0.5 WHERE id = ?",
        c.id().value());

    assertReported("NOT_HALF_EVEN", c.transactionId().value());
  }

  private VerificationRun verify() {
    return verification.run(s.ledgerId(), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private void assertReported(String reason, UUID transactionId) {
    VerificationRun run = verify();
    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo("INV-13");
          assertThat(v.check()).isEqualTo("fx_conversion_consistent");
          assertThat(v.detail())
              .containsEntry("reason", reason)
              .containsEntry("transactionId", transactionId.toString());
        });
  }

  private static void tamper(List<String> triggers, String sql, Object... params)
      throws SQLException {
    try (Connection owner = connectAsOwner()) {
      owner.setAutoCommit(false);
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        execute(owner, "ALTER TABLE ledger." + parts[0] + " DISABLE TRIGGER " + parts[1]);
      }
      try (PreparedStatement statement = owner.prepareStatement(sql)) {
        for (int i = 0; i < params.length; i++) {
          statement.setObject(i + 1, params[i]);
        }
        assertThat(statement.executeUpdate()).isPositive();
      }
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        execute(owner, "ALTER TABLE ledger." + parts[0] + " ENABLE TRIGGER " + parts[1]);
      }
      owner.commit();
    }
  }

  private static void execute(Connection connection, String sql) throws SQLException {
    try (var statement = connection.createStatement()) {
      statement.execute(sql);
    }
  }
}
