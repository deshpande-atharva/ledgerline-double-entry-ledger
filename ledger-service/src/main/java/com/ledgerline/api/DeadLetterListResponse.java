package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;

record DeadLetterListResponse(String topic, List<Item> records) {

  record Item(
      String deadLetterTopic,
      int partition,
      long offset,
      Instant timestamp,
      @Schema(nullable = true) String eventId,
      @Schema(nullable = true) String eventType,
      @Schema(nullable = true) String failure,
      boolean replayed) {}
}
