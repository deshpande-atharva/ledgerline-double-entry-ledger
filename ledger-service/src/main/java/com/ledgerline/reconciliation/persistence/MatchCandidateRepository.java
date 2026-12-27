package com.ledgerline.reconciliation.persistence;

import com.ledgerline.reconciliation.domain.CandidateMatching;
import com.ledgerline.reconciliation.domain.MatchCandidate;
import com.ledgerline.reconciliation.domain.SubjectType;
import java.sql.Array;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.util.Arrays;
import java.util.HashSet;
import java.util.List;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** The stored candidates of AMBIGUOUS_MATCH breaks; append-only. */
@Repository
public class MatchCandidateRepository {

  private final JdbcClient jdbc;

  MatchCandidateRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Stores a candidate of an open AMBIGUOUS_MATCH break with its rank and score. */
  public void insert(
      UUID breakId,
      int rank,
      CandidateMatching.Candidate candidate,
      String scoreJson,
      String ruleSetVersion,
      Instant now) {
    jdbc.sql(
            "INSERT INTO ledger.reconciliation_match_candidates (id, break_id, rank, pass,"
                + " subject_type, subject_ids, amount_minor, score, rule_set_version, created_at)"
                + " VALUES (:id, :break, :rank, :pass, :type, CAST(:subjects AS uuid[]), :amount,"
                + " CAST(:score AS jsonb), :version, :now)")
        .param("id", UUID.randomUUID())
        .param("break", breakId)
        .param("rank", rank)
        .param("pass", candidate.pass().name())
        .param("type", candidate.kind().name())
        .param(
            "subjects",
            "{"
                + String.join(",", candidate.subjectIds().stream().map(UUID::toString).toList())
                + "}")
        .param("amount", candidate.amountMinor())
        .param("score", scoreJson)
        .param("version", ruleSetVersion)
        .param("now", Sql.ts(now))
        .update();
  }

  /** One stored candidate. */
  public Optional<MatchCandidate> find(UUID candidateId) {
    return jdbc.sql(
            "SELECT id, break_id, rank, pass, subject_type, subject_ids, amount_minor,"
                + " score::text AS score, rule_set_version, created_at"
                + " FROM ledger.reconciliation_match_candidates WHERE id = :id")
        .param("id", candidateId)
        .query(MatchCandidateRepository::candidate)
        .optional();
  }

  /** The candidates of a break, best first. */
  public List<MatchCandidate> ofBreak(UUID breakId) {
    return jdbc.sql(
            "SELECT id, break_id, rank, pass, subject_type, subject_ids, amount_minor,"
                + " score::text AS score, rule_set_version, created_at"
                + " FROM ledger.reconciliation_match_candidates WHERE break_id = :break"
                + " ORDER BY rank")
        .param("break", breakId)
        .query(MatchCandidateRepository::candidate)
        .list();
  }

  /**
   * The subjects named by a candidate of an open AMBIGUOUS_MATCH break of the ledger: another line
   * may stand for them, so none is matched automatically.
   */
  public Set<UUID> contestedSubjects(UUID ledgerId, String currency) {
    return new HashSet<>(
        jdbc.sql(
                "SELECT DISTINCT s FROM ledger.reconciliation_match_candidates c"
                    + " JOIN ledger.reconciliation_breaks b ON b.id = c.break_id"
                    + " CROSS JOIN LATERAL unnest(c.subject_ids) s"
                    + " WHERE b.ledger_id = :ledger AND b.currency = :currency"
                    + " AND b.status = 'OPEN' AND b.kind = 'AMBIGUOUS_MATCH'")
            .param("ledger", ledgerId)
            .param("currency", currency)
            .query((rs, row) -> rs.getObject(1, UUID.class))
            .list());
  }

  private static MatchCandidate candidate(ResultSet rs, int row) throws SQLException {
    Array array = rs.getArray("subject_ids");
    UUID[] ids = (UUID[]) array.getArray();
    return new MatchCandidate(
        rs.getObject("id", UUID.class),
        rs.getObject("break_id", UUID.class),
        rs.getInt("rank"),
        CandidateMatching.Pass.valueOf(rs.getString("pass")),
        SubjectType.valueOf(rs.getString("subject_type")),
        List.copyOf(Arrays.asList(ids)),
        rs.getLong("amount_minor"),
        rs.getString("score"),
        rs.getString("rule_set_version"),
        Sql.instant(rs, "created_at"));
  }
}
