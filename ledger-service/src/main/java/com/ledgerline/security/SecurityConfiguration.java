package com.ledgerline.security;

import jakarta.servlet.DispatcherType;
import org.springframework.boot.autoconfigure.condition.ConditionalOnWebApplication;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.http.HttpMethod;
import org.springframework.http.HttpStatus;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.annotation.web.configurers.AbstractHttpConfigurer;
import org.springframework.security.config.http.SessionCreationPolicy;
import org.springframework.security.web.SecurityFilterChain;
import org.springframework.security.web.authentication.AnonymousAuthenticationFilter;

/**
 * Stateless API-key security. CSRF protection is disabled because no endpoint uses cookies or
 * sessions: a cross-site request cannot attach the bearer token, which is the only credential.
 */
@Configuration(proxyBeanMethods = false)
@ConditionalOnWebApplication(type = ConditionalOnWebApplication.Type.SERVLET)
class SecurityConfiguration {

  private static final String READ = Scope.LEDGER_READ.authority();
  private static final String POST = Scope.LEDGER_POST.authority();
  private static final String ADMIN = Scope.LEDGER_ADMIN.authority();
  private static final String APPROVE = Scope.LEDGER_APPROVE.authority();

  @Bean
  SecurityFilterChain apiSecurity(
      HttpSecurity http, ApiKeyService apiKeys, ProblemResponseWriter problems) throws Exception {
    http.csrf(AbstractHttpConfigurer::disable)
        .httpBasic(AbstractHttpConfigurer::disable)
        .formLogin(AbstractHttpConfigurer::disable)
        .logout(AbstractHttpConfigurer::disable)
        .requestCache(AbstractHttpConfigurer::disable)
        .sessionManagement(s -> s.sessionCreationPolicy(SessionCreationPolicy.STATELESS))
        .addFilterBefore(
            new ApiKeyAuthenticationFilter(apiKeys, problems), AnonymousAuthenticationFilter.class)
        .exceptionHandling(e ->
            e.authenticationEntryPoint((request, response, ex) ->
                    problems.write(
                        request,
                        response,
                        HttpStatus.UNAUTHORIZED,
                        "UNAUTHENTICATED",
                        "A bearer API key is required"))
                .accessDeniedHandler((request, response, ex) ->
                    problems.write(
                        request,
                        response,
                        HttpStatus.FORBIDDEN,
                        "INSUFFICIENT_SCOPE",
                        "The API key lacks the scope this operation requires")))
        .authorizeHttpRequests(a ->
            a.dispatcherTypeMatchers(DispatcherType.ERROR)
                .permitAll()
                .requestMatchers(HttpMethod.GET, "/actuator/health")
                .permitAll()
                .requestMatchers(HttpMethod.POST, "/v1/processor-callbacks/*")
                .permitAll()
                .requestMatchers("/actuator/prometheus")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.POST, "/v1/ledgers")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.POST, "/v1/ledgers/*/verification-runs")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.POST, "/v1/ledgers/*/accounts")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.POST, "/v1/ledgers/*/periods")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.POST, "/v1/periods/*/close")
                .hasAuthority(ADMIN)
                .requestMatchers(
                    HttpMethod.GET, "/v1/verification-runs/*", "/v1/balance-rebuilds/*")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.POST, "/v1/ledgers/*/transactions")
                .hasAuthority(POST)
                .requestMatchers(HttpMethod.POST, "/v1/ledgers/*/holds")
                .hasAuthority(POST)
                .requestMatchers(HttpMethod.POST, "/v1/holds/*/capture", "/v1/holds/*/release")
                .hasAuthority(POST)
                .requestMatchers(HttpMethod.POST, "/v1/transactions/*/reversal")
                .hasAuthority(POST)
                .requestMatchers(HttpMethod.POST, "/v1/ledgers/*/fx-conversions")
                .hasAuthority(POST)
                .requestMatchers(
                    HttpMethod.POST,
                    "/v1/processor-integrations",
                    "/v1/ledgers/*/merchants",
                    "/v1/ledgers/*/processors",
                    "/v1/ledgers/*/balance-rebuilds")
                .hasAuthority(ADMIN)
                .requestMatchers(
                    HttpMethod.POST,
                    "/v1/payments",
                    "/v1/payments/*/capture",
                    "/v1/payments/*/cancel",
                    "/v1/payments/*/refunds")
                .hasAuthority(POST)
                .requestMatchers(
                    HttpMethod.POST,
                    "/v1/merchants/*/webhook-endpoints",
                    "/v1/webhook-endpoints/*/secret-rotations",
                    "/v1/webhook-endpoints/*/test",
                    "/v1/webhook-deliveries/*/redeliveries")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.PATCH, "/v1/webhook-endpoints/*")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.GET, "/v1/processor-integrations/**")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.PUT, "/v1/processor-integrations/**")
                .hasAuthority(ADMIN)
                .requestMatchers("/v1/business-calendars/**", "/v1/business-calendars")
                .hasAuthority(ADMIN)
                .requestMatchers("/v1/settlement-jobs/**", "/v1/settlement-jobs")
                .hasAuthority(ADMIN)
                .requestMatchers(
                    "/v1/payout-jobs/**",
                    "/v1/payout-jobs",
                    "/v1/payout-files/**",
                    "/v1/merchants/*/payout-settings",
                    "/v1/ledgers/*/payout-incidents",
                    "/v1/payout-incidents/**")
                .hasAuthority(ADMIN)
                .requestMatchers(
                    HttpMethod.POST,
                    "/v1/payouts/*/paid",
                    "/v1/payouts/*/returned",
                    "/v1/payouts/*/cancel")
                .hasAuthority(ADMIN)
                .requestMatchers(
                    HttpMethod.POST,
                    "/v1/ledgers/*/inbound-files",
                    "/v1/ledgers/*/inbound-files/*/reconcile",
                    "/v1/ledgers/*/reconciliation-breaks/*/resolve")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.PUT, "/v1/ledgers/*/reconciliation-settings")
                .hasAuthority(ADMIN)
                .requestMatchers(
                    HttpMethod.POST,
                    "/v1/ledgers/*/approval-requests",
                    "/v1/reconciliation-breaks/*/manual-match-requests")
                .hasAuthority(ADMIN)
                .requestMatchers(
                    HttpMethod.POST,
                    "/v1/approval-requests/*/approve",
                    "/v1/approval-requests/*/reject")
                .hasAuthority(APPROVE)
                .requestMatchers(
                    HttpMethod.GET, "/v1/ledgers/*/approval-requests", "/v1/approval-requests/*")
                .hasAnyAuthority(ADMIN, APPROVE)
                .requestMatchers("/v1/admin/**")
                .hasAuthority(ADMIN)
                .requestMatchers(HttpMethod.GET, "/v1/**")
                .hasAuthority(READ)
                .anyRequest()
                .authenticated());
    return http.build();
  }
}
