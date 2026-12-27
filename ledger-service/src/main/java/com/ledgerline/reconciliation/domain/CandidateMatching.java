package com.ledgerline.reconciliation.domain;

import java.time.DayOfWeek;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import java.util.stream.Collectors;

/**
 * Matches lines whose reference led nowhere to expected subjects by their other facts, in two
 * passes after the exact-key pass.
 *
 * <p>Composite: a subject is a candidate of a line when it is of the kind and integration the
 * line's reference still reveals (if any), its expected amount and fee equal the line's exactly,
 * and its expected date is within the window of business days around the line's date. A line is
 * matched automatically only under mutual uniqueness: it has exactly one candidate, that candidate
 * has exactly one candidate line among the lines being matched, and no open ambiguity elsewhere
 * already names it. Many-to-one: for every line not matched, combinations of two to {@code
 * maxSubjects} subjects of one kind, drawn from at most {@code poolLimit} eligible subjects nearest
 * in date, whose amounts sum exactly to the line's. Many-to-one candidates are never matched
 * automatically.
 *
 * <p>The result depends only on the sets given, never on their order: lines, subjects and
 * candidates are ordered by stable keys.
 */
public final class CandidateMatching {

  private CandidateMatching() {}

  public enum Pass {
    COMPOSITE,
    MANY_TO_ONE
  }

  /** Something a line may stand for: a batch deposit, a payout debit or a settlement item. */
  public record Subject(
      SubjectType kind,
      UUID id,
      Optional<String> integrationCode,
      long amountMinor,
      long feeMinor,
      LocalDate expectedOn) {}

  /**
   * A line still unmatched after the exact-key pass, with what its degraded reference still
   * reveals.
   */
  public record Line(
      UUID id,
      int lineNo,
      long amountMinor,
      long feeMinor,
      LocalDate date,
      Optional<SubjectType> kind,
      Optional<String> integrationCode) {}

  public record Rules(int windowBusinessDays, int maxSubjects, int poolLimit, int maxCandidates) {

    public Rules {
      if (windowBusinessDays < 0 || maxSubjects < 1 || poolLimit < 1 || maxCandidates < 1) {
        throw new IllegalArgumentException("invalid matching rules");
      }
    }
  }

  /**
   * A proposal: the subjects, of one kind, a line may stand for, with the facts that make it one.
   * {@code dateDistance} is the largest distance in business days between the line and a subject;
   * {@code reverseCandidates} is the number of lines that name a composite candidate.
   */
  public record Candidate(
      Pass pass,
      SubjectType kind,
      List<UUID> subjectIds,
      long amountMinor,
      int dateDistance,
      boolean integrationMatched,
      int reverseCandidates) {}

  public record Decision(Line line, Optional<Subject> autoMatch, List<Candidate> candidates) {

    public boolean ambiguous() {
      return autoMatch.isEmpty() && !candidates.isEmpty();
    }
  }

  private static final Comparator<Subject> SUBJECT_ORDER =
      Comparator.comparing(Subject::kind)
          .thenComparing(Subject::expectedOn)
          .thenComparing(s -> s.id().toString());

  private static final Comparator<Candidate> CANDIDATE_ORDER =
      Comparator.<Candidate>comparingInt(c -> c.subjectIds().size())
          .thenComparingInt(Candidate::dateDistance)
          .thenComparing(c -> !c.integrationMatched())
          .thenComparing(Candidate::kind)
          .thenComparing(c -> c.subjectIds().toString());

  public static List<Decision> decide(
      List<Line> lines, List<Subject> subjects, Set<UUID> contested, Rules rules) {
    List<Line> ordered =
        lines.stream()
            .sorted(Comparator.comparingInt(Line::lineNo).thenComparing(Line::id))
            .toList();
    Map<UUID, Subject> unique = new LinkedHashMap<>();
    subjects.stream().sorted(SUBJECT_ORDER).forEach(s -> unique.putIfAbsent(s.id(), s));
    List<Subject> pool = List.copyOf(unique.values());

    Map<UUID, List<Subject>> composite = new HashMap<>();
    Map<UUID, Integer> reverse = new HashMap<>();
    for (Line line : ordered) {
      List<Subject> found = new ArrayList<>();
      for (Subject s : pool) {
        if (eligible(line, s, rules)
            && s.amountMinor() == line.amountMinor()
            && s.feeMinor() == line.feeMinor()) {
          found.add(s);
          reverse.merge(s.id(), 1, Integer::sum);
        }
      }
      composite.put(line.id(), found);
    }

    Map<UUID, Subject> autoMatched = new HashMap<>();
    for (Line line : ordered) {
      List<Subject> found = composite.get(line.id());
      if (found.size() == 1
          && reverse.get(found.getFirst().id()) == 1
          && !contested.contains(found.getFirst().id())) {
        autoMatched.put(line.id(), found.getFirst());
      }
    }
    Set<UUID> taken = autoMatched.values().stream().map(Subject::id).collect(Collectors.toSet());

    List<Decision> decisions = new ArrayList<>();
    for (Line line : ordered) {
      Subject matched = autoMatched.get(line.id());
      if (matched != null) {
        decisions.add(new Decision(line, Optional.of(matched), List.of()));
        continue;
      }
      List<Candidate> candidates = new ArrayList<>();
      for (Subject s : composite.get(line.id())) {
        candidates.add(
            new Candidate(
                Pass.COMPOSITE,
                s.kind(),
                List.of(s.id()),
                s.amountMinor(),
                businessDaysBetween(line.date(), s.expectedOn()),
                integrationMatched(line, s),
                reverse.get(s.id())));
      }
      if (rules.maxSubjects() >= 2) {
        candidates.addAll(manyToOne(line, pool, taken, rules));
      }
      candidates.sort(CANDIDATE_ORDER);
      decisions.add(
          new Decision(
              line,
              Optional.empty(),
              List.copyOf(
                  candidates.subList(0, Math.min(candidates.size(), rules.maxCandidates())))));
    }
    return decisions;
  }

  private static List<Candidate> manyToOne(
      Line line, List<Subject> pool, Set<UUID> taken, Rules rules) {
    List<Subject> eligible =
        pool.stream()
            .filter(s -> !taken.contains(s.id()) && eligible(line, s, rules))
            .sorted(
                Comparator.<Subject>comparingInt(
                        s -> businessDaysBetween(line.date(), s.expectedOn()))
                    .thenComparing(SUBJECT_ORDER))
            .limit(rules.poolLimit())
            .toList();
    List<Candidate> found = new ArrayList<>();
    for (SubjectType kind : SubjectType.values()) {
      List<Subject> ofKind =
          eligible.stream().filter(s -> s.kind() == kind).sorted(SUBJECT_ORDER).toList();
      for (int size = 2; size <= rules.maxSubjects(); size++) {
        combine(line, ofKind, size, 0, new ArrayList<>(), found);
      }
    }
    return found;
  }

  private static void combine(
      Line line,
      List<Subject> pool,
      int size,
      int from,
      List<Subject> chosen,
      List<Candidate> out) {
    if (chosen.size() == size) {
      long sum = 0;
      long fees = 0;
      for (Subject s : chosen) {
        try {
          sum = Math.addExact(sum, s.amountMinor());
          fees = Math.addExact(fees, s.feeMinor());
        } catch (ArithmeticException e) {
          return;
        }
      }
      if (sum != line.amountMinor() || fees != line.feeMinor()) {
        return;
      }
      int distance = 0;
      boolean integration = true;
      for (Subject s : chosen) {
        distance = Math.max(distance, businessDaysBetween(line.date(), s.expectedOn()));
        integration &= integrationMatched(line, s);
      }
      out.add(
          new Candidate(
              Pass.MANY_TO_ONE,
              chosen.getFirst().kind(),
              chosen.stream().map(Subject::id).toList(),
              sum,
              distance,
              integration,
              0));
      return;
    }
    for (int i = from; i < pool.size(); i++) {
      chosen.add(pool.get(i));
      combine(line, pool, size, i + 1, chosen, out);
      chosen.removeLast();
    }
  }

  private static boolean eligible(Line line, Subject s, Rules rules) {
    if (line.kind().isPresent() && line.kind().get() != s.kind()) {
      return false;
    }
    if (line.integrationCode().isPresent()
        && s.integrationCode().isPresent()
        && !line.integrationCode().get().equals(s.integrationCode().get())) {
      return false;
    }
    return businessDaysBetween(line.date(), s.expectedOn()) <= rules.windowBusinessDays();
  }

  private static boolean integrationMatched(Line line, Subject s) {
    return line.integrationCode().isPresent() && line.integrationCode().equals(s.integrationCode());
  }

  /**
   * The number of business days (Monday to Friday) from the earlier date to the later: the weekdays
   * after the earlier date up to and including the later one, or the weekend days between them when
   * both fall on one weekend. Holidays count as business days, so a window measured this way never
   * reaches further in calendar days than one that skips them: a line delayed across a holiday may
   * fall outside it and stay unmatched, never the reverse.
   */
  public static int businessDaysBetween(LocalDate a, LocalDate b) {
    LocalDate from = a.isBefore(b) ? a : b;
    LocalDate to = a.isBefore(b) ? b : a;
    int days = 0;
    for (LocalDate d = from.plusDays(1); !d.isAfter(to); d = d.plusDays(1)) {
      if (d.getDayOfWeek() != DayOfWeek.SATURDAY && d.getDayOfWeek() != DayOfWeek.SUNDAY) {
        days++;
      }
    }
    if (days == 0 && !from.equals(to)) {
      return 1;
    }
    return days;
  }
}
