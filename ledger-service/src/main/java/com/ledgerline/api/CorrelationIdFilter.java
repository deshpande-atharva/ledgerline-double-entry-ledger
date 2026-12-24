package com.ledgerline.api;

import com.ledgerline.shared.correlation.CorrelationContext;
import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.util.UUID;
import org.springframework.core.Ordered;
import org.springframework.core.annotation.Order;
import org.springframework.stereotype.Component;
import org.springframework.web.filter.OncePerRequestFilter;

/**
 * Sets the correlation id of each request: the caller's {@code X-Correlation-Id} if it is well
 * formed, otherwise a new one. It is echoed in the response and carried by the events the request
 * writes.
 */
@Component
@Order(Ordered.HIGHEST_PRECEDENCE)
class CorrelationIdFilter extends OncePerRequestFilter {

  static final String HEADER = "X-Correlation-Id";

  @Override
  protected void doFilterInternal(
      HttpServletRequest request, HttpServletResponse response, FilterChain chain)
      throws ServletException, IOException {
    String supplied = request.getHeader(HEADER);
    String id = CorrelationContext.isValid(supplied) ? supplied : UUID.randomUUID().toString();
    response.setHeader(HEADER, id);
    ServletException[] failure = new ServletException[1];
    try {
      CorrelationContext.run(
          id,
          () -> {
            try {
              chain.doFilter(request, response);
            } catch (IOException e) {
              throw new UncheckedIOException(e);
            } catch (ServletException e) {
              failure[0] = e;
            }
          });
    } catch (UncheckedIOException e) {
      throw e.getCause();
    }
    if (failure[0] != null) {
      throw failure[0];
    }
  }
}
