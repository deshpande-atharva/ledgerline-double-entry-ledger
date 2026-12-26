package com.ledgerline.reconciliation.domain;

import java.time.Instant;
import java.time.LocalDate;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.UUID;

/** A registered inbound file, without its content. */
public record InboundFile(
    UUID id,
    FileKind kind,
    String source,
    UUID ledgerId,
    Optional<String> currency,
    Optional<LocalDate> businessDate,
    Optional<String> formatVersion,
    String sha256,
    Optional<String> fileName,
    int sizeBytes,
    Optional<Integer> lineCount,
    OptionalLong totalMinor,
    Optional<String> reference,
    Optional<UUID> payoutFileId,
    OptionalLong openingBalanceMinor,
    OptionalLong closingBalanceMinor,
    FileStatus status,
    Optional<RejectReason> rejectReason,
    Optional<String> rejectDetail,
    Instant receivedAt,
    UUID receivedBy,
    Optional<Instant> parsedAt,
    Optional<Instant> reconciledAt,
    Optional<Instant> rejectedAt) {}
