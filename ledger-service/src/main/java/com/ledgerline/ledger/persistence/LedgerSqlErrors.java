package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import java.sql.SQLException;
import java.util.Optional;
import java.util.Set;
import org.postgresql.util.PSQLException;
import org.postgresql.util.ServerErrorMessage;

/**
 * Maps database rejections that correspond to ledger rules onto ledger errors. Anything not
 * recognised is left for the caller to propagate unchanged.
 */
public final class LedgerSqlErrors {

  static final String TRANSACTION_SIDES_MISSING = "LL001";
  static final String TRANSACTION_UNBALANCED = "LL002";
  static final String TRANSACTION_TOO_FEW_ENTRIES = "LL003";
  static final String REVERSAL_NOT_REVERSIBLE = "LL040";
  static final String HOLD_TRANSITION_REJECTED = "LL060";
  static final String HOLD_ARCHIVE_REJECTED = "LL064";
  static final String PERIOD_NOT_FOUND = "LL070";
  static final String PERIOD_CLOSED = "LL071";
  static final String PERIOD_CLOSE_OUT_OF_ORDER = "LL073";
  static final String PERIOD_BEFORE_CLOSED = "LL074";
  static final String ADJUSTMENT_NOT_APPROVED = "LL170";
  private static final String CHECK_VIOLATION = "23514";
  private static final String UNIQUE_VIOLATION = "23505";
  private static final String EXCLUSION_VIOLATION = "23P01";
  private static final String FOREIGN_KEY_VIOLATION = "23503";

  /** Lock and serialization failures after which retrying the whole transaction can succeed. */
  public static final Set<String> TRANSIENT_SQL_STATES = Set.of("40P01", "40001", "55P03");

  private LedgerSqlErrors() {}

  /** The SQLSTATE of a transient database failure anywhere in the cause chain, if there is one. */
  public static Optional<String> transientSqlState(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof SQLException sql && TRANSIENT_SQL_STATES.contains(sql.getSQLState())) {
        return Optional.of(sql.getSQLState());
      }
    }
    return Optional.empty();
  }

  /**
   * A database rejection of a write by a constraint or a ledger trigger: the constraint name (or,
   * for a trigger, its SQLSTATE), the ledger rule it corresponds to if any, and whether the
   * application checks the rule first, so that the database firing means the application let a
   * violation through.
   */
  public record Rejection(
      String constraint, String sqlState, Optional<LedgerErrorCode> code, boolean backstop) {}

  /** Rules the application deliberately leaves to the database, which detects them first. */
  private static final Set<String> DETECTED_BY_DATABASE =
      Set.of(
          "accounts_ledger_code_key",
          "accounts_ledger_currency_system_role_key",
          "accounting_periods_no_overlap");

  /**
   * Classifies an integrity violation (SQLSTATE class 23) or a ledger trigger rejection (class LL)
   * anywhere in the cause chain. Other failures, including transient lock failures, are not
   * rejections.
   */
  public static Optional<Rejection> classify(Throwable e) {
    PSQLException psql = findCause(e);
    if (psql == null || psql.getSQLState() == null) {
      return Optional.empty();
    }
    String state = psql.getSQLState();
    if (!state.startsWith("23") && !state.startsWith("LL")) {
      return Optional.empty();
    }
    ServerErrorMessage server = psql.getServerErrorMessage();
    String constraint = server == null ? null : server.getConstraint();
    String label = constraint == null ? state : constraint;
    LedgerErrorCode code = codeFor(state, String.valueOf(constraint));
    return Optional.of(
        new Rejection(
            label, state, Optional.ofNullable(code), !DETECTED_BY_DATABASE.contains(label)));
  }

  /** The ledger error for a recognised rejection, keeping the database message as detail. */
  public static Optional<LedgerException> translate(RuntimeException e) {
    return classify(e).flatMap(r -> r.code().map(code -> new LedgerException(code, detail(e), e)));
  }

  private static LedgerErrorCode codeFor(String state, String constraint) {
    return switch (state) {
      case TRANSACTION_SIDES_MISSING, TRANSACTION_UNBALANCED -> LedgerErrorCode.UNBALANCED;
      case TRANSACTION_TOO_FEW_ENTRIES -> LedgerErrorCode.TOO_FEW_ENTRIES;
      case REVERSAL_NOT_REVERSIBLE -> LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE;
      case HOLD_TRANSITION_REJECTED, HOLD_ARCHIVE_REJECTED -> LedgerErrorCode.HOLD_NOT_AUTHORIZED;
      case PERIOD_NOT_FOUND -> LedgerErrorCode.PERIOD_NOT_FOUND;
      case PERIOD_CLOSED -> LedgerErrorCode.PERIOD_CLOSED;
      case PERIOD_CLOSE_OUT_OF_ORDER -> LedgerErrorCode.PERIOD_CLOSE_OUT_OF_ORDER;
      case PERIOD_BEFORE_CLOSED -> LedgerErrorCode.PERIOD_BEFORE_CLOSED_PERIOD;
      case ADJUSTMENT_NOT_APPROVED -> LedgerErrorCode.ADJUSTMENT_REQUIRES_APPROVAL;
      case EXCLUSION_VIOLATION ->
          "accounting_periods_no_overlap".equals(constraint)
              ? LedgerErrorCode.PERIOD_OVERLAP
              : null;
      case CHECK_VIOLATION ->
          switch (constraint) {
            case "account_balances_available_non_negative" ->
                LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE;
            case "holds_captured_within_authorized" -> LedgerErrorCode.CAPTURE_EXCEEDS_AUTHORIZED;
            case "holds_distinct_accounts" -> LedgerErrorCode.HOLD_ACCOUNTS_IDENTICAL;
            case "entries_amount_positive",
                "holds_authorized_amount_positive",
                "fx_conversions_amounts_positive" ->
                LedgerErrorCode.INVALID_AMOUNT;
            case "ledger_transactions_adjustment_reason" ->
                LedgerErrorCode.ADJUSTMENT_REASON_REQUIRED;
            case "ledger_transactions_adjustment_link", "ledger_transactions_not_self_linked" ->
                LedgerErrorCode.INVALID_TRANSACTION_LINK;
            case "accounting_periods_range_valid" -> LedgerErrorCode.INVALID_PERIOD;
            case "accounts_fx_position_allows_negative", "accounts_fee_revenue_kind" ->
                LedgerErrorCode.INVALID_SYSTEM_ROLE;
            case "fx_conversions_currencies_differ" -> LedgerErrorCode.FX_SAME_CURRENCY;
            case "fx_conversions_rate_valid" -> LedgerErrorCode.FX_INVALID_RATE;
            default -> null;
          };
      case UNIQUE_VIOLATION ->
          switch (constraint) {
            case "accounts_ledger_code_key" -> LedgerErrorCode.DUPLICATE_ACCOUNT_CODE;
            case "accounts_ledger_currency_system_role_key" ->
                LedgerErrorCode.DUPLICATE_SYSTEM_ROLE;
            case "ledger_transactions_reverses_key" -> LedgerErrorCode.TRANSACTION_ALREADY_REVERSED;
            default -> null;
          };
      case FOREIGN_KEY_VIOLATION ->
          "ledger_transactions_adjusts_fk".equals(constraint)
              ? LedgerErrorCode.TRANSACTION_NOT_FOUND
              : null;
      default -> null;
    };
  }

  private static String detail(Throwable e) {
    PSQLException psql = findCause(e);
    ServerErrorMessage server = psql.getServerErrorMessage();
    return server == null ? psql.getMessage() : server.getMessage();
  }

  private static PSQLException findCause(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof PSQLException psql) {
        return psql;
      }
    }
    return null;
  }
}
