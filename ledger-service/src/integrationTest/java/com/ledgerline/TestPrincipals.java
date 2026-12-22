package com.ledgerline;

import com.ledgerline.ledger.domain.PrincipalId;
import java.util.UUID;

/** Principals for service-level tests that do not go through API authentication. */
public final class TestPrincipals {

  /** The pre-attribution system principal created by migration; it cannot authenticate. */
  public static final UUID SYSTEM_KEY_ID = new UUID(0, 0);

  public static final PrincipalId SYSTEM = PrincipalId.of(SYSTEM_KEY_ID);

  private TestPrincipals() {}
}
