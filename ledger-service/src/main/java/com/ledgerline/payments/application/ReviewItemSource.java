package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.ReviewSeverity;
import java.util.Map;

/**
 * A module that contributes open review items to the database-wide review-items gauge. Payments own
 * the gauge; other modules implement this interface so that payments never depend on them.
 */
public interface ReviewItemSource {

  /** Open review items of this module by severity, read in a transaction of their own. */
  Map<ReviewSeverity, Long> reviewItemCounts();
}
