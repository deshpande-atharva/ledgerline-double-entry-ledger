package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.List;
import java.util.Objects;
import java.util.Optional;

/** A request to post a balanced transaction. A missing effective time means "now". */
public record PostingCommand(
    LedgerId ledgerId, String description, Instant effectiveAt, List<EntryLine> lines) {

  public PostingCommand {
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(lines, "lines");
    lines = List.copyOf(lines);
  }

  public Optional<Instant> effectiveAtIfSet() {
    return Optional.ofNullable(effectiveAt);
  }
}
