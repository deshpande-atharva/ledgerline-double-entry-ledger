package com.ledgerline.payouts.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.ReviewItemSource;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutIntegrityIncident;
import com.ledgerline.payouts.persistence.PayoutIntegrityIncidentRepository;
import java.time.Clock;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Payout integrity incidents: payout writes rejected at commit as inconsistent after passing the
 * application's checks. Each open incident is a CRITICAL review item until a person resolves it.
 */
@Service
public class PayoutIntegrityIncidents implements ReviewItemSource {

  private final PayoutIntegrityIncidentRepository incidents;
  private final Clock clock;

  PayoutIntegrityIncidents(PayoutIntegrityIncidentRepository incidents, Clock clock) {
    this.incidents = incidents;
    this.clock = clock;
  }

  /** Records an incident in its own transaction, since the rejected write rolls back. */
  @Transactional(propagation = Propagation.REQUIRES_NEW)
  public UUID record(
      LedgerId ledgerId, UUID payoutId, String operation, String sqlState, String detail) {
    UUID id = UUID.randomUUID();
    String bounded = detail == null || detail.isBlank() ? "no detail" : detail.strip();
    incidents.insert(
        id,
        ledgerId.value(),
        payoutId,
        operation,
        sqlState,
        bounded.length() > 1000 ? bounded.substring(0, 1000) : bounded);
    return id;
  }

  @Transactional(readOnly = true)
  public List<PayoutIntegrityIncident> ofLedger(LedgerId ledgerId, boolean openOnly, int limit) {
    return incidents.ofLedger(ledgerId.value(), openOnly, limit);
  }

  @Transactional(readOnly = true)
  public PayoutIntegrityIncident incident(UUID id) {
    return incidents.find(id).orElseThrow(() -> notFound(id));
  }

  /** Resolves an open incident; resolving a resolved one returns it unchanged. */
  @Transactional
  public PayoutIntegrityIncident resolve(UUID id, PrincipalId principal, String note) {
    PayoutIntegrityIncident incident = incidents.lock(id).orElseThrow(() -> notFound(id));
    if (incident.resolvedAt().isEmpty()) {
      incidents.resolve(id, principal, note, clock.instant().truncatedTo(ChronoUnit.MICROS));
    }
    return incidents.find(id).orElseThrow();
  }

  @Override
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Map<ReviewSeverity, Long> reviewItemCounts() {
    return Map.of(ReviewSeverity.CRITICAL, incidents.countOpen());
  }

  /** The ledger's open incidents, in the caller's snapshot. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<PayoutIntegrityIncident> open(LedgerId ledgerId, int limit) {
    return incidents.ofLedger(ledgerId.value(), true, limit);
  }

  private static PayoutException notFound(UUID id) {
    return new PayoutException(
        PayoutErrorCode.PAYOUT_INCIDENT_NOT_FOUND, "payout incident " + id + " does not exist");
  }
}
