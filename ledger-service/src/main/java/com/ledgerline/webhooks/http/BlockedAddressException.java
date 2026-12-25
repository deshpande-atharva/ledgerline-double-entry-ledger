package com.ledgerline.webhooks.http;

import com.ledgerline.webhooks.domain.AddressPolicy;
import java.net.UnknownHostException;

/** A host resolved to an address that may not receive webhooks; no connection was attempted. */
final class BlockedAddressException extends UnknownHostException {

  private static final long serialVersionUID = 1L;

  private final AddressPolicy.Blocked reason;

  BlockedAddressException(AddressPolicy.Blocked reason) {
    super("the host resolves to a blocked address (" + reason + ")");
    this.reason = reason;
  }

  AddressPolicy.Blocked reason() {
    return reason;
  }
}
