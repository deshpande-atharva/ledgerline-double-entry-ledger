package com.ledgerline.reconciliation.domain;

/**
 * The version of the reconciliation matching and classification rules. Every classification,
 * expectation and break records it; the same inputs reconciled under the same version give the same
 * classifications. Any change to how lines are matched or classified changes the version.
 *
 * <p>{@code recon-1}: exact keys only. {@code recon-2}: adds the composite and many-to-one passes
 * for lines whose reference leads nowhere, and AMBIGUOUS_MATCH.
 */
public final class RuleSet {

  public static final String VERSION = "recon-2";

  private RuleSet() {}
}
