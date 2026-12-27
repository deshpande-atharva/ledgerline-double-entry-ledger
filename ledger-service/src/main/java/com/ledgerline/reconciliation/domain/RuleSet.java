package com.ledgerline.reconciliation.domain;

/**
 * The version of the reconciliation matching and classification rules. Every classification,
 * expectation and break records it; the same inputs reconciled under the same version give the same
 * classifications. Any change to how lines are matched or classified changes the version.
 */
public final class RuleSet {

  public static final String VERSION = "recon-1";

  private RuleSet() {}
}
