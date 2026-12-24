package com.ledgerline.payments.application;

import java.util.UUID;

/**
 * Called before a stored callback is processed. The default does nothing; a replacement bean can
 * fail processing at that point to exercise the inbox retry.
 */
public interface CallbackProcessingObserver {

  CallbackProcessingObserver NONE = callbackId -> {};

  void beforeProcessing(UUID callbackId);
}
