package com.ledgerline.payments.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.io.IOException;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.HashSet;
import java.util.Optional;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

class PaymentStatusTest {

  private static final Pattern TRANSITION =
      Pattern.compile("\\('(CARD|WALLET)',\\s*'([A-Z_]+)',\\s*'([A-Z_]+)'\\)");

  @Test
  void javaTransitionTableEqualsTheDatabaseTable() throws IOException {
    Set<String> database = new HashSet<>();
    try (InputStream in = getClass().getResourceAsStream("/db/migration/V15__payments.sql")) {
      String sql = new String(in.readAllBytes(), StandardCharsets.UTF_8);
      String function =
          sql.substring(
              sql.indexOf("CREATE FUNCTION ledger.payment_transition_allowed"),
              sql.indexOf("CREATE FUNCTION ledger.guard_payment_intent"));
      Matcher m = TRANSITION.matcher(function);
      while (m.find()) {
        database.add(m.group(1) + ":" + m.group(2) + ":" + m.group(3));
      }
    }
    Set<String> java = new HashSet<>();
    for (PaymentMethod method : PaymentMethod.values()) {
      for (PaymentStatus from : PaymentStatus.values()) {
        for (PaymentStatus to : PaymentStatus.values()) {
          if (from.canMoveTo(method, to)) {
            java.add(method + ":" + from + ":" + to);
          }
        }
      }
    }

    assertThat(database).hasSize(25);
    assertThat(java).isEqualTo(database);
  }

  @Test
  void terminalStatesHaveNoWayOut() {
    for (PaymentStatus status : PaymentStatus.values()) {
      if (!status.terminal()) {
        continue;
      }
      for (PaymentMethod method : PaymentMethod.values()) {
        for (PaymentStatus to : PaymentStatus.values()) {
          assertThat(status.canMoveTo(method, to)).as(status + " -> " + to).isFalse();
        }
      }
    }
  }

  @Test
  void unknownStatesNeverMoveToAnotherInFlightOperation() {
    for (PaymentStatus status : PaymentStatus.values()) {
      if (!status.unknown()) {
        continue;
      }
      for (PaymentStatus to : PaymentStatus.values()) {
        if (to.inFlight()) {
          assertThat(status.canMoveTo(PaymentMethod.CARD, to)).as(status + " -> " + to).isFalse();
        }
      }
    }
  }

  @Test
  void walletPaymentsNeverPassThroughInFlightOrUnknownStates() {
    for (PaymentStatus from : PaymentStatus.values()) {
      for (PaymentStatus to : PaymentStatus.values()) {
        if (from.canMoveTo(PaymentMethod.WALLET, to)) {
          assertThat(from.inFlight() || from.unknown() || to.inFlight() || to.unknown()).isFalse();
        }
      }
    }
  }

  @Test
  void eachOperationHasItsOwnInFlightAndUnknownState() {
    for (PaymentOperation op : PaymentOperation.values()) {
      if (op == PaymentOperation.FENCE) {
        assertThat(op.changesStatus()).isFalse();
        assertThatThrownBy(op::inFlight).isInstanceOf(IllegalStateException.class);
        assertThatThrownBy(op::unknown).isInstanceOf(IllegalStateException.class);
        continue;
      }
      assertThat(op.changesStatus()).isTrue();
      assertThat(op.inFlight().inFlight()).isTrue();
      assertThat(op.unknown().unknown()).isTrue();
      assertThat(PaymentOperation.pendingIn(op.inFlight())).contains(op);
      assertThat(PaymentOperation.pendingIn(op.unknown())).contains(op);
    }
    assertThat(PaymentOperation.pendingIn(PaymentStatus.AUTHORIZED)).isEmpty();
    for (PaymentStatus status : PaymentStatus.values()) {
      assertThat(PaymentOperation.pendingIn(status))
          .isNotEqualTo(Optional.of(PaymentOperation.FENCE));
    }
  }
}
