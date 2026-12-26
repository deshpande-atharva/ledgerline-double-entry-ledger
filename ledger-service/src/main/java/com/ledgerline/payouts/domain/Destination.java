package com.ledgerline.payouts.domain;

import java.util.regex.Pattern;

/**
 * Where a merchant's payouts go: an opaque synthetic token and the last four digits shown to
 * people. Bank account and routing numbers are never accepted or stored; vaulting a real
 * destination is outside this system.
 */
public record Destination(String token, String last4) {

  private static final Pattern TOKEN = Pattern.compile("dtok_[a-z0-9]{24}");
  private static final Pattern LAST4 = Pattern.compile("[0-9]{4}");

  public Destination {
    if (token == null || !TOKEN.matcher(token).matches()) {
      throw new PayoutException(
          PayoutErrorCode.INVALID_PAYOUT_SETTINGS,
          "destinationToken must be a synthetic token: dtok_ followed by 24 lowercase letters or"
              + " digits");
    }
    if (last4 == null || !LAST4.matcher(last4).matches()) {
      throw new PayoutException(
          PayoutErrorCode.INVALID_PAYOUT_SETTINGS, "destinationLast4 must be exactly 4 digits");
    }
  }
}
