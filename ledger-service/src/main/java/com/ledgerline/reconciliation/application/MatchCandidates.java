package com.ledgerline.reconciliation.application;

import com.ledgerline.reconciliation.domain.CandidateMatching.Candidate;
import com.ledgerline.reconciliation.domain.CandidateMatching.Rules;
import com.ledgerline.reconciliation.domain.RuleSet;
import com.ledgerline.reconciliation.persistence.MatchCandidateRepository;
import java.time.Clock;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Locale;
import java.util.Set;
import java.util.UUID;
import org.springframework.stereotype.Component;

/** The configured matching rules and the storage of an ambiguous line's candidates. */
@Component
class MatchCandidates {

  private final MatchCandidateRepository repository;
  private final ReconciliationProperties properties;
  private final Clock clock;

  MatchCandidates(
      MatchCandidateRepository repository, ReconciliationProperties properties, Clock clock) {
    this.repository = repository;
    this.properties = properties;
    this.clock = clock;
  }

  /** The rules, with the many-to-one pass when {@code manyToOne} and configured. */
  Rules rules(boolean manyToOne) {
    ReconciliationProperties.Matching m = properties.matching();
    return new Rules(
        m.windowBusinessDays(), manyToOne ? m.maxSubjects() : 1, m.poolLimit(), m.maxCandidates());
  }

  Set<UUID> contested(UUID ledgerId, String currency) {
    return repository.contestedSubjects(ledgerId, currency);
  }

  void store(UUID breakId, List<Candidate> candidates, Rules rules) {
    var now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    for (int i = 0; i < candidates.size(); i++) {
      repository.insert(
          breakId, i + 1, candidates.get(i), score(candidates.get(i), rules), RuleSet.VERSION, now);
    }
  }

  static String score(Candidate c, Rules rules) {
    return String.format(
        Locale.ROOT,
        "{\"amount\": \"EXACT\", \"subjects\": %d, \"date_distance_business_days\": %d,"
            + " \"integration_matched\": %b, \"reverse_candidate_lines\": %d,"
            + " \"window_business_days\": %d, \"max_subjects\": %d, \"pool_limit\": %d}",
        c.subjectIds().size(),
        c.dateDistance(),
        c.integrationMatched(),
        c.reverseCandidates(),
        rules.windowBusinessDays(),
        rules.maxSubjects(),
        rules.poolLimit());
  }

  static String summary(List<Candidate> candidates) {
    return candidates.size()
        + " candidate"
        + (candidates.size() == 1 ? "" : "s")
        + "; best: "
        + candidates.getFirst().pass()
        + " "
        + candidates.getFirst().kind()
        + " "
        + candidates.getFirst().subjectIds();
  }
}
