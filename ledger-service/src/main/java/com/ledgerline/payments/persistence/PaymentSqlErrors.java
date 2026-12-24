package com.ledgerline.payments.persistence;

import java.util.Optional;
import org.postgresql.util.PSQLException;
import org.postgresql.util.ServerErrorMessage;

/** Identifies database rejections of payment writes by constraint name. */
public final class PaymentSqlErrors {

  private static final String UNIQUE_VIOLATION = "23505";

  private PaymentSqlErrors() {}

  /** The SQLSTATE of the first PostgreSQL error in {@code e}'s causes. */
  public static Optional<String> sqlState(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof PSQLException psql) {
        return Optional.ofNullable(psql.getSQLState());
      }
    }
    return Optional.empty();
  }

  /** The unique constraint {@code e} violated, if it is a unique violation. */
  public static Optional<String> uniqueViolation(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof PSQLException psql && UNIQUE_VIOLATION.equals(psql.getSQLState())) {
        ServerErrorMessage server = psql.getServerErrorMessage();
        return Optional.ofNullable(server == null ? null : server.getConstraint());
      }
    }
    return Optional.empty();
  }
}
