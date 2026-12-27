package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.approvals.application.ApprovalService;
import com.ledgerline.security.Scope;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;

/** A request nobody decides before its expiry can no longer be approved and is expired once. */
class ApprovalExpiryIT extends ApiIntegrationTest {

  @DynamicPropertySource
  static void approvalProperties(DynamicPropertyRegistry registry) {
    registry.add("ledgerline.approvals.time-to-live", () -> "2s");
  }

  @Autowired ApprovalService approvals;

  @Test
  void anUndecidedRequestExpiresAndCannotBeApprovedAfterwards() throws Exception {
    String admin = allScopesKey();
    LedgerFixture ledger = createLedger(admin, "USD");
    Response proposed =
        call(
            org.springframework.http.HttpMethod.POST,
            "/v1/ledgers/" + ledger.ledgerId() + "/approval-requests",
            admin,
            java.util.Map.of("Idempotency-Key", UUID.randomUUID().toString()),
            """
            {"action":"ADJUSTMENT","reason":"suspense clean-up","adjustment":{"entries":[\
            {"accountId":"%s","direction":"DEBIT","amount":{"amount":"1.00","currency":"USD"}},\
            {"accountId":"%s","direction":"CREDIT","amount":{"amount":"1.00","currency":"USD"}}]}}\
            """
                .formatted(ledger.account("WRITE_OFF_EXPENSE"), ledger.account("SUSPENSE")));
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);
    String requestId = proposed.json().path("id").asString();
    String approver = issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE);

    Thread.sleep(2_500);
    Response late =
        postIdempotent(
            "/v1/approval-requests/" + requestId + "/approve",
            approver,
            UUID.randomUUID().toString(),
            null);
    assertThat(late.status()).as(late.text()).isEqualTo(409);
    assertThat(late.code()).isEqualTo("APPROVAL_REQUEST_EXPIRED");

    assertThat(approvals.expireDue(1_000)).isPositive();
    Response expired = get("/v1/approval-requests/" + requestId, admin);
    assertThat(expired.json().path("status").asString()).isEqualTo("EXPIRED");
    assertThat(expired.json().path("decidedBy").isNull()).isTrue();
    assertThat(approvals.expireDue(1_000)).isZero();
    Response afterwards =
        postIdempotent(
            "/v1/approval-requests/" + requestId + "/reject",
            approver,
            UUID.randomUUID().toString(),
            null);
    assertThat(afterwards.code()).isEqualTo("APPROVAL_REQUEST_DECIDED");
  }
}
