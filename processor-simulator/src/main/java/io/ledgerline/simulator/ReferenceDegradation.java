package io.ledgerline.simulator;

import java.util.EnumMap;
import java.util.Map;
import java.util.Optional;
import java.util.Random;
import java.util.Set;

/**
 * A way a counterparty's reference arrives degraded: left out, cut short, mistyped, or (for bank
 * deposits only) two deposits merged into one line. Degradation is decided per reference from the
 * seed alone, on a random stream separate from the planted business discrepancies, and only for
 * subjects that carry no business discrepancy.
 */
public enum ReferenceDegradation {
  /** The reference is left out. */
  DROPPED,
  /** The reference is cut short. */
  TRUNCATED,
  /** One character of the reference is replaced by another. */
  TYPO,
  /** Two deposits are booked as one line with their combined amount and one or no reference. */
  MERGED;

  private static final String REPLACEMENTS = "abcdefghijklmnopqrstuvwxyz0123456789";

  static Map<ReferenceDegradation, Double> validated(Map<ReferenceDegradation, Double> rates) {
    Map<ReferenceDegradation, Double> checked = new EnumMap<>(ReferenceDegradation.class);
    double sum = 0;
    for (Map.Entry<ReferenceDegradation, Double> e : rates.entrySet()) {
      Double r = e.getValue();
      if (r == null || r.isNaN() || r < 0 || r > 1) {
        throw new IllegalArgumentException("degradation rate of " + e.getKey() + " must be 0..1");
      }
      checked.put(e.getKey(), r);
      sum += r;
    }
    if (sum > 1.0) {
      throw new IllegalArgumentException("the degradation rates sum to more than 1");
    }
    return checked;
  }

  static Optional<ReferenceDegradation> decide(
      String reference,
      long seed,
      Map<ReferenceDegradation, Double> rates,
      Set<ReferenceDegradation> allowed) {
    double draw = random(reference, seed).nextDouble();
    double cumulative = 0;
    for (ReferenceDegradation d : values()) {
      cumulative += rates.getOrDefault(d, 0.0);
      if (draw < cumulative) {
        return allowed.contains(d) ? Optional.of(d) : Optional.empty();
      }
    }
    return Optional.empty();
  }

  /** The random stream that shapes the degradation of {@code reference} after it is decided. */
  static Random random(String reference, long seed) {
    long h = seed * 0xD1B54A32D192ED03L ^ reference.hashCode() ^ 0x5DEECE66DL;
    h = (h ^ (h >>> 33)) * 0xFF51AFD7ED558CCDL;
    h = (h ^ (h >>> 33)) * 0xC4CEB9FE1A85EC53L;
    return new Random(h ^ (h >>> 33));
  }

  static String truncated(Random random, String reference) {
    int keep = 3 + random.nextInt(Math.max(1, reference.length() - 3));
    return reference.substring(0, Math.min(keep, reference.length() - 1));
  }

  static String typo(Random random, String reference) {
    int at = random.nextInt(reference.length());
    char original = Character.toLowerCase(reference.charAt(at));
    char replacement;
    do {
      replacement = REPLACEMENTS.charAt(random.nextInt(REPLACEMENTS.length()));
    } while (replacement == original);
    return reference.substring(0, at) + replacement + reference.substring(at + 1);
  }
}
