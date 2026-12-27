package com.ledgerline.reconciliation.application;

import java.nio.file.Path;
import java.time.Duration;
import java.util.List;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * File ingestion and reconciliation.
 *
 * @param maxFileBytes the largest inbound file accepted, at most 10 MiB (the database's bound)
 * @param missingGraceDays how many calendar days an expected settlement item, batch deposit or
 *     payout debit missing from a reconciled file stays pending before it becomes a break; it is
 *     checked when a later file of the same kind is reconciled, so a counterpart that arrives on
 *     the next file clears it first
 * @param depositOverdueThreshold how long a closed settlement batch may wait for its matched bank
 *     deposit before it becomes a HIGH review item
 * @param payoutDebitOverdueThreshold how long a PAID payout may wait for its matched bank debit
 *     before it becomes a HIGH review item
 * @param breakAgeThreshold how long a break may stay open before it becomes a HIGH review item
 * @param ambiguousBreakThreshold how long an AMBIGUOUS_MATCH break may wait for a decision before
 *     it becomes a HIGH review item
 * @param bankFeeRules the bank fee lines that are expected and posted to bank fee expense
 * @param matching the matching of lines whose reference leads nowhere
 * @param poller the inbound directory poller
 */
@ConfigurationProperties("ledgerline.reconciliation")
public record ReconciliationProperties(
    @DefaultValue("10485760") int maxFileBytes,
    @DefaultValue("1") int missingGraceDays,
    @DefaultValue("3d") Duration depositOverdueThreshold,
    @DefaultValue("3d") Duration payoutDebitOverdueThreshold,
    @DefaultValue("7d") Duration breakAgeThreshold,
    @DefaultValue("2d") Duration ambiguousBreakThreshold,
    @DefaultValue List<FeeRule> bankFeeRules,
    @DefaultValue Matching matching,
    @DefaultValue Poller poller) {

  public ReconciliationProperties {
    if (maxFileBytes < 1 || maxFileBytes > 10_485_760) {
      throw new IllegalArgumentException("max-file-bytes must be between 1 and 10485760");
    }
    if (missingGraceDays < 0 || missingGraceDays > 30) {
      throw new IllegalArgumentException("missing-grace-days must be between 0 and 30");
    }
    bankFeeRules = List.copyOf(bankFeeRules);
  }

  /**
   * A bank fee line Ledgerline expects: a debit from {@code source} whose description starts with
   * {@code descriptionPrefix} and whose amount is at most {@code maxAmountMinor}.
   */
  public record FeeRule(String source, String descriptionPrefix, long maxAmountMinor) {

    public boolean matches(String fileSource, String description, long amountMinor) {
      return source.equals(fileSource)
          && description.startsWith(descriptionPrefix)
          && amountMinor < 0
          && -amountMinor <= maxAmountMinor;
    }
  }

  /**
   * The composite and many-to-one passes. Changing a value changes classifications, so the values
   * are recorded with every stored candidate.
   *
   * @param windowBusinessDays how many business days a line's date may lie from a subject's
   *     expected date
   * @param maxSubjects the most subjects one many-to-one candidate combines, 1 to 3; 1 turns the
   *     many-to-one pass off
   * @param poolLimit the most subjects, nearest in date, a many-to-one search combines
   * @param maxCandidates the most candidates stored with one ambiguous line
   */
  public record Matching(
      @DefaultValue("2") int windowBusinessDays,
      @DefaultValue("3") int maxSubjects,
      @DefaultValue("12") int poolLimit,
      @DefaultValue("10") int maxCandidates) {

    public Matching {
      if (windowBusinessDays < 0 || windowBusinessDays > 10) {
        throw new IllegalArgumentException("window-business-days must be between 0 and 10");
      }
      if (maxSubjects < 1 || maxSubjects > 3) {
        throw new IllegalArgumentException("max-subjects must be between 1 and 3");
      }
      if (poolLimit < 1 || poolLimit > 40) {
        throw new IllegalArgumentException("pool-limit must be between 1 and 40");
      }
      if (maxCandidates < 1 || maxCandidates > 100) {
        throw new IllegalArgumentException("max-candidates must be between 1 and 100");
      }
    }
  }

  /**
   * Polls {@code directory/inbox/<ledgerId>/<KIND>/<source>/} for files, registers each through the
   * same service as the upload API, and moves it to {@code processed/} or {@code rejected/} under
   * the same relative path.
   */
  public record Poller(
      @DefaultValue("false") boolean enabled,
      @DefaultValue("inbound-files") Path directory,
      @DefaultValue("PT1M") Duration interval) {}
}
