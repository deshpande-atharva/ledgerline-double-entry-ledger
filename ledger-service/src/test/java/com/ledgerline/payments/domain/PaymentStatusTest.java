package com.ledgerline.payments.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.io.IOException;
import java.net.URISyntaxException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.HashSet;
import java.util.Optional;
import java.util.Set;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Stream;
import org.junit.jupiter.api.Test;

class PaymentStatusTest {

  private static final Pattern MIGRATION = Pattern.compile("V(\\d+)__.*\\.sql");
  private static final Pattern TRANSITION =
      Pattern.compile("\\('(CARD|WALLET)',\\s*'([A-Z_]+)',\\s*'([A-Z_]+)'\\)");

  @Test
  void javaTransitionTableEqualsTheDatabaseTable() throws IOException {
    Set<String> database = new HashSet<>();
    String function = latestTransitionFunction();
    Matcher m = TRANSITION.matcher(function);
    while (m.find()) {
      database.add(m.group(1) + ":" + m.group(2) + ":" + m.group(3));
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

    assertThat(database).hasSize(31);
    assertThat(java).isEqualTo(database);
  }

  /**
   * The body of the last migration's definition of the transition function: later migrations
   * replace it, so the database applies the definition of the highest version.
   */
  private String latestTransitionFunction() throws IOException {
    Path directory;
    try {
      directory = Path.of(getClass().getResource("/db/migration").toURI());
    } catch (URISyntaxException e) {
      throw new IOException(e);
    }
    String latest = null;
    int latestVersion = -1;
    try (Stream<Path> files = Files.list(directory)) {
      for (Path file : files.toList()) {
        Matcher version = MIGRATION.matcher(file.getFileName().toString());
        if (!version.matches()) {
          continue;
        }
        String sql = Files.readString(file, StandardCharsets.UTF_8);
        int start = sql.indexOf("FUNCTION ledger.payment_transition_allowed");
        int number = Integer.parseInt(version.group(1));
        if (start >= 0 && number > latestVersion) {
          int bodyStart = sql.indexOf("$$", start);
          int bodyEnd = sql.indexOf("$$", bodyStart + 2);
          latest = sql.substring(bodyStart, bodyEnd);
          latestVersion = number;
        }
      }
    }
    assertThat(latest).as("a migration defines the transition function").isNotNull();
    return latest;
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
      if (op == PaymentOperation.FENCE || op == PaymentOperation.REFUND) {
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
          .isNotEqualTo(Optional.of(PaymentOperation.FENCE))
          .isNotEqualTo(Optional.of(PaymentOperation.REFUND));
    }
  }
}
