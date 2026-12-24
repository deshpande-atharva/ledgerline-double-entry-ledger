package com.ledgerline.shared.correlation;

import java.util.Optional;
import java.util.UUID;
import java.util.regex.Pattern;

/**
 * The correlation id of the work running on the current thread: taken from the request that started
 * it, or created for a scheduled job. Events written while it is set carry it.
 */
public final class CorrelationContext {

  private static final Pattern VALID = Pattern.compile("^[A-Za-z0-9._:-]{1,128}$");
  private static final ThreadLocal<String> CURRENT = new ThreadLocal<>();

  private CorrelationContext() {}

  public static boolean isValid(String id) {
    return id != null && VALID.matcher(id).matches();
  }

  public static Optional<String> current() {
    return Optional.ofNullable(CURRENT.get());
  }

  public static String currentOrNew() {
    return current().orElseGet(() -> UUID.randomUUID().toString());
  }

  /** Runs {@code work} with {@code id} as the correlation id, restoring the previous one after. */
  public static void run(String id, Runnable work) {
    if (!isValid(id)) {
      throw new IllegalArgumentException("invalid correlation id");
    }
    String previous = CURRENT.get();
    CURRENT.set(id);
    try {
      work.run();
    } finally {
      if (previous == null) {
        CURRENT.remove();
      } else {
        CURRENT.set(previous);
      }
    }
  }
}
