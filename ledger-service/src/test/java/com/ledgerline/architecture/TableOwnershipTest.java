package com.ledgerline.architecture;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeSet;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Stream;
import org.junit.jupiter.api.Test;

/**
 * Every table belongs to one module, and module code names only its own tables. Another module's
 * data is read through a read-only view that the owning module publishes. SQL in Java sources is
 * scanned for {@code ledger.<table>} references; a table assembled from string fragments would not
 * be seen, which is why repositories write their SQL as literal text blocks.
 */
class TableOwnershipTest {

  private static final Path MIGRATIONS = Path.of("src/main/resources/db/migration");
  private static final Path SOURCES = Path.of("src/main/java/com/ledgerline");

  private static final Pattern TABLE =
      Pattern.compile("CREATE TABLE (?:IF NOT EXISTS )?ledger\\.([a-z_]+)");
  private static final Pattern REFERENCE = Pattern.compile("\\bledger\\.([a-z_]+)\\b");

  private static final Map<String, String> OWNER =
      Map.ofEntries(
          Map.entry("schema_info", "ledger"),
          Map.entry("currencies", "ledger"),
          Map.entry("ledgers", "ledger"),
          Map.entry("accounts", "ledger"),
          Map.entry("account_balances", "ledger"),
          Map.entry("ledger_transactions", "ledger"),
          Map.entry("entries", "ledger"),
          Map.entry("holds", "ledger"),
          Map.entry("accounting_periods", "ledger"),
          Map.entry("period_closing_balances", "ledger"),
          Map.entry("fx_conversions", "ledger"),
          Map.entry("idempotency_keys", "ledger"),
          Map.entry("balance_rebuilds", "ledger"),
          Map.entry("api_keys", "security"),
          Map.entry("verification_runs", "verification"),
          Map.entry("merchants", "payments"),
          Map.entry("processor_integrations", "payments"),
          Map.entry("processors", "payments"),
          Map.entry("payment_intents", "payments"),
          Map.entry("payment_attempts", "payments"),
          Map.entry("payment_events", "payments"),
          Map.entry("payment_idempotency_keys", "payments"),
          Map.entry("payment_refunds", "payments"),
          Map.entry("processor_callbacks", "payments"),
          Map.entry("outbox_events", "outbox"),
          Map.entry("consumed_events", "consumer"),
          Map.entry("consumer_positions", "consumer"),
          Map.entry("parked_events", "consumer"),
          Map.entry("dead_letter_replays", "consumer"),
          Map.entry("merchant_activity", "activity"),
          Map.entry("projection_state", "activity"),
          Map.entry("projection_rebuilds", "activity"),
          Map.entry("webhook_endpoints", "webhooks"),
          Map.entry("webhook_secrets", "webhooks"),
          Map.entry("webhook_deliveries", "webhooks"),
          Map.entry("webhook_delivery_attempts", "webhooks"),
          Map.entry("webhook_idempotency_keys", "webhooks"),
          Map.entry("business_calendars", "settlement"),
          Map.entry("calendar_holidays", "settlement"),
          Map.entry("settlement_terms", "settlement"),
          Map.entry("processor_fee_schedules", "settlement"),
          Map.entry("settlement_batches", "settlement"),
          Map.entry("settlement_items", "settlement"),
          Map.entry("merchant_payout_settings", "payouts"),
          Map.entry("payouts", "payouts"),
          Map.entry("payout_items", "payouts"),
          Map.entry("payout_files", "payouts"),
          Map.entry("payout_events", "payouts"),
          Map.entry("payout_integrity_incidents", "payouts"));

  /**
   * Accepted exceptions, as file and table. The settlement reader (risk R-47) reads payment tables
   * until reconciliation replaces it. The verifier queries of payments and settlement predate the
   * rule and recompute their invariants from the raw ledger and payment tables.
   */
  private static final Set<String> ACCEPTED =
      Set.of(
          "settlement/persistence/SettlementBatchRepository.java ledger_transactions",
          "settlement/persistence/SettlementBatchRepository.java payment_intents",
          "settlement/persistence/SettlementBatchRepository.java payment_refunds",
          "settlement/persistence/SettlementBatchRepository.java processor_integrations",
          "settlement/persistence/SettlementConsistencyQueries.java accounts",
          "settlement/persistence/SettlementConsistencyQueries.java entries",
          "settlement/persistence/SettlementConsistencyQueries.java ledger_transactions",
          "settlement/persistence/SettlementConsistencyQueries.java payment_intents",
          "settlement/persistence/SettlementConsistencyQueries.java payment_refunds",
          "settlement/persistence/SettlementConsistencyQueries.java processors",
          "payments/persistence/PaymentConsistencyQueries.java entries",
          "payments/persistence/PaymentConsistencyQueries.java holds",
          "payments/persistence/PaymentConsistencyQueries.java ledger_transactions");

  @Test
  void everyTableHasAnOwningModule() {
    assertThat(new TreeSet<>(OWNER.keySet()))
        .as("tables created by migrations and owners declared here")
        .containsAll(migrationObjects(TABLE));
    assertThat(OWNER.keySet())
        .allSatisfy(table -> assertThat(migrationObjects(TABLE)).contains(table));
  }

  @Test
  void moduleCodeNamesOnlyItsOwnTablesOrPublishedViews() {
    Set<String> tables = migrationObjects(TABLE);
    List<String> violations = new ArrayList<>();
    for (Path file : javaSources()) {
      String relative = SOURCES.relativize(file).toString().replace('\\', '/');
      String module = relative.substring(0, relative.indexOf('/') < 0 ? 0 : relative.indexOf('/'));
      Matcher m = REFERENCE.matcher(read(file));
      Set<String> seen = new TreeSet<>();
      while (m.find()) {
        String name = m.group(1);
        if (!tables.contains(name) || !seen.add(name)) {
          continue;
        }
        String owner = OWNER.get(name);
        if (!module.equals(owner) && !ACCEPTED.contains(relative + " " + name)) {
          violations.add(relative + " reads " + name + " of module " + owner);
        }
      }
    }
    assertThat(violations).as("cross-module table reads").isEmpty();
  }

  @Test
  void acceptedExceptionsAreStillNeeded() {
    for (String accepted : ACCEPTED) {
      String[] parts = accepted.split(" ");
      assertThat(read(SOURCES.resolve(parts[0])))
          .as(accepted)
          .containsPattern("\\bledger\\." + parts[1] + "\\b");
    }
  }

  private static Set<String> migrationObjects(Pattern pattern) {
    Set<String> names = new TreeSet<>();
    try (Stream<Path> files = Files.list(MIGRATIONS)) {
      files
          .filter(p -> p.getFileName().toString().endsWith(".sql"))
          .forEach(p -> {
            Matcher m = pattern.matcher(read(p));
            while (m.find()) {
              names.add(m.group(1));
            }
          });
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
    return names;
  }

  private static List<Path> javaSources() {
    try (Stream<Path> files = Files.walk(SOURCES)) {
      return files.filter(p -> p.toString().endsWith(".java")).sorted().toList();
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }

  private static String read(Path file) {
    try {
      return Files.readString(file, StandardCharsets.UTF_8);
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }
}
