package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.List;
import java.util.Objects;
import java.util.Optional;

/**
 * A request to post a balanced transaction. A missing effective time means "now". The external
 * reference and metadata are optional and stored with the transaction unchanged; metadata is a JSON
 * object in its serialized form.
 */
public record PostingCommand(
    LedgerId ledgerId,
    String description,
    Instant effectiveAt,
    List<EntryLine> lines,
    String externalReference,
    String metadataJson) {

  public static final int MAX_EXTERNAL_REFERENCE_LENGTH = 128;

  public PostingCommand {
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(lines, "lines");
    lines = List.copyOf(lines);
    if (externalReference != null
        && (externalReference.isEmpty()
            || externalReference.length() > MAX_EXTERNAL_REFERENCE_LENGTH)) {
      throw new IllegalArgumentException(
          "External reference must be 1 to " + MAX_EXTERNAL_REFERENCE_LENGTH + " characters");
    }
  }

  public PostingCommand(
      LedgerId ledgerId, String description, Instant effectiveAt, List<EntryLine> lines) {
    this(ledgerId, description, effectiveAt, lines, null, null);
  }

  public Optional<Instant> effectiveAtIfSet() {
    return Optional.ofNullable(effectiveAt);
  }
}
