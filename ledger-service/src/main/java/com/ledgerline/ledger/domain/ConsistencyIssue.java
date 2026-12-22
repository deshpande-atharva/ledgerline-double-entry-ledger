package com.ledgerline.ledger.domain;

import java.util.Map;
import java.util.Objects;

/** A stored record that violates a consistency rule, with the identifiers needed to find it. */
public record ConsistencyIssue(String reason, Map<String, String> subject) {

  public ConsistencyIssue {
    Objects.requireNonNull(reason, "reason");
    subject = Map.copyOf(subject);
  }
}
