package com.ledgerline.ledger;

import java.time.Clock;
import java.time.Instant;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.util.concurrent.atomic.AtomicReference;

/** A UTC clock that tests can set; follows the system clock until set. */
final class MutableClock extends Clock {

  private final AtomicReference<Instant> fixed = new AtomicReference<>();

  void set(Instant instant) {
    fixed.set(instant);
  }

  void reset() {
    fixed.set(null);
  }

  @Override
  public Instant instant() {
    Instant instant = fixed.get();
    return instant == null ? Instant.now() : instant;
  }

  @Override
  public ZoneId getZone() {
    return ZoneOffset.UTC;
  }

  @Override
  public Clock withZone(ZoneId zone) {
    throw new UnsupportedOperationException();
  }
}
