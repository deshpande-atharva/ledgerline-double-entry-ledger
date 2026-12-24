package com.ledgerline.api;

import com.ledgerline.consumer.BrokerUnavailableException;
import com.ledgerline.consumer.DeadLetterService;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.util.function.Supplier;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Event operations")
class DeadLetterController {

  private static final int MAX_LIST = 500;

  private final DeadLetterService deadLetters;

  DeadLetterController(DeadLetterService deadLetters) {
    this.deadLetters = deadLetters;
  }

  @Operation(
      summary = "List dead-lettered records of an event topic",
      description =
          "Records that a consumer could not apply after its retries, or could not read at all,"
              + " oldest first per partition, with the failure and whether they were replayed."
              + " Requires scope ledger:admin and a key not restricted to a ledger.")
  @GetMapping(path = "/v1/admin/dead-letters", produces = MediaType.APPLICATION_JSON_VALUE)
  DeadLetterListResponse list(
      @Parameter(description = "The original topic, for example ledgerline.payments") @RequestParam
          String topic,
      @Parameter(description = "Most records returned, 1 to 500") @RequestParam(required = false)
          Integer limit,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    AdminAccess.requireUnrestricted(principal);
    requireTopic(topic);
    int size = limit == null ? 100 : limit;
    if (size < 1 || size > MAX_LIST) {
      throw ApiException.badRequest("INVALID_PARAMETER", "limit must be between 1 and " + MAX_LIST);
    }
    return new DeadLetterListResponse(
        topic,
        broker(() -> deadLetters.list(topic, size)).stream()
            .map(d ->
                new DeadLetterListResponse.Item(
                    d.topic(),
                    d.partition(),
                    d.offset(),
                    d.timestamp(),
                    d.eventId().orElse(null),
                    d.eventType().orElse(null),
                    d.failure().orElse(null),
                    d.replayed()))
            .toList());
  }

  @Operation(
      summary = "Replay dead-lettered records to their original topic",
      description =
          "Republishes the records of one dead-letter partition in an inclusive offset range, with"
              + " their original key, value and headers, once the cause of the failure is fixed."
              + " Records already replayed are skipped, so a request can be repeated safely;"
              + " consumers also deduplicate by event id. Requires scope ledger:admin and a key not"
              + " restricted to a ledger.")
  @PostMapping(
      path = "/v1/admin/dead-letter-replays",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  DeadLetterReplayResponse replay(
      @Valid @RequestBody DeadLetterReplayRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    AdminAccess.requireUnrestricted(principal);
    requireTopic(request.topic());
    if (request.toOffset() < request.fromOffset()) {
      throw ApiException.badRequest("INVALID_PARAMETER", "toOffset must not be below fromOffset");
    }
    DeadLetterService.ReplayResult result =
        broker(() ->
            deadLetters.replay(
                principal.keyId(),
                request.topic(),
                request.partition(),
                request.fromOffset(),
                request.toOffset()));
    return new DeadLetterReplayResponse(
        result.replayId(),
        request.topic(),
        request.partition(),
        result.replayed(),
        result.skipped());
  }

  private static void requireTopic(String topic) {
    if (!EventTopics.ALL.contains(topic)) {
      throw ApiException.badRequest(
          "UNKNOWN_TOPIC", "topic must be one of " + String.join(", ", EventTopics.ALL));
    }
  }

  private static <T> T broker(Supplier<T> call) {
    try {
      return call.get();
    } catch (BrokerUnavailableException e) {
      throw new ApiException(
          HttpStatus.SERVICE_UNAVAILABLE,
          "EVENT_BROKER_UNAVAILABLE",
          "the event broker could not be reached");
    }
  }
}
