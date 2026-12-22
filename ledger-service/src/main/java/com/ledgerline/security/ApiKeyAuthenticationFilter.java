package com.ledgerline.security;

import jakarta.servlet.FilterChain;
import jakarta.servlet.ServletException;
import jakarta.servlet.http.HttpServletRequest;
import jakarta.servlet.http.HttpServletResponse;
import java.io.IOException;
import java.util.Optional;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpStatus;
import org.springframework.security.core.context.SecurityContext;
import org.springframework.security.core.context.SecurityContextHolder;
import org.springframework.security.core.context.SecurityContextHolderStrategy;
import org.springframework.web.filter.OncePerRequestFilter;

/**
 * Authenticates {@code Authorization: Bearer ll_...} headers. A request without the header
 * continues anonymously and is rejected later if its endpoint requires authentication; a header
 * that is present but does not identify an active key is rejected immediately. The token is never
 * logged.
 */
final class ApiKeyAuthenticationFilter extends OncePerRequestFilter {

  private static final String BEARER = "Bearer ";

  private final ApiKeyService apiKeys;
  private final ProblemResponseWriter problems;
  private final SecurityContextHolderStrategy contextHolder =
      SecurityContextHolder.getContextHolderStrategy();

  ApiKeyAuthenticationFilter(ApiKeyService apiKeys, ProblemResponseWriter problems) {
    this.apiKeys = apiKeys;
    this.problems = problems;
  }

  @Override
  protected void doFilterInternal(
      HttpServletRequest request, HttpServletResponse response, FilterChain chain)
      throws ServletException, IOException {
    String header = request.getHeader(HttpHeaders.AUTHORIZATION);
    if (header == null) {
      chain.doFilter(request, response);
      return;
    }
    Optional<ApiKeyPrincipal> principal =
        header.regionMatches(true, 0, BEARER, 0, BEARER.length())
            ? apiKeys.authenticate(header.substring(BEARER.length()).trim())
            : Optional.empty();
    if (principal.isEmpty()) {
      contextHolder.clearContext();
      problems.write(
          request,
          response,
          HttpStatus.UNAUTHORIZED,
          "INVALID_API_KEY",
          "The bearer token is malformed, unknown or revoked");
      return;
    }
    SecurityContext context = contextHolder.createEmptyContext();
    context.setAuthentication(new ApiKeyAuthentication(principal.get()));
    contextHolder.setContext(context);
    try {
      chain.doFilter(request, response);
    } finally {
      contextHolder.clearContext();
    }
  }
}
