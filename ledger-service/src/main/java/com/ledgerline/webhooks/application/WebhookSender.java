package com.ledgerline.webhooks.application;

import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.WebhookUrl;
import java.util.Map;

/**
 * Sends one webhook request. Implementations resolve the host again, refuse it unless every
 * resolved address is allowed, connect only to a checked address, never follow redirects, and bound
 * the whole attempt in time. A refused address is reported as the error class {@code
 * BLOCKED_ADDRESS}.
 */
public interface WebhookSender {

  String BLOCKED_ADDRESS = "BLOCKED_ADDRESS";

  SendResult post(WebhookUrl url, byte[] body, Map<String, String> headers);
}
