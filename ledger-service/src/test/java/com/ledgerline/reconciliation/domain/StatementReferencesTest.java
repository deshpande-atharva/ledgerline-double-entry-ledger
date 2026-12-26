package com.ledgerline.reconciliation.domain;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.LocalDate;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class StatementReferencesTest {

  @Test
  void depositAndPayoutReferencesRoundTrip() {
    LocalDate day = LocalDate.parse("2026-12-28");
    assertThat(StatementReferences.deposit("SIM-A", day)).isEqualTo("STL:SIM-A:20261228");
    assertThat(StatementReferences.parseDeposit("STL:SIM-A:20261228"))
        .hasValue(new StatementReferences.Deposit("SIM-A", day));
    UUID payout = UUID.randomUUID();
    assertThat(StatementReferences.parsePayout(StatementReferences.payout(payout)))
        .hasValue(payout);
  }

  @Test
  void malformedReferencesLeadNowhere() {
    assertThat(StatementReferences.parseDeposit("STL:SIM-A:20261332")).isEmpty();
    assertThat(StatementReferences.parseDeposit("STL:SIM A:20261228")).isEmpty();
    assertThat(StatementReferences.parseDeposit("STL::20261228")).isEmpty();
    assertThat(StatementReferences.parseDeposit("FEE")).isEmpty();
    assertThat(StatementReferences.parsePayout("PAYOUT:not-a-uuid")).isEmpty();
    assertThat(StatementReferences.parsePayout("PAYOUT:0B9F5F3E-7C1A-4C55-9E43-5A1C2B3D4E5F"))
        .isEmpty();
  }
}
