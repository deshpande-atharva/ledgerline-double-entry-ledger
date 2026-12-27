package com.ledgerline.verification;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.ledger.domain.LedgerId;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.UUID;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.constraints.IntRange;
import net.jqwik.api.constraints.LongRange;
import org.junit.jupiter.api.Test;

class FairVerificationOrderTest {

  private static final Instant START = Instant.parse("2026-01-01T00:00:00Z");
  private static final Duration TICK = Duration.ofMinutes(5);

  /** Scheduled ticks over a fixed clock that advances one interval per tick. */
  private static final class Simulation {
    final List<LedgerId> ledgers = new ArrayList<>();
    final Map<LedgerId, Instant> verified = new HashMap<>();
    final Map<LedgerId, List<Integer>> ticksOf = new HashMap<>();
    final int perTick;
    int tick;

    Simulation(int perTick) {
      this.perTick = perTick;
    }

    LedgerId create() {
      LedgerId id = LedgerId.of(UUID.randomUUID());
      ledgers.add(id);
      ticksOf.put(id, new ArrayList<>());
      return id;
    }

    List<LedgerId> tick() {
      tick++;
      Instant now = START.plus(TICK.multipliedBy(tick));
      List<LedgerId> chosen = FairVerificationOrder.next(ledgers, verified, perTick);
      for (LedgerId id : chosen) {
        verified.put(id, now);
        ticksOf.get(id).add(tick);
      }
      return chosen;
    }
  }

  @Test
  void neverVerifiedLedgersComeFirstNewestFirstThenTheLeastRecentlyVerified() {
    LedgerId a = LedgerId.of(UUID.randomUUID());
    LedgerId b = LedgerId.of(UUID.randomUUID());
    LedgerId c = LedgerId.of(UUID.randomUUID());
    LedgerId d = LedgerId.of(UUID.randomUUID());
    LedgerId e = LedgerId.of(UUID.randomUUID());
    Map<LedgerId, Instant> verified =
        Map.of(a, START.plusSeconds(30), b, START.plusSeconds(10), e, START.plusSeconds(10));

    assertThat(FairVerificationOrder.next(List.of(a, b, c, d, e), verified, 10))
        .containsExactly(d, c, b, e, a);
    assertThat(FairVerificationOrder.next(List.of(a, b, c, d, e), verified, 3))
        .containsExactly(d, c, b);
  }

  @Test
  void atLeastOneLedgerIsVerifiedPerTick() {
    assertThatThrownBy(() -> FairVerificationOrder.next(List.of(), Map.of(), 0))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void aNewLedgerIsVerifiedAtTheNextTick() {
    Simulation s = new Simulation(2);
    for (int i = 0; i < 9; i++) {
      s.create();
    }
    s.tick();
    s.tick();
    LedgerId created = s.create();

    assertThat(s.tick()).contains(created);
  }

  @Test
  void withSevenLedgersAndThreePerTickNoLedgerWaitsMoreThanThreeTicks() {
    Simulation s = new Simulation(3);
    for (int i = 0; i < 7; i++) {
      s.create();
    }
    for (int i = 0; i < 12; i++) {
      s.tick();
    }

    s.ticksOf.values().forEach(ticks -> assertThat(maxWait(ticks, s.tick)).isLessThanOrEqualTo(3));
  }

  @Property(tries = 300)
  void noLedgerWaitsLongerThanCeilOfLedgersOverPerTick(
      @ForAll @IntRange(min = 1, max = 60) int ledgers,
      @ForAll @IntRange(min = 1, max = 12) int perTick,
      @ForAll @LongRange(min = 0, max = Long.MAX_VALUE) long seed) {
    Simulation s = new Simulation(perTick);
    Random random = new Random(seed);
    for (int i = 0; i < ledgers; i++) {
      LedgerId id = s.create();
      if (random.nextBoolean()) {
        s.verified.put(id, START.minusSeconds(random.nextInt(86_400)));
      }
    }
    int bound = Math.ceilDiv(ledgers, perTick);
    for (int i = 0; i < 4 * bound; i++) {
      s.tick();
    }

    s.ticksOf
        .values()
        .forEach(ticks -> assertThat(maxWait(ticks, s.tick)).isLessThanOrEqualTo(bound));
  }

  @Property(tries = 200)
  void aLedgerCreatedBetweenTicksIsVerifiedAtTheNextTick(
      @ForAll @IntRange(min = 0, max = 60) int existing,
      @ForAll @IntRange(min = 1, max = 12) int perTick,
      @ForAll @IntRange(min = 0, max = 20) int ticksBefore) {
    Simulation s = new Simulation(perTick);
    for (int i = 0; i < existing; i++) {
      s.create();
    }
    for (int i = 0; i < ticksBefore; i++) {
      s.tick();
    }
    LedgerId created = s.create();

    assertThat(s.tick()).contains(created);
  }

  /**
   * The longest a ledger waited, in ticks, from the start or its previous verification to the next;
   * the ticks after its last verification count as a wait still in progress.
   */
  private static int maxWait(List<Integer> ticks, int lastTick) {
    int previous = 0;
    int max = 0;
    for (int t : ticks) {
      max = Math.max(max, t - previous);
      previous = t;
    }
    return Math.max(max, lastTick - previous);
  }
}
