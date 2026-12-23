package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.BalanceDifference;
import com.ledgerline.ledger.domain.BalanceRebuild;
import com.ledgerline.ledger.domain.BalanceSums;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.ZoneOffset;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;
import tools.jackson.core.type.TypeReference;
import tools.jackson.databind.json.JsonMapper;

/** The append-only audit record of balance rebuilds. */
@Repository
public class BalanceRebuildRepository {

  private static final TypeReference<List<Map<String, Object>>> DIFFERENCES =
      new TypeReference<>() {};

  private final JdbcClient jdbc;
  private final JsonMapper json;

  BalanceRebuildRepository(JdbcClient jdbc, JsonMapper json) {
    this.jdbc = jdbc;
    this.json = json;
  }

  public void insert(BalanceRebuild rebuild) {
    jdbc.sql(
            "INSERT INTO ledger.balance_rebuilds (id, ledger_id, mode, requested_by_api_key_id,"
                + " started_at, finished_at, accounts_checked, differences, repaired_accounts)"
                + " VALUES (:id, :ledgerId, :mode, :requestedBy, :startedAt, :finishedAt,"
                + " :accounts, CAST(:differences AS jsonb), :repaired)")
        .param("id", rebuild.id())
        .param("ledgerId", rebuild.ledgerId().value())
        .param("mode", rebuild.mode().name())
        .param("requestedBy", rebuild.requestedBy().value())
        .param("startedAt", rebuild.startedAt().atOffset(ZoneOffset.UTC))
        .param("finishedAt", rebuild.finishedAt().atOffset(ZoneOffset.UTC))
        .param("accounts", rebuild.accountsChecked())
        .param(
            "differences",
            json.writeValueAsString(
                rebuild.differences().stream().map(BalanceRebuildRepository::toJson).toList()))
        .param("repaired", rebuild.repairedAccounts())
        .update();
  }

  public Optional<BalanceRebuild> find(UUID id) {
    return jdbc.sql(
            "SELECT id, ledger_id, mode, requested_by_api_key_id, started_at, finished_at,"
                + " accounts_checked, differences::text AS differences, repaired_accounts"
                + " FROM ledger.balance_rebuilds WHERE id = :id")
        .param("id", id)
        .query(this::map)
        .optional();
  }

  private BalanceRebuild map(ResultSet rs, int rowNum) throws SQLException {
    List<BalanceDifference> differences =
        json.readValue(rs.getString("differences"), DIFFERENCES).stream()
            .map(BalanceRebuildRepository::fromJson)
            .toList();
    return new BalanceRebuild(
        rs.getObject("id", UUID.class),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        BalanceRebuild.Mode.valueOf(rs.getString("mode")),
        PrincipalId.of(rs.getObject("requested_by_api_key_id", UUID.class)),
        SqlTime.instant(rs, "started_at"),
        SqlTime.instant(rs, "finished_at"),
        rs.getLong("accounts_checked"),
        differences,
        rs.getInt("repaired_accounts"));
  }

  private static Map<String, Object> toJson(BalanceDifference d) {
    Map<String, Object> m = new LinkedHashMap<>();
    m.put("accountId", d.accountId().value().toString());
    m.put("before", sums(d.materialized(), d.materializedVersion()));
    m.put("after", sums(d.rebuilt(), d.rebuiltVersion()));
    return m;
  }

  private static Map<String, Object> sums(BalanceSums s, long version) {
    Map<String, Object> m = new LinkedHashMap<>();
    m.put("postedDebits", s.postedDebits());
    m.put("postedCredits", s.postedCredits());
    m.put("pendingDebits", s.pendingDebits());
    m.put("pendingCredits", s.pendingCredits());
    m.put("version", version);
    return m;
  }

  @SuppressWarnings("unchecked")
  private static BalanceDifference fromJson(Map<String, Object> m) {
    Map<String, Object> before = (Map<String, Object>) m.get("before");
    Map<String, Object> after = (Map<String, Object>) m.get("after");
    return new BalanceDifference(
        AccountId.of(UUID.fromString((String) m.get("accountId"))),
        sums(before),
        number(before, "version"),
        sums(after),
        number(after, "version"));
  }

  private static BalanceSums sums(Map<String, Object> m) {
    return new BalanceSums(
        number(m, "postedDebits"),
        number(m, "postedCredits"),
        number(m, "pendingDebits"),
        number(m, "pendingCredits"));
  }

  private static long number(Map<String, Object> m, String key) {
    return ((Number) m.get(key)).longValue();
  }
}
