package com.ledgerline.reconciliation.domain;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.reconciliation.domain.CandidateMatching.Candidate;
import com.ledgerline.reconciliation.domain.CandidateMatching.Decision;
import com.ledgerline.reconciliation.domain.CandidateMatching.Line;
import com.ledgerline.reconciliation.domain.CandidateMatching.Pass;
import com.ledgerline.reconciliation.domain.CandidateMatching.Rules;
import com.ledgerline.reconciliation.domain.CandidateMatching.Subject;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.Collections;
import java.util.HashSet;
import java.util.List;
import java.util.Optional;
import java.util.Random;
import java.util.Set;
import java.util.UUID;
import java.util.stream.Collectors;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.constraints.IntRange;
import org.junit.jupiter.api.Test;

class CandidateMatchingTest {

  private static final LocalDate MONDAY = LocalDate.of(2027, 1, 4);
  private static final Rules RULES = new Rules(2, 3, 12, 100);

  private static Subject batch(int n, long amount, LocalDate on, String integration) {
    return new Subject(
        SubjectType.SETTLEMENT_BATCH, new UUID(1, n), Optional.of(integration), amount, 0, on);
  }

  private static Subject payout(int n, long amount, LocalDate on) {
    return new Subject(SubjectType.PAYOUT, new UUID(2, n), Optional.empty(), amount, 0, on);
  }

  private static Line line(int n, long amount, LocalDate on) {
    return new Line(new UUID(3, n), n, amount, 0, on, Optional.empty(), Optional.empty());
  }

  private static Decision only(List<Decision> decisions) {
    assertThat(decisions).hasSize(1);
    return decisions.getFirst();
  }

  @Test
  void aLineWithOneCandidateThatHasNoOtherLineIsMatched() {
    Subject a = batch(1, 500, MONDAY, "sim-a");
    Decision d =
        only(
            CandidateMatching.decide(
                List.of(line(1, 500, MONDAY)),
                List.of(a, batch(2, 501, MONDAY, "sim-a")),
                Set.of(),
                RULES));
    assertThat(d.autoMatch()).contains(a);
    assertThat(d.candidates()).isEmpty();
  }

  @Test
  void twoLinesForOneCandidateAreBothAmbiguous() {
    Subject a = batch(1, 500, MONDAY, "sim-a");
    List<Decision> decisions =
        CandidateMatching.decide(
            List.of(line(1, 500, MONDAY), line(2, 500, MONDAY.plusDays(1))),
            List.of(a),
            Set.of(),
            RULES);
    assertThat(decisions).allMatch(Decision::ambiguous);
    assertThat(decisions)
        .allSatisfy(d -> {
          assertThat(d.candidates()).hasSize(1);
          assertThat(d.candidates().getFirst().subjectIds()).containsExactly(a.id());
          assertThat(d.candidates().getFirst().reverseCandidates()).isEqualTo(2);
        });
  }

  @Test
  void aLineWithTwoCandidatesIsAmbiguousWithTheNearestFirst() {
    Subject far = batch(1, 500, MONDAY.minusDays(1), "sim-a");
    Subject near = batch(2, 500, MONDAY, "sim-b");
    Decision d =
        only(
            CandidateMatching.decide(
                List.of(line(1, 500, MONDAY)), List.of(far, near), Set.of(), RULES));
    assertThat(d.ambiguous()).isTrue();
    assertThat(d.candidates())
        .extracting(c -> c.subjectIds().getFirst())
        .containsExactly(near.id(), far.id());
  }

  @Test
  void aCandidateNamedByAnOpenAmbiguityIsNeverMatched() {
    Subject a = batch(1, 500, MONDAY, "sim-a");
    Decision d =
        only(
            CandidateMatching.decide(
                List.of(line(1, 500, MONDAY)), List.of(a), Set.of(a.id()), RULES));
    assertThat(d.autoMatch()).isEmpty();
    assertThat(d.ambiguous()).isTrue();
  }

  @Test
  void whatTheReferenceStillRevealsNarrowsTheCandidates() {
    Subject a = batch(1, 500, MONDAY, "sim-a");
    Subject b = batch(2, 500, MONDAY, "sim-b");
    Subject p = payout(3, 500, MONDAY);
    Line deposit =
        new Line(
            new UUID(3, 1),
            1,
            500,
            0,
            MONDAY,
            Optional.of(SubjectType.SETTLEMENT_BATCH),
            Optional.of("sim-b"));
    Decision d =
        only(CandidateMatching.decide(List.of(deposit), List.of(a, b, p), Set.of(), RULES));
    assertThat(d.autoMatch()).contains(b);
  }

  @Test
  void subjectsOutsideTheWindowAreNoCandidates() {
    Subject friday = batch(1, 500, LocalDate.of(2027, 1, 1), "sim-a");
    Subject early = batch(2, 500, MONDAY.minusDays(7), "sim-a");
    Decision d =
        only(
            CandidateMatching.decide(
                List.of(line(1, 500, LocalDate.of(2027, 1, 5))),
                List.of(friday, early),
                Set.of(),
                RULES));
    assertThat(d.autoMatch()).contains(friday);
  }

  @Test
  void aMergedLineGetsAManyToOneCandidateThatIsNeverMatched() {
    Subject a = batch(1, 300, MONDAY, "sim-a");
    Subject b = batch(2, 200, MONDAY, "sim-b");
    Subject p = payout(3, 200, MONDAY);
    Decision d =
        only(
            CandidateMatching.decide(
                List.of(line(1, 500, MONDAY)), List.of(a, b, p), Set.of(), RULES));
    assertThat(d.autoMatch()).isEmpty();
    assertThat(d.candidates()).hasSize(1);
    Candidate c = d.candidates().getFirst();
    assertThat(c.pass()).isEqualTo(Pass.MANY_TO_ONE);
    assertThat(c.kind()).isEqualTo(SubjectType.SETTLEMENT_BATCH);
    assertThat(c.subjectIds()).containsExactly(a.id(), b.id());
  }

  @Test
  void withoutTheManyToOnePassAMergedLineHasNoCandidate() {
    Decision d =
        only(
            CandidateMatching.decide(
                List.of(line(1, 500, MONDAY)),
                List.of(batch(1, 300, MONDAY, "a"), batch(2, 200, MONDAY, "b")),
                Set.of(),
                new Rules(2, 1, 12, 100)));
    assertThat(d.autoMatch()).isEmpty();
    assertThat(d.candidates()).isEmpty();
  }

  @Test
  void feesMustMatchToo() {
    Subject item =
        new Subject(
            SubjectType.SETTLEMENT_ITEM, new UUID(1, 1), Optional.of("sim-a"), 1_000, 30, MONDAY);
    Line wrongFee =
        new Line(
            new UUID(3, 1),
            1,
            1_000,
            31,
            MONDAY,
            Optional.of(SubjectType.SETTLEMENT_ITEM),
            Optional.empty());
    assertThat(
            only(CandidateMatching.decide(List.of(wrongFee), List.of(item), Set.of(), RULES))
                .candidates())
        .isEmpty();
  }

  @Test
  void businessDaysSkipWeekends() {
    LocalDate friday = LocalDate.of(2027, 1, 1);
    assertThat(CandidateMatching.businessDaysBetween(friday, friday)).isZero();
    assertThat(CandidateMatching.businessDaysBetween(friday, MONDAY)).isEqualTo(1);
    assertThat(CandidateMatching.businessDaysBetween(MONDAY, friday)).isEqualTo(1);
    assertThat(CandidateMatching.businessDaysBetween(friday.plusDays(1), friday.plusDays(2)))
        .isEqualTo(1);
    assertThat(CandidateMatching.businessDaysBetween(MONDAY, MONDAY.plusDays(7))).isEqualTo(5);
  }

  record Case(List<Line> lines, List<Subject> subjects, Set<UUID> contested) {}

  @Provide
  Arbitrary<Case> cases() {
    Arbitrary<Long> amounts = Arbitraries.of(100L, 200L, 300L, 500L, -200L, -300L);
    Arbitrary<Integer> days = Arbitraries.integers().between(-6, 6);
    Arbitrary<SubjectType> kinds = Arbitraries.of(SubjectType.SETTLEMENT_BATCH, SubjectType.PAYOUT);
    Arbitrary<Optional<String>> integrations =
        Arbitraries.of(Optional.<String>empty(), Optional.of("sim-a"), Optional.of("sim-b"));
    Arbitrary<List<Subject>> subjects =
        Combinators.combine(kinds, amounts, days, integrations)
            .as((k, a, d, i) -> new Object[] {k, a, d, i})
            .list()
            .ofMaxSize(10)
            .map(raw -> {
              List<Subject> out = new ArrayList<>();
              for (int n = 0; n < raw.size(); n++) {
                Object[] r = raw.get(n);
                SubjectType kind = (SubjectType) r[0];
                @SuppressWarnings("unchecked")
                Optional<String> integration = (Optional<String>) r[3];
                out.add(
                    new Subject(
                        kind,
                        new UUID(1, n),
                        kind == SubjectType.PAYOUT ? Optional.empty() : integration,
                        (Long) r[1],
                        0,
                        MONDAY.plusDays((Integer) r[2])));
              }
              return out;
            });
    Arbitrary<Optional<SubjectType>> hints =
        Arbitraries.of(
            Optional.<SubjectType>empty(),
            Optional.of(SubjectType.SETTLEMENT_BATCH),
            Optional.of(SubjectType.PAYOUT));
    Arbitrary<List<Line>> lines =
        Combinators.combine(amounts, days, hints, integrations)
            .as((a, d, h, i) -> new Object[] {a, d, h, i})
            .list()
            .ofMaxSize(8)
            .map(raw -> {
              List<Line> out = new ArrayList<>();
              for (int n = 0; n < raw.size(); n++) {
                Object[] r = raw.get(n);
                @SuppressWarnings("unchecked")
                Optional<SubjectType> hint = (Optional<SubjectType>) r[2];
                @SuppressWarnings("unchecked")
                Optional<String> integration = (Optional<String>) r[3];
                out.add(
                    new Line(
                        new UUID(3, n),
                        n + 1,
                        (Long) r[0],
                        0,
                        MONDAY.plusDays((Integer) r[1]),
                        hint,
                        integration));
              }
              return out;
            });
    return Combinators.combine(lines, subjects, Arbitraries.integers().between(0, 3))
        .as((l, s, c) -> {
          Set<UUID> contested = s.stream().limit(c).map(Subject::id).collect(Collectors.toSet());
          return new Case(l, s, contested);
        });
  }

  private static boolean naiveEligible(Line line, Subject s) {
    boolean kind = line.kind().map(k -> k == s.kind()).orElse(true);
    boolean integration =
        line.integrationCode().isEmpty()
            || s.integrationCode().isEmpty()
            || line.integrationCode().equals(s.integrationCode());
    long days = 0;
    LocalDate from = line.date().isBefore(s.expectedOn()) ? line.date() : s.expectedOn();
    LocalDate to = line.date().isBefore(s.expectedOn()) ? s.expectedOn() : line.date();
    for (LocalDate d = from; d.isBefore(to); d = d.plusDays(1)) {
      int dow = d.plusDays(1).getDayOfWeek().getValue();
      if (dow <= 5) {
        days++;
      }
    }
    if (days == 0 && !from.equals(to)) {
      days = 1;
    }
    return kind && integration && days <= RULES.windowBusinessDays();
  }

  private static boolean naiveCandidate(Line line, Subject s) {
    return naiveEligible(line, s)
        && s.amountMinor() == line.amountMinor()
        && s.feeMinor() == line.feeMinor();
  }

  @Property(tries = 500)
  void automaticMatchesAreExactlyTheMutuallyUniqueOnes(@ForAll("cases") Case c) {
    List<Decision> decisions =
        CandidateMatching.decide(c.lines(), c.subjects(), c.contested(), RULES);
    Set<UUID> matchedSubjects = new HashSet<>();
    for (Decision d : decisions) {
      List<Subject> mine = c.subjects().stream().filter(s -> naiveCandidate(d.line(), s)).toList();
      boolean unique =
          mine.size() == 1
              && c.lines().stream().filter(l -> naiveCandidate(l, mine.getFirst())).count() == 1
              && !c.contested().contains(mine.getFirst().id());
      assertThat(d.autoMatch()).isEqualTo(unique ? Optional.of(mine.getFirst()) : Optional.empty());
      d.autoMatch().ifPresent(s -> assertThat(matchedSubjects.add(s.id())).isTrue());
      Set<List<UUID>> composite =
          d.candidates().stream()
              .filter(x -> x.pass() == Pass.COMPOSITE)
              .map(Candidate::subjectIds)
              .collect(Collectors.toSet());
      Set<List<UUID>> expected =
          unique ? Set.of() : mine.stream().map(s -> List.of(s.id())).collect(Collectors.toSet());
      assertThat(composite).isEqualTo(expected);
    }
  }

  @Property(tries = 300)
  void manyToOneCandidatesAreExactlyTheExactSums(@ForAll("cases") Case c) {
    List<Decision> decisions =
        CandidateMatching.decide(c.lines(), c.subjects(), c.contested(), RULES);
    Set<UUID> taken =
        decisions.stream()
            .flatMap(d -> d.autoMatch().stream())
            .map(Subject::id)
            .collect(Collectors.toSet());
    for (Decision d : decisions) {
      if (d.autoMatch().isPresent()) {
        continue;
      }
      List<Subject> eligible =
          c.subjects().stream()
              .filter(s -> !taken.contains(s.id()) && naiveEligible(d.line(), s))
              .toList();
      Set<Set<UUID>> expected = new HashSet<>();
      int n = eligible.size();
      for (int i = 0; i < n; i++) {
        for (int j = i + 1; j < n; j++) {
          Subject a = eligible.get(i);
          Subject b = eligible.get(j);
          if (a.kind() == b.kind() && a.amountMinor() + b.amountMinor() == d.line().amountMinor()) {
            expected.add(Set.of(a.id(), b.id()));
          }
          for (int k = j + 1; k < n; k++) {
            Subject e = eligible.get(k);
            if (a.kind() == b.kind()
                && b.kind() == e.kind()
                && a.amountMinor() + b.amountMinor() + e.amountMinor() == d.line().amountMinor()) {
              expected.add(Set.of(a.id(), b.id(), e.id()));
            }
          }
        }
      }
      Set<Set<UUID>> found =
          d.candidates().stream()
              .filter(x -> x.pass() == Pass.MANY_TO_ONE)
              .map(x -> Set.copyOf(x.subjectIds()))
              .collect(Collectors.toSet());
      assertThat(found).isEqualTo(expected);
    }
  }

  @Property(tries = 300)
  void theOrderOfTheInputsChangesNothing(
      @ForAll("cases") Case c, @ForAll @IntRange(min = 0, max = 1000) int shuffle) {
    List<Line> lines = new ArrayList<>(c.lines());
    List<Subject> subjects = new ArrayList<>(c.subjects());
    Collections.shuffle(lines, new Random(shuffle));
    Collections.shuffle(subjects, new Random(shuffle + 1L));
    assertThat(CandidateMatching.decide(lines, subjects, c.contested(), RULES))
        .isEqualTo(CandidateMatching.decide(c.lines(), c.subjects(), c.contested(), RULES));
  }
}
