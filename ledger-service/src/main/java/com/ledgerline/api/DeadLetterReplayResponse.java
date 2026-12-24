package com.ledgerline.api;

import java.util.List;
import java.util.UUID;

record DeadLetterReplayResponse(
    UUID replayId, String topic, int partition, List<Long> replayed, List<Long> skipped) {}
