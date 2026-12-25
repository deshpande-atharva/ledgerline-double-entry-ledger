package com.ledgerline.webhooks.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.webhooks.domain.WebhookUrl.Rejected;
import com.ledgerline.webhooks.domain.WebhookUrl.RejectedUrlException;
import java.net.InetAddress;
import java.util.List;
import java.util.Set;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;

class WebhookUrlTest {

  private static final Set<String> ALLOWLIST = Set.of("localhost", "127.0.0.1");

  @Test
  void anHttpsUrlIsAccepted() {
    WebhookUrl url = WebhookUrl.parse("https://Merchant.Example/hooks?x=1", Set.of());
    assertThat(url.host()).isEqualTo("merchant.example");
    assertThat(url.port()).isEqualTo(443);
    assertThat(url.allowlisted()).isFalse();
  }

  @Test
  void plainHttpIsAcceptedOnlyForAllowlistedHosts() {
    assertThat(WebhookUrl.parse("http://localhost:8089/hooks", ALLOWLIST).allowlisted()).isTrue();
    assertThat(WebhookUrl.parse("http://127.0.0.1:8089/hooks", ALLOWLIST).port()).isEqualTo(8089);
    assertRejected("http://merchant.example/hooks", ALLOWLIST, Rejected.SCHEME);
    assertRejected("http://localhost/hooks", Set.of(), Rejected.SCHEME);
  }

  @ParameterizedTest
  @CsvSource({
    "ftp://merchant.example/x, SCHEME",
    "https://user:pass@merchant.example/x, USERINFO",
    "https://user@merchant.example/x, USERINFO",
    "https://merchant.example/x#frag, FRAGMENT",
    "https://merchant.example:22/x, PORT",
    "https://merchant.example:6379/x, PORT",
    "https://merchant.example:5432/x, PORT",
    "/relative/path, MALFORMED",
    "https:///nohost, MALFORMED",
    "'not a url', MALFORMED"
  })
  void unacceptableUrls(String url, Rejected reason) {
    assertRejected(url, Set.of(), reason);
  }

  @Test
  void addressChecksExemptOnlyAllowlistedHosts() throws Exception {
    InetAddress loopback = InetAddress.getByName("127.0.0.1");
    InetAddress metadata = InetAddress.getByName("169.254.169.254");
    InetAddress publicAddress = InetAddress.getByName("93.184.216.34");
    assertThat(WebhookUrl.parse("http://localhost:1/x", ALLOWLIST).check(List.of(loopback)))
        .isEmpty();
    WebhookUrl external = WebhookUrl.parse("https://merchant.example/x", ALLOWLIST);
    assertThat(external.check(List.of(publicAddress))).isEmpty();
    assertThat(external.check(List.of(publicAddress, metadata)))
        .contains(AddressPolicy.Blocked.LINK_LOCAL);
    assertThat(
            WebhookUrl.parse("https://169.254.169.254/latest", Set.of()).check(List.of(metadata)))
        .contains(AddressPolicy.Blocked.LINK_LOCAL);
  }

  private static void assertRejected(String url, Set<String> allowlist, Rejected reason) {
    assertThatThrownBy(() -> WebhookUrl.parse(url, allowlist))
        .isInstanceOfSatisfying(
            RejectedUrlException.class, e -> assertThat(e.reason()).isEqualTo(reason));
  }
}
