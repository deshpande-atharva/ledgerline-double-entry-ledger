package com.ledgerline.ledger.application;

import com.ledgerline.ledger.persistence.LedgerSqlErrors;
import com.ledgerline.ledger.persistence.LedgerSqlErrors.Rejection;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.util.Collections;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.WeakHashMap;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Component;

/**
 * Turns database rejections of ledger rules into ledger errors. A rejection of a rule the
 * application checks first means the application let a violation through to its backstop: it is
 * counted per constraint and logged, whether or not it maps to a ledger error. Unrecognised
 * failures are returned unchanged for the caller to rethrow.
 */
@Component
public class DatabaseRejections {

  private static final Logger log = LoggerFactory.getLogger(DatabaseRejections.class);

  private final MeterRegistry meterRegistry;
  private final Set<Throwable> recorded = Collections.newSetFromMap(new WeakHashMap<>());
  private final Map<String, Counter> counters = new java.util.concurrent.ConcurrentHashMap<>();

  DatabaseRejections(MeterRegistry meterRegistry) {
    this.meterRegistry = meterRegistry;
  }

  /** The ledger error for {@code e}, or {@code e} itself if it is not a recognised rejection. */
  public RuntimeException translate(RuntimeException e) {
    Optional<Rejection> rejection = LedgerSqlErrors.classify(e);
    if (rejection.isEmpty()) {
      return e;
    }
    if (rejection.get().backstop() && firstTime(e)) {
      Rejection r = rejection.get();
      counter(r.constraint()).increment();
      log.warn(
          "Database backstop rejected a write: constraint={} sqlState={} ledgerError={}",
          r.constraint(),
          r.sqlState(),
          r.code().map(Enum::name).orElse("none"));
    }
    return LedgerSqlErrors.translate(e).<RuntimeException>map(x -> x).orElse(e);
  }

  private boolean firstTime(Throwable e) {
    synchronized (recorded) {
      return recorded.add(e);
    }
  }

  private Counter counter(String constraint) {
    return counters.computeIfAbsent(
        constraint,
        c ->
            Counter.builder("ledger.database.backstop.rejections")
                .description(
                    "Writes rejected by a database constraint or trigger after passing the"
                        + " application's own checks")
                .tag("constraint", c)
                .register(meterRegistry));
  }
}
