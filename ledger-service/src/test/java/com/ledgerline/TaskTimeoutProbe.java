package com.ledgerline;

import java.time.Duration;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;

/**
 * Blocks far longer than any test task may run. Excluded from the regular suites; the {@code
 * taskTimeoutProbe} task runs it to show that the Gradle task timeout ends a blocked build.
 */
@Tag("timeout-probe")
class TaskTimeoutProbe {

  @Test
  void blocksPastTheTaskTimeout() throws InterruptedException {
    Thread.sleep(Duration.ofHours(2));
  }
}
