package com.ledgerline.events;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.security.Scope;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.TreeSet;
import java.util.UUID;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.atomic.AtomicBoolean;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

class MerchantActivityProjectionIT extends EventsIntegrationTest {

  private static final String PROJECTION = "/v1/admin/projections/merchant-activity";

  @Test
  void activityIsPagedByKeysetInOccurrenceOrder() {
    PaymentFixture f = fixture(250, "0.10", "500.00");
    UUID card =
        id(createPayment(key(), cardPayment(f.merchantId(), "20.00", "tok_visa_ok", "AUTOMATIC")));
    awaitStatus(card, "CAPTURED", Duration.ofSeconds(10));
    awaitRefund(id(refund(card, key(), "5.00")), "SUCCEEDED", Duration.ofSeconds(10));
    UUID wallet =
        id(createPayment(key(), walletPayment(f.merchantId(), "7.00", f.wallet(), "AUTOMATIC")));
    awaitProjectionCaughtUp(f.merchantId(), 2);
    long events =
        eventsCount(
            "SELECT count(*) FROM ledger.payment_events WHERE payment_id IN (?, ?)", card, wallet);

    List<JsonNode> items = new ArrayList<>();
    String cursor = null;
    int pages = 0;
    do {
      Response page =
          get(
              "/v1/merchants/"
                  + f.merchantId()
                  + "/activity?limit=3"
                  + (cursor == null ? "" : "&cursor=" + cursor),
              admin);
      assertThat(page.status()).as(page.text()).isEqualTo(200);
      assertThat(page.json().path("lagEvents").asLong()).isGreaterThanOrEqualTo(0);
      page.json().path("items").forEach(items::add);
      cursor =
          page.json().path("nextCursor").isNull()
              ? null
              : page.json().path("nextCursor").asString();
      pages++;
    } while (cursor != null);
    assertThat(items).hasSize((int) events);
    assertThat(pages).isGreaterThanOrEqualTo(3);
    assertThat(items.stream().map(i -> i.path("eventId").asString()).distinct())
        .hasSize(items.size());
    for (int i = 1; i < items.size(); i++) {
      assertThat(items.get(i).path("occurredAt").asString())
          .isGreaterThanOrEqualTo(items.get(i - 1).path("occurredAt").asString());
    }
    JsonNode refunded =
        items.stream()
            .filter(i -> "RefundStatusChanged".equals(i.path("eventType").asString()))
            .filter(i -> "SUCCEEDED".equals(i.path("refundStatus").asString()))
            .findFirst()
            .orElseThrow();
    assertThat(refunded.path("refunded").path("amount").asString()).isEqualTo("5.00");
    assertThat(refunded.path("status").asString()).isEqualTo("PARTIALLY_REFUNDED");
  }

  @Test
  void aRebuildFromTheEarliestOffsetEqualsTheLiveProjectionAndSwitchesReadsAtomically()
      throws Exception {
    PaymentFixture f = fixture(100, "0.00", "500.00");
    for (int i = 0; i < 5; i++) {
      UUID p =
          id(createPayment(key(), walletPayment(f.merchantId(), "3.00", f.wallet(), "AUTOMATIC")));
      if (i % 2 == 0) {
        awaitRefund(id(refund(p, key(), "1.00")), "SUCCEEDED", Duration.ofSeconds(10));
      }
    }
    awaitProjectionCaughtUp(f.merchantId(), 5);
    long merchantEvents =
        eventsCount(
            "SELECT count(*) FROM ledger.payment_events e JOIN ledger.payment_intents p ON p.id ="
                + " e.payment_id WHERE p.merchant_id = ?",
            f.merchantId());
    int liveVersion = get(PROJECTION, admin).json().path("activeVersion").asInt();
    Set<String> live = projectionRows(liveVersion);

    AtomicBoolean reading = new AtomicBoolean(true);
    ConcurrentLinkedQueue<String> observations = new ConcurrentLinkedQueue<>();
    Thread reader =
        Thread.ofPlatform()
            .start(() -> {
              while (reading.get()) {
                Response page =
                    get("/v1/merchants/" + f.merchantId() + "/activity?limit=200", admin);
                observations.add(
                    page.json().path("projectionVersion").asInt()
                        + ":"
                        + page.json().path("items").size());
              }
            });

    Response started = post(PROJECTION + "/rebuilds", admin, null);
    assertThat(started.status()).as(started.text()).isEqualTo(202);
    String location = started.headers().getLocation().getPath();
    int rebuiltVersion = started.json().path("projectionVersion").asInt();
    assertThat(rebuiltVersion).isGreaterThan(liveVersion);
    Response second = post(PROJECTION + "/rebuilds", admin, null);
    assertThat(second.status()).as(second.text()).isEqualTo(409);

    await(
        "rebuild switched",
        Duration.ofSeconds(180),
        () -> "SWITCHED".equals(get(location, admin).json().path("status").asString()));
    reading.set(false);
    reader.join(30_000);

    assertThat(get(PROJECTION, admin).json().path("activeVersion").asInt())
        .isEqualTo(rebuiltVersion);
    assertThat(observations).isNotEmpty();
    for (String o : observations) {
      String[] parts = o.split(":");
      assertThat(Integer.parseInt(parts[1]))
          .as("items seen in version %s", parts[0])
          .isEqualTo((int) merchantEvents);
      assertThat(Integer.parseInt(parts[0])).isIn(liveVersion, rebuiltVersion);
    }
    assertThat(projectionRows(rebuiltVersion)).containsAll(live);
    assertThat(activity.health(java.util.Optional.empty()).mismatches()).isEmpty();
    await(
        "previous version deleted",
        Duration.ofSeconds(60),
        () ->
            eventsCount(
                    "SELECT count(*) FROM ledger.merchant_activity WHERE projection_version = ?",
                    liveVersion)
                == 0);
    Response health = get(PROJECTION + "/health?merchantId=" + f.merchantId(), admin);
    assertThat(health.json().path("healthy").asBoolean()).as(health.text()).isTrue();
  }

  @Test
  void projectionAdministrationRequiresAnUnrestrictedAdminKeyAndActivityIsLedgerScoped() {
    PaymentFixture f = fixture(100, "0.00", "500.00");
    PaymentFixture other = fixture(100, "0.00", "500.00");
    String restricted =
        issueKeyForLedger(f.ledger().ledgerId(), Scope.LEDGER_READ, Scope.LEDGER_ADMIN).token();
    assertThat(get(PROJECTION, restricted).status()).isEqualTo(403);
    assertThat(get(PROJECTION, restricted).code()).isEqualTo("LEDGER_RESTRICTED_KEY");
    assertThat(post(PROJECTION + "/rebuilds", restricted, null).status()).isEqualTo(403);
    assertThat(get("/v1/merchants/" + f.merchantId() + "/activity", restricted).status())
        .isEqualTo(200);
    assertThat(get("/v1/merchants/" + other.merchantId() + "/activity", restricted).status())
        .isEqualTo(404);
    String reader = issueKey(Scope.LEDGER_READ);
    assertThat(get(PROJECTION, reader).status()).isEqualTo(403);
    assertThat(get("/v1/merchants/" + f.merchantId() + "/activity?limit=0", admin).code())
        .isEqualTo("INVALID_PARAMETER");
    assertThat(
            get("/v1/merchants/" + f.merchantId() + "/activity?cursor=not-a-cursor", admin)
                .status())
        .isEqualTo(400);
  }

  private static Set<String> projectionRows(int version) throws SQLException {
    try (Connection c = connectToEventsAsOwner();
        PreparedStatement s =
            c.prepareStatement(
                "SELECT concat_ws('|', event_id, merchant_id, ledger_id, payment_id,"
                    + " aggregate_version, event_type, refund_id, refund_status, from_status,"
                    + " status, cause, method, amount_minor, captured_amount_minor, fee_minor,"
                    + " refund_amount_minor, refunded_minor, currency, occurred_at)"
                    + " FROM ledger.merchant_activity WHERE projection_version = ?")) {
      s.setInt(1, version);
      Set<String> rows = new TreeSet<>();
      try (ResultSet rs = s.executeQuery()) {
        while (rs.next()) {
          rows.add(rs.getString(1));
        }
      }
      return rows;
    }
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
