package com.ledgerline.security;

import org.springframework.security.authentication.AbstractAuthenticationToken;
import org.springframework.security.core.authority.SimpleGrantedAuthority;

/** A request authenticated by an API key. It carries no credentials after authentication. */
final class ApiKeyAuthentication extends AbstractAuthenticationToken {

  private static final long serialVersionUID = 1L;

  private final transient ApiKeyPrincipal principal;

  ApiKeyAuthentication(ApiKeyPrincipal principal) {
    super(
        principal.scopes().stream()
            .map(scope -> new SimpleGrantedAuthority(scope.authority()))
            .toList());
    this.principal = principal;
    setAuthenticated(true);
  }

  @Override
  public Object getCredentials() {
    return null;
  }

  @Override
  public ApiKeyPrincipal getPrincipal() {
    return principal;
  }

  @Override
  public String getName() {
    return principal.keyId().toString();
  }
}
