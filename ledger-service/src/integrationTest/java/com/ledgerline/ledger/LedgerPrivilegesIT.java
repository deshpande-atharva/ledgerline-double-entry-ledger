package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.SpringIntegrationTest;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

/** Table privileges of the runtime role, exercised through the application datasource. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class LedgerPrivilegesIT extends SpringIntegrationTest {

  private static final String INSUFFICIENT_PRIVILEGE = "42501";

  @Autowired JdbcClient jdbc;

  @Test
  void runtimeRoleHasExactlyTheIntendedTablePrivileges() {
    Map<String, List<String>> grants = new TreeMap<>();
    jdbc.sql(
            "SELECT table_name, string_agg(privilege_type, ',' ORDER BY privilege_type) AS privs"
                + " FROM information_schema.role_table_grants"
                + " WHERE grantee = 'ledgerline_app' AND table_schema = 'ledger'"
                + " GROUP BY table_name")
        .query(rs -> {
          grants.put(rs.getString("table_name"), List.of(rs.getString("privs").split(",")));
        });

    assertThat(grants)
        .containsExactlyInAnyOrderEntriesOf(
            Map.ofEntries(
                Map.entry("account_balances", List.of("INSERT", "SELECT")),
                Map.entry("accounting_periods", List.of("INSERT", "SELECT")),
                Map.entry("accounts", List.of("INSERT", "SELECT")),
                Map.entry("balance_rebuilds", List.of("INSERT", "SELECT")),
                Map.entry("business_calendars", List.of("INSERT", "SELECT")),
                Map.entry("calendar_holidays", List.of("DELETE", "INSERT", "SELECT")),
                Map.entry("processor_fee_schedules", List.of("INSERT", "SELECT")),
                Map.entry("settlement_batches", List.of("INSERT", "SELECT")),
                Map.entry("settlement_items", List.of("INSERT", "SELECT")),
                Map.entry("settlement_terms", List.of("INSERT", "SELECT")),
                Map.entry("consumed_events", List.of("INSERT", "SELECT")),
                Map.entry("consumer_positions", List.of("INSERT", "SELECT")),
                Map.entry("dead_letter_replays", List.of("INSERT", "SELECT")),
                Map.entry("merchant_activity", List.of("DELETE", "INSERT", "SELECT")),
                Map.entry("outbox_events", List.of("INSERT", "SELECT")),
                Map.entry("parked_events", List.of("DELETE", "INSERT", "SELECT")),
                Map.entry("projection_rebuilds", List.of("INSERT", "SELECT")),
                Map.entry("projection_state", List.of("SELECT")),
                Map.entry("api_keys", List.of("INSERT", "SELECT")),
                Map.entry("currencies", List.of("SELECT")),
                Map.entry("entries", List.of("INSERT", "SELECT")),
                Map.entry("flyway_schema_history", List.of("SELECT")),
                Map.entry("fx_conversions", List.of("INSERT", "SELECT")),
                Map.entry("holds", List.of("INSERT", "SELECT")),
                Map.entry("idempotency_keys", List.of("INSERT", "SELECT")),
                Map.entry("ledger_transactions", List.of("INSERT", "SELECT")),
                Map.entry("ledgers", List.of("INSERT", "SELECT")),
                Map.entry("merchants", List.of("INSERT", "SELECT")),
                Map.entry("payment_attempts", List.of("INSERT", "SELECT")),
                Map.entry("payment_events", List.of("INSERT", "SELECT")),
                Map.entry("payment_idempotency_keys", List.of("INSERT", "SELECT")),
                Map.entry("payment_intents", List.of("INSERT", "SELECT")),
                Map.entry("payment_refunds", List.of("INSERT", "SELECT")),
                Map.entry("period_closing_balances", List.of("INSERT", "SELECT")),
                Map.entry("processor_callbacks", List.of("INSERT", "SELECT")),
                Map.entry("processors", List.of("INSERT", "SELECT")),
                Map.entry("processor_integrations", List.of("INSERT", "SELECT")),
                Map.entry("schema_info", List.of("INSERT", "SELECT")),
                Map.entry("verification_runs", List.of("INSERT", "SELECT")),
                Map.entry("webhook_deliveries", List.of("INSERT", "SELECT")),
                Map.entry("webhook_delivery_attempts", List.of("INSERT", "SELECT")),
                Map.entry("webhook_endpoints", List.of("INSERT", "SELECT")),
                Map.entry("webhook_idempotency_keys", List.of("INSERT", "SELECT")),
                Map.entry("webhook_secrets", List.of("INSERT", "SELECT")),
                Map.entry("merchant_payout_settings", List.of("INSERT", "SELECT")),
                Map.entry("payouts", List.of("INSERT", "SELECT")),
                Map.entry("payout_items", List.of("INSERT", "SELECT")),
                Map.entry("payout_files", List.of("INSERT", "SELECT")),
                Map.entry("payout_events", List.of("INSERT", "SELECT")),
                Map.entry("payout_integrity_incidents", List.of("INSERT", "SELECT")),
                Map.entry("transaction_entries_view", List.of("SELECT")),
                Map.entry("account_balances_view", List.of("SELECT")),
                Map.entry("merchants_view", List.of("SELECT")),
                Map.entry("merchant_payable_movements_view", List.of("SELECT")),
                Map.entry("settled_items_view", List.of("SELECT")),
                Map.entry("business_calendars_view", List.of("SELECT")),
                Map.entry("ledger_transactions_view", List.of("SELECT")),
                Map.entry("entries_view", List.of("SELECT")),
                Map.entry("holds_view", List.of("SELECT")),
                Map.entry("accounts_view", List.of("SELECT")),
                Map.entry("payment_intents_view", List.of("SELECT")),
                Map.entry("payment_refunds_view", List.of("SELECT")),
                Map.entry("processors_view", List.of("SELECT")),
                Map.entry("processor_integrations_view", List.of("SELECT")),
                Map.entry("calendar_holidays_view", List.of("SELECT")),
                Map.entry("reconciliation_settings", List.of("INSERT", "SELECT")),
                Map.entry("inbound_files", List.of("INSERT", "SELECT")),
                Map.entry("settlement_report_lines", List.of("INSERT", "SELECT")),
                Map.entry("payout_status_lines", List.of("INSERT", "SELECT")),
                Map.entry("bank_statement_lines", List.of("INSERT", "SELECT")),
                Map.entry("bank_statement_line_subjects", List.of("INSERT", "SELECT")),
                Map.entry("reconciliation_breaks", List.of("INSERT", "SELECT")),
                Map.entry("reconciliation_expectations", List.of("INSERT", "SELECT")),
                Map.entry("reconciliation_events", List.of("INSERT", "SELECT")),
                Map.entry("settlement_batches_view", List.of("SELECT")),
                Map.entry("settlement_items_view", List.of("SELECT")),
                Map.entry("processor_operation_keys_view", List.of("SELECT")),
                Map.entry("payouts_view", List.of("SELECT")),
                Map.entry("payout_files_view", List.of("SELECT")),
                Map.entry("settlement_deposits_view", List.of("SELECT")),
                Map.entry("cleared_payouts_view", List.of("SELECT")),
                Map.entry("reconciliation_settings_view", List.of("SELECT")),
                Map.entry("reconciliation_match_candidates", List.of("INSERT", "SELECT")),
                Map.entry("approval_requests", List.of("INSERT", "SELECT")),
                Map.entry("approval_events", List.of("INSERT", "SELECT")),
                Map.entry("approval_policy", List.of("SELECT")),
                Map.entry("adjustment_thresholds", List.of("SELECT")),
                Map.entry("adjustment_thresholds_view", List.of("SELECT")),
                Map.entry("approval_requests_view", List.of("SELECT")),
                Map.entry("approval_policy_view", List.of("SELECT")),
                Map.entry("approved_resolutions_view", List.of("SELECT"))));
  }

  @Test
  void runtimeRoleMayUpdateOnlyTheIntendedColumns() {
    Map<String, List<String>> updatable = new TreeMap<>();
    jdbc.sql(
            "SELECT table_name, string_agg(column_name, ',' ORDER BY column_name) AS cols"
                + " FROM information_schema.column_privileges"
                + " WHERE grantee = 'ledgerline_app' AND table_schema = 'ledger'"
                + " AND privilege_type = 'UPDATE'"
                + " GROUP BY table_name")
        .query(rs -> {
          updatable.put(rs.getString("table_name"), List.of(rs.getString("cols").split(",")));
        });

    assertThat(updatable)
        .containsExactlyInAnyOrderEntriesOf(
            Map.ofEntries(
                Map.entry(
                    "accounting_periods", List.of("closed_at", "closed_by_api_key_id", "status")),
                Map.entry(
                    "outbox_events", List.of("last_error", "publish_attempts", "published_at")),
                Map.entry("consumer_positions", List.of("last_version", "updated_at")),
                Map.entry(
                    "projection_state",
                    List.of("active_version", "building_version", "updated_at")),
                Map.entry("projection_rebuilds", List.of("finished_at", "status")),
                Map.entry(
                    "payment_attempts",
                    List.of("completed_at", "error_class", "http_status", "latency_ms", "outcome")),
                Map.entry(
                    "payment_intents",
                    List.of(
                        "authorization_expires_at",
                        "capture_transaction_id",
                        "captured_amount_minor",
                        "failure_code",
                        "fee_account_id",
                        "fee_minor",
                        "fee_transaction_id",
                        "fence_state",
                        "hold_id",
                        "next_resolution_at",
                        "processor_id",
                        "processor_reference",
                        "status",
                        "updated_at",
                        "version")),
                Map.entry(
                    "holds",
                    List.of(
                        "capture_transaction_id",
                        "captured_amount_minor",
                        "closed_at",
                        "closed_by_api_key_id",
                        "state")),
                Map.entry(
                    "account_balances",
                    List.of(
                        "pending_credits",
                        "pending_debits",
                        "posted_credits",
                        "posted_debits",
                        "updated_at",
                        "version")),
                Map.entry(
                    "processor_callbacks",
                    List.of(
                        "attempt_id",
                        "next_retry_at",
                        "note",
                        "payment_id",
                        "processed_at",
                        "processing_attempts",
                        "processor_id",
                        "status")),
                Map.entry(
                    "payment_refunds",
                    List.of(
                        "completed_at",
                        "next_resolution_at",
                        "refund_transaction_id",
                        "status",
                        "updated_at")),
                Map.entry(
                    "webhook_endpoints",
                    List.of(
                        "disabled_reason",
                        "enabled_events",
                        "status",
                        "updated_at",
                        "updated_by_api_key_id",
                        "url")),
                Map.entry("webhook_secrets", List.of("retires_at", "status")),
                Map.entry(
                    "merchant_payout_settings",
                    List.of(
                        "calendar_code",
                        "destination_invalidated_at",
                        "destination_invalidated_by_payout_id",
                        "destination_last4",
                        "destination_status",
                        "destination_token",
                        "minimum_payout_minor",
                        "payout_lag_business_days",
                        "payouts_enabled",
                        "schedule",
                        "updated_at",
                        "updated_by_api_key_id",
                        "wallet_hold_business_days",
                        "weekly_day")),
                Map.entry(
                    "payout_integrity_incidents",
                    List.of("resolution_note", "resolved_at", "resolved_by_api_key_id")),
                Map.entry(
                    "payouts",
                    List.of(
                        "canceled_at",
                        "outcome_by_api_key_id",
                        "paid_at",
                        "payout_file_id",
                        "return_reason",
                        "returned_at",
                        "reversal_transaction_id",
                        "status",
                        "submitted_at")),
                Map.entry("payout_items", List.of("active", "deactivated_at")),
                Map.entry(
                    "reconciliation_settings",
                    List.of(
                        "require_reconciled_settlement", "updated_at", "updated_by_api_key_id")),
                Map.entry(
                    "inbound_files",
                    List.of(
                        "business_date",
                        "closing_balance_minor",
                        "currency",
                        "format_version",
                        "line_count",
                        "opening_balance_minor",
                        "parsed_at",
                        "payout_file_id",
                        "reconciled_at",
                        "reference",
                        "reject_detail",
                        "reject_reason",
                        "rejected_at",
                        "status",
                        "total_minor")),
                Map.entry(
                    "settlement_report_lines",
                    List.of(
                        "classification", "classified_at", "matched_item_id", "rule_set_version")),
                Map.entry(
                    "payout_status_lines",
                    List.of("classification", "classified_at", "rule_set_version")),
                Map.entry(
                    "bank_statement_lines",
                    List.of(
                        "classification",
                        "classified_at",
                        "late",
                        "manual_approval_id",
                        "matched_batch_id",
                        "matched_payout_id",
                        "rule_set_version",
                        "transaction_id")),
                Map.entry(
                    "reconciliation_breaks",
                    List.of(
                        "adjustment_transaction_id",
                        "approval_request_id",
                        "resolution",
                        "resolution_note",
                        "resolved_at",
                        "resolved_by_api_key_id",
                        "status")),
                Map.entry(
                    "reconciliation_expectations", List.of("break_id", "status", "updated_at")),
                Map.entry(
                    "approval_requests",
                    List.of(
                        "decided_at",
                        "decided_by_api_key_id",
                        "decision_note",
                        "executed_at",
                        "executed_match_id",
                        "executed_transaction_id",
                        "status")),
                Map.entry(
                    "settlement_terms",
                    List.of(
                        "calendar_code",
                        "cutoff_local_time",
                        "settlement_lag_business_days",
                        "updated_at",
                        "updated_by_api_key_id")),
                Map.entry(
                    "processor_fee_schedules",
                    List.of(
                        "fee_bps",
                        "fee_fixed_minor",
                        "refund_fee_policy",
                        "updated_at",
                        "updated_by_api_key_id")),
                Map.entry(
                    "settlement_batches",
                    List.of(
                        "closed_at",
                        "closed_by_api_key_id",
                        "fee_minor",
                        "gross_minor",
                        "item_count",
                        "net_minor",
                        "settlement_transaction_id",
                        "status")),
                Map.entry(
                    "webhook_deliveries",
                    List.of(
                        "attempt_count",
                        "completed_at",
                        "cycle_attempts",
                        "last_error_class",
                        "last_http_status",
                        "lease_id",
                        "lease_until",
                        "max_attempts",
                        "next_attempt_at",
                        "redeliveries",
                        "status")),
                Map.entry(
                    "webhook_delivery_attempts",
                    List.of(
                        "error_class",
                        "finished_at",
                        "http_status",
                        "latency_ms",
                        "response_excerpt")),
                Map.entry(
                    "webhook_idempotency_keys",
                    List.of(
                        "completed_at",
                        "resource_id",
                        "response_body",
                        "response_location",
                        "response_status")),
                Map.entry(
                    "idempotency_keys",
                    List.of(
                        "completed_at",
                        "resource_id",
                        "resource_type",
                        "response_body",
                        "response_location",
                        "response_status",
                        "transaction_id"))));
  }

  @Test
  void runtimeRoleHasExactlyTheJobRepositoryPrivilegesInTheBatchSchema() {
    Map<String, List<String>> grants = new TreeMap<>();
    jdbc.sql(
            "SELECT table_name, string_agg(privilege_type, ',' ORDER BY privilege_type) AS privs"
                + " FROM information_schema.role_table_grants"
                + " WHERE grantee = 'ledgerline_app' AND table_schema = 'batch'"
                + " GROUP BY table_name")
        .query(rs -> {
          grants.put(rs.getString("table_name"), List.of(rs.getString("privs").split(",")));
        });
    List<String> sequences =
        jdbc.sql(
                "SELECT object_name || ':' || privilege_type FROM information_schema.usage_privileges"
                    + " WHERE grantee = 'ledgerline_app' AND object_schema = 'batch'"
                    + " AND object_type = 'SEQUENCE'")
            .query(String.class)
            .list();

    assertThat(grants)
        .containsExactlyInAnyOrderEntriesOf(
            Map.ofEntries(
                Map.entry("batch_job_instance", List.of("INSERT", "SELECT")),
                Map.entry("batch_job_execution_params", List.of("INSERT", "SELECT")),
                Map.entry("batch_job_execution", List.of("INSERT", "SELECT", "UPDATE")),
                Map.entry("batch_job_execution_context", List.of("INSERT", "SELECT", "UPDATE")),
                Map.entry("batch_step_execution", List.of("INSERT", "SELECT", "UPDATE")),
                Map.entry("batch_step_execution_context", List.of("INSERT", "SELECT", "UPDATE"))));
    assertThat(sequences)
        .containsExactlyInAnyOrder(
            "batch_job_instance_seq:USAGE",
            "batch_job_execution_seq:USAGE",
            "batch_step_execution_seq:USAGE");
  }

  @Test
  void runtimeRoleMayExecuteOnlyTheIntendedFunctions() {
    List<String> executable =
        jdbc.sql(
                "SELECT p.oid::regprocedure::text FROM pg_proc p"
                    + " JOIN pg_namespace n ON n.oid = p.pronamespace"
                    + " WHERE n.nspname = 'ledger'"
                    + " AND has_function_privilege('ledgerline_app', p.oid, 'EXECUTE')"
                    + " AND p.prokind = 'f'"
                    + " AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid"
                    + "   AND d.deptype = 'e')")
            .query(String.class)
            .list();

    assertThat(executable)
        .containsExactlyInAnyOrder(
            "archive_hold_authorization(uuid)",
            "check_fx_conversion(uuid)",
            "check_hold(uuid)",
            "check_hold_transaction(uuid)",
            "check_payment(uuid)",
            "check_payment_transaction(uuid)",
            "check_reversal(uuid)",
            "check_settlement_batch(uuid)",
            "check_settlement_transaction(uuid)",
            "check_payout(uuid)",
            "check_payout_transaction(uuid)",
            "check_payout_file(uuid)",
            "check_bank_transaction(uuid)",
            "is_business_day(text,date)",
            "next_business_day_on_or_after(text,date)",
            "add_business_days(text,date,integer)",
            "adjustment_threshold_at(uuid,character,timestamp with time zone)",
            "lock_period_administration(uuid)",
            "lock_period_gate(uuid,boolean)",
            "payment_transition_allowed(text,text,text)",
            "webhook_delivery_transition_allowed(text,text)",
            "webhook_event_types()");
  }

  @Test
  void runtimeRoleCanInsertIntoEveryLedgerTableAndUpdateBalances() throws SQLException {
    try (Connection connection = dataSource.getConnection()) {
      connection.setAutoCommit(false);
      RawLedgerSql sql = new RawLedgerSql(connection);
      UUID ledger = sql.ledger("USD");
      UUID cash = sql.account(ledger, "CASH", "USD", "DEBIT", true);
      UUID wallet = sql.account(ledger, "WALLET", "USD", "CREDIT", false);
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cash, "USD", "DEBIT", 250, "POSTED", 1);
      sql.entry(txn, ledger, wallet, "USD", "CREDIT", 250, "POSTED", 1);
      int updated =
          sql.update(
              "UPDATE ledger.account_balances SET posted_credits = 250, version = 1"
                  + " WHERE account_id = ?",
              wallet);

      assertThat(updated).isEqualTo(1);
      assertThatCode(connection::commit).doesNotThrowAnyException();
    }
  }

  @ParameterizedTest
  @ValueSource(
      strings = {
        "UPDATE ledger.entries SET amount_minor = amount_minor",
        "DELETE FROM ledger.entries",
        "TRUNCATE ledger.entries",
        "UPDATE ledger.ledger_transactions SET description = description",
        "DELETE FROM ledger.ledger_transactions",
        "UPDATE ledger.accounts SET name = name",
        "DELETE FROM ledger.accounts",
        "UPDATE ledger.ledgers SET name = name",
        "DELETE FROM ledger.ledgers",
        "DELETE FROM ledger.account_balances",
        "TRUNCATE ledger.account_balances",
        "INSERT INTO ledger.currencies (code, minor_unit_exponent, name) VALUES ('XTS', 2, 'Test')",
        "UPDATE ledger.currencies SET name = name",
        "INSERT INTO ledger.flyway_schema_history (installed_rank, description, type, script,"
            + " installed_by, execution_time, success) VALUES (999, 'x', 'SQL', 'x', 'x', 0, true)",
        "UPDATE ledger.account_balances SET allow_negative = true",
        "UPDATE ledger.account_balances SET normal_balance = 'DEBIT'",
        "UPDATE ledger.account_balances SET account_id = account_id",
        "UPDATE ledger.idempotency_keys SET request_fingerprint = request_fingerprint",
        "UPDATE ledger.idempotency_keys SET ledger_id = ledger_id",
        "DELETE FROM ledger.idempotency_keys",
        "TRUNCATE ledger.idempotency_keys",
        "UPDATE ledger.api_keys SET revoked_at = now()",
        "UPDATE ledger.api_keys SET scopes = scopes",
        "DELETE FROM ledger.api_keys",
        "UPDATE ledger.verification_runs SET status = status",
        "DELETE FROM ledger.verification_runs",
        "UPDATE ledger.merchants SET fee_bps = fee_bps",
        "DELETE FROM ledger.merchants",
        "UPDATE ledger.processors SET priority = priority",
        "UPDATE ledger.processors SET integration_id = integration_id",
        "DELETE FROM ledger.processors",
        "UPDATE ledger.processor_integrations SET base_url = base_url",
        "UPDATE ledger.processor_integrations SET enabled = enabled",
        "DELETE FROM ledger.processor_integrations",
        "UPDATE ledger.payment_intents SET amount_minor = amount_minor",
        "UPDATE ledger.payment_intents SET merchant_id = merchant_id",
        "DELETE FROM ledger.payment_intents",
        "TRUNCATE ledger.payment_intents",
        "UPDATE ledger.payment_attempts SET processor_idempotency_key = processor_idempotency_key",
        "DELETE FROM ledger.payment_attempts",
        "UPDATE ledger.payment_events SET to_status = to_status",
        "DELETE FROM ledger.payment_events",
        "UPDATE ledger.payment_idempotency_keys SET request_fingerprint = request_fingerprint",
        "DELETE FROM ledger.payment_idempotency_keys",
        "UPDATE ledger.payment_refunds SET amount_minor = amount_minor",
        "UPDATE ledger.payment_refunds SET reason = reason",
        "DELETE FROM ledger.payment_refunds",
        "UPDATE ledger.processor_callbacks SET raw_body = raw_body",
        "UPDATE ledger.processor_callbacks SET processor_event_id = processor_event_id",
        "DELETE FROM ledger.processor_callbacks",
        "UPDATE ledger.balance_rebuilds SET mode = mode",
        "DELETE FROM ledger.balance_rebuilds",
        "UPDATE ledger.webhook_endpoints SET merchant_id = merchant_id",
        "UPDATE ledger.webhook_endpoints SET ledger_id = ledger_id",
        "DELETE FROM ledger.webhook_endpoints",
        "UPDATE ledger.webhook_secrets SET secret_ciphertext = secret_ciphertext",
        "UPDATE ledger.webhook_secrets SET key_id = key_id",
        "DELETE FROM ledger.webhook_secrets",
        "UPDATE ledger.webhook_deliveries SET payload = payload",
        "UPDATE ledger.webhook_deliveries SET event_id = event_id",
        "UPDATE ledger.webhook_deliveries SET endpoint_id = endpoint_id",
        "DELETE FROM ledger.webhook_deliveries",
        "TRUNCATE ledger.webhook_deliveries",
        "UPDATE ledger.webhook_delivery_attempts SET attempt_no = attempt_no",
        "UPDATE ledger.webhook_delivery_attempts SET signed_with = signed_with",
        "DELETE FROM ledger.webhook_delivery_attempts",
        "UPDATE ledger.webhook_idempotency_keys SET request_fingerprint = request_fingerprint",
        "DELETE FROM ledger.webhook_idempotency_keys",
        "DROP TRIGGER entries_immutable ON ledger.entries",
        "ALTER TABLE ledger.entries DISABLE TRIGGER ALL"
      })
  void runtimeRoleIsDeniedMutationOfHistoryAndReferenceData(String statement) throws SQLException {
    try (Connection connection = dataSource.getConnection();
        var sql = connection.createStatement()) {
      assertThatThrownBy(() -> sql.execute(statement))
          .isInstanceOfSatisfying(
              SQLException.class,
              e -> assertThat(e.getSQLState()).isEqualTo(INSUFFICIENT_PRIVILEGE));
    }
  }
}
