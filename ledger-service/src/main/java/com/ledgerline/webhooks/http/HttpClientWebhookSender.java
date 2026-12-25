package com.ledgerline.webhooks.http;

import com.ledgerline.webhooks.application.HostResolver;
import com.ledgerline.webhooks.application.WebhookMetrics;
import com.ledgerline.webhooks.application.WebhookSender;
import com.ledgerline.webhooks.application.WebhookSettings;
import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.WebhookUrl;
import java.io.IOException;
import java.io.InputStream;
import java.net.Proxy;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.UnknownHostException;
import java.nio.ByteBuffer;
import java.nio.charset.CodingErrorAction;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.ScheduledFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import javax.net.ssl.SSLException;
import org.apache.hc.client5.http.ConnectTimeoutException;
import org.apache.hc.client5.http.DnsResolver;
import org.apache.hc.client5.http.HttpHostConnectException;
import org.apache.hc.client5.http.SchemePortResolver;
import org.apache.hc.client5.http.classic.methods.HttpPost;
import org.apache.hc.client5.http.config.ConnectionConfig;
import org.apache.hc.client5.http.config.RequestConfig;
import org.apache.hc.client5.http.impl.DefaultSchemePortResolver;
import org.apache.hc.client5.http.impl.classic.CloseableHttpClient;
import org.apache.hc.client5.http.impl.classic.HttpClients;
import org.apache.hc.client5.http.impl.io.DefaultHttpClientConnectionOperator;
import org.apache.hc.client5.http.impl.io.PoolingHttpClientConnectionManager;
import org.apache.hc.client5.http.impl.io.PoolingHttpClientConnectionManagerBuilder;
import org.apache.hc.client5.http.impl.routing.DefaultRoutePlanner;
import org.apache.hc.client5.http.io.HttpClientConnectionOperator;
import org.apache.hc.client5.http.ssl.DefaultClientTlsStrategy;
import org.apache.hc.client5.http.ssl.TlsSocketStrategy;
import org.apache.hc.core5.http.ClassicHttpResponse;
import org.apache.hc.core5.http.ContentType;
import org.apache.hc.core5.http.HttpEntity;
import org.apache.hc.core5.http.NoHttpResponseException;
import org.apache.hc.core5.http.URIScheme;
import org.apache.hc.core5.http.config.RegistryBuilder;
import org.apache.hc.core5.http.io.SocketConfig;
import org.apache.hc.core5.http.io.entity.ByteArrayEntity;
import org.apache.hc.core5.util.Timeout;
import org.springframework.beans.factory.DisposableBean;
import org.springframework.stereotype.Component;

/**
 * Posts webhooks with Apache HttpClient. Connections go only to addresses the {@link
 * ValidatingDnsResolver} approved; redirects, retries, cookies and system proxies are disabled;
 * each attempt is aborted when its total time runs out; and at most {@value #EXCERPT_BYTES} bytes
 * of the response body are read.
 */
@Component
class HttpClientWebhookSender implements WebhookSender, DisposableBean {

  static final int EXCERPT_BYTES = 256;

  private final CloseableHttpClient client;
  private final ScheduledExecutorService deadlines;
  private final long deadlineMillis;

  HttpClientWebhookSender(WebhookSettings settings, HostResolver resolver, WebhookMetrics metrics) {
    Timeout connect = Timeout.ofMilliseconds(settings.connectTimeout().toMillis());
    Timeout request = Timeout.ofMilliseconds(settings.requestTimeout().toMillis());
    PoolingHttpClientConnectionManager connections =
        new DirectConnectionManagerBuilder()
            .setDnsResolver(
                new ValidatingDnsResolver(resolver, settings.allowlistedHosts(), metrics))
            .setDefaultConnectionConfig(
                ConnectionConfig.custom()
                    .setConnectTimeout(connect)
                    .setSocketTimeout(request)
                    .build())
            .setDefaultSocketConfig(SocketConfig.custom().setSoTimeout(request).build())
            .setMaxConnTotal(200)
            .setMaxConnPerRoute(10)
            .build();
    this.client =
        HttpClients.custom()
            .setConnectionManager(connections)
            .setRoutePlanner(new DefaultRoutePlanner(DefaultSchemePortResolver.INSTANCE))
            .disableRedirectHandling()
            .disableAutomaticRetries()
            .disableCookieManagement()
            .disableAuthCaching()
            .setDefaultRequestConfig(
                RequestConfig.custom()
                    .setConnectionRequestTimeout(connect)
                    .setResponseTimeout(request)
                    .build())
            .build();
    this.deadlineMillis = settings.requestTimeout().toMillis();
    this.deadlines =
        Executors.newSingleThreadScheduledExecutor(r -> {
          Thread t = new Thread(r, "webhook-request-deadlines");
          t.setDaemon(true);
          return t;
        });
  }

  /**
   * Builds connection managers whose sockets never go through a proxy: each socket is created with
   * {@link Proxy#NO_PROXY}, so the JDK does not consult the default {@code ProxySelector} or the
   * {@code socksProxyHost} property when it connects to the address the resolver approved.
   */
  private static final class DirectConnectionManagerBuilder
      extends PoolingHttpClientConnectionManagerBuilder {

    @Override
    protected HttpClientConnectionOperator createConnectionOperator(
        SchemePortResolver ports, DnsResolver dns, TlsSocketStrategy tls) {
      TlsSocketStrategy strategy = tls != null ? tls : DefaultClientTlsStrategy.createDefault();
      return new DefaultHttpClientConnectionOperator(
          proxy -> new Socket(Proxy.NO_PROXY),
          ports,
          dns,
          RegistryBuilder.<TlsSocketStrategy>create()
              .register(URIScheme.HTTPS.id, strategy)
              .build());
    }
  }

  @Override
  public SendResult post(WebhookUrl url, byte[] body, Map<String, String> headers) {
    HttpPost post = new HttpPost(url.uri());
    headers.forEach(post::setHeader);
    post.setEntity(new ByteArrayEntity(body, ContentType.APPLICATION_JSON));
    AtomicBoolean expired = new AtomicBoolean();
    long start = System.nanoTime();
    ScheduledFuture<?> deadline =
        deadlines.schedule(
            () -> {
              expired.set(true);
              post.cancel();
            },
            deadlineMillis,
            TimeUnit.MILLISECONDS);
    try (ClassicHttpResponse response = client.executeOpen(null, post, null)) {
      int status = response.getCode();
      String excerpt = excerpt(response.getEntity());
      post.cancel();
      return SendResult.response(status, excerpt, elapsed(start));
    } catch (IOException | RuntimeException e) {
      return SendResult.error(expired.get() ? "TIMEOUT" : errorClass(e), elapsed(start));
    } finally {
      deadline.cancel(false);
    }
  }

  static String errorClass(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof BlockedAddressException) {
        return BLOCKED_ADDRESS;
      }
    }
    for (Throwable t = e; t != null; t = t.getCause()) {
      switch (t) {
        case UnknownHostException u -> {
          return "DNS_FAILURE";
        }
        case ConnectTimeoutException c -> {
          return "CONNECT_TIMEOUT";
        }
        case HttpHostConnectException h -> {
          return "CONNECTION_REFUSED";
        }
        case SocketTimeoutException s -> {
          return "TIMEOUT";
        }
        case NoHttpResponseException n -> {
          return "NO_RESPONSE";
        }
        case SSLException s -> {
          return "TLS_ERROR";
        }
        default -> {}
      }
    }
    return "CONNECTION_ERROR";
  }

  private static String excerpt(HttpEntity entity) throws IOException {
    if (entity == null) {
      return null;
    }
    byte[] bytes;
    try (InputStream in = entity.getContent()) {
      bytes = in.readNBytes(EXCERPT_BYTES);
    }
    if (bytes.length == 0) {
      return null;
    }
    String text =
        StandardCharsets.UTF_8
            .newDecoder()
            .onMalformedInput(CodingErrorAction.REPLACE)
            .onUnmappableCharacter(CodingErrorAction.REPLACE)
            .decode(ByteBuffer.wrap(bytes))
            .toString();
    StringBuilder clean = new StringBuilder(text.length());
    text.codePoints()
        .forEach(c -> clean.appendCodePoint(Character.isISOControl(c) && c != '\n' ? ' ' : c));
    return clean.toString();
  }

  private static long elapsed(long start) {
    return TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - start);
  }

  @Override
  public void destroy() throws IOException {
    deadlines.shutdownNow();
    client.close();
  }
}
