package com.ledgerline.security;

import java.sql.Array;
import java.util.Arrays;
import java.util.EnumSet;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import java.util.stream.Collectors;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
class ApiKeyRepository {

  record StoredKey(
      UUID id, String name, byte[] secretHash, Set<Scope> scopes, UUID ledgerId, boolean revoked) {}

  private final JdbcClient jdbc;

  ApiKeyRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  void insert(UUID id, String name, byte[] secretHash, Set<Scope> scopes, UUID ledgerId) {
    String scopeArray =
        scopes.stream().map(Scope::value).sorted().collect(Collectors.joining(",", "{", "}"));
    jdbc.sql(
            "INSERT INTO ledger.api_keys (id, name, secret_hash, scopes, ledger_id)"
                + " VALUES (:id, :name, :hash, CAST(:scopes AS text[]), :ledgerId)")
        .param("id", id)
        .param("name", name)
        .param("hash", secretHash)
        .param("scopes", scopeArray)
        .param("ledgerId", ledgerId)
        .update();
  }

  Optional<StoredKey> find(UUID id) {
    return jdbc.sql(
            "SELECT id, name, secret_hash, scopes, ledger_id, revoked_at IS NOT NULL AS revoked"
                + " FROM ledger.api_keys WHERE id = :id")
        .param("id", id)
        .query((rs, n) -> {
          Array array = rs.getArray("scopes");
          Set<Scope> scopes = EnumSet.noneOf(Scope.class);
          Arrays.stream((String[]) array.getArray())
              .forEach(value -> Scope.fromValue(value).ifPresent(scopes::add));
          return new StoredKey(
              rs.getObject("id", UUID.class),
              rs.getString("name"),
              rs.getBytes("secret_hash"),
              scopes,
              rs.getObject("ledger_id", UUID.class),
              rs.getBoolean("revoked"));
        })
        .optional();
  }
}
