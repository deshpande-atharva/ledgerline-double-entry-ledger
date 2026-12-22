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
  static final String PERIOD_NOT_FOUND = "LL070";
  static final String PERIOD_CLOSED = "LL071";
  static final String PERIOD_CLOSE_OUT_OF_ORDER = "LL073";
  static final String PERIOD_BEFORE_CLOSED = "LL074";
  private static final String CHECK_VIOLATION = "23514";
  private static final String UNIQUE_VIOLATION = "23505";
  private static final String EXCLUSION_VIOLATION = "23P01";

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

  public static Optional<LedgerException> translate(RuntimeException e) {
    PSQLException psql = findCause(e);
    if (psql == null || psql.getSQLState() == null) {
      return Optional.empty();
    }
    ServerErrorMessage server = psql.getServerErrorMessage();
    String constraint = server == null ? null : server.getConstraint();
    String detail = server == null ? psql.getMessage() : server.getMessage();
    LedgerErrorCode code =
        switch (psql.getSQLState()) {
          case TRANSACTION_SIDES_MISSING, TRANSACTION_UNBALANCED -> LedgerErrorCode.UNBALANCED;
          case TRANSACTION_TOO_FEW_ENTRIES -> LedgerErrorCode.TOO_FEW_ENTRIES;
          case REVERSAL_NOT_REVERSIBLE -> LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE;
          case HOLD_TRANSITION_REJECTED -> LedgerErrorCode.HOLD_NOT_AUTHORIZED;
          case PERIOD_NOT_FOUND -> LedgerErrorCode.PERIOD_NOT_FOUND;
          case PERIOD_CLOSED -> LedgerErrorCode.PERIOD_CLOSED;
          case PERIOD_CLOSE_OUT_OF_ORDER -> LedgerErrorCode.PERIOD_CLOSE_OUT_OF_ORDER;
          case PERIOD_BEFORE_CLOSED -> LedgerErrorCode.PERIOD_BEFORE_CLOSED_PERIOD;
          case EXCLUSION_VIOLATION ->
              "accounting_periods_no_overlap".equals(constraint)
                  ? LedgerErrorCode.PERIOD_OVERLAP
                  : null;
          case CHECK_VIOLATION ->
              "account_balances_available_non_negative".equals(constraint)
                  ? LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE
                  : null;
          case UNIQUE_VIOLATION ->
              switch (String.valueOf(constraint)) {
                case "accounts_ledger_code_key" -> LedgerErrorCode.DUPLICATE_ACCOUNT_CODE;
                case "ledger_transactions_reverses_key" ->
                    LedgerErrorCode.TRANSACTION_ALREADY_REVERSED;
                default -> null;
              };
          default -> null;
        };
    return code == null ? Optional.empty() : Optional.of(new LedgerException(code, detail, e));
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
