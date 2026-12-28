package com.ledgerline.chaos.api;

import java.net.http.HttpRequest;
import java.time.Duration;

/** The Ledgerline REST API as one API key sees it. */
public final class LedgerlineClient extends HttpJson {

  private final String token;

  public LedgerlineClient(String baseUrl, String token) {
    super(baseUrl, Duration.ofSeconds(30));
    this.token = token;
  }

  @Override
  protected HttpRequest.Builder request(String path) {
    return super.request(path).header("Authorization", "Bearer " + token);
  }

  public Response postKeyed(String path, Object body, String idempotencyKey) {
    return send("POST", path, body, idempotencyKey);
  }

  public Response upload(
      String ledgerId, String kind, String source, String fileName, byte[] content) {
    return multipart(
        "/v1/ledgers/" + ledgerId + "/inbound-files?kind=" + kind + "&source=" + source,
        fileName,
        content);
  }
}
