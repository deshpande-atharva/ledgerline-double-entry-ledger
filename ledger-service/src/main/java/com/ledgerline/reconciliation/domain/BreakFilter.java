package com.ledgerline.reconciliation.domain;

import java.util.Optional;
import java.util.UUID;

/** Filters of the break list; an empty value does not filter. */
public record BreakFilter(
    Optional<Boolean> open,
    Optional<FileKind> fileKind,
    Optional<BreakKind> kind,
    Optional<String> currency,
    Optional<UUID> fileId) {}
