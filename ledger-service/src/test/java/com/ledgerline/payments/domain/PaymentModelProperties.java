package com.ledgerline.payments.domain;

import static org.assertj.core.api.Assertions.assertThat;

import java.math.BigInteger;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;

/**
 * Random sequences of authorize, capture, cancel and resolution steps with injected processor
 * outcomes, driven through the payment rules and compared with a deliberately naive model of the
 * card payment lifecycle and its ledger effect.
 */
class PaymentModelProperties {

  enum Kind {
    AUTHORIZE,
    CAPTURE,
    CANCEL,
    RESOLVE
  }

  record Step(Kind kind, AttemptOutcome outcome, long amount) {}

  record Scenario(long authorized, int feeBps, long feeFixed, List<Step> steps) {}

  record Effect(long gross, long fee) {}

  @Property(tries = 1000)
  void ledgerEffectsFollowOnlyConfirmedCaptures(@ForAll("scenarios") Scenario scenario) {
    Driver driver = new Driver(scenario);
    Model model = new Model(scenario);
    for (Step step : scenario.steps()) {
      driver.apply(step);
      model.apply(step);
      assertThat(driver.status.name()).as(step.toString()).isEqualTo(model.status);
    }

    assertThat(driver.effects).isEqualTo(model.effects);
    assertThat(driver.effects).hasSizeLessThanOrEqualTo(1);
    assertThat(!driver.effects.isEmpty()).isEqualTo(driver.status == PaymentStatus.CAPTURED);
    for (Effect effect : driver.effects) {
      assertThat(effect.fee()).isBetween(0L, effect.gross());
      assertThat(effect.gross()).isBetween(1L, scenario.authorized());
    }
  }

  @Provide
  Arbitrary<Scenario> scenarios() {
    Arbitrary<Step> step =
        Combinators.combine(
                Arbitraries.of(Kind.class),
                Arbitraries.of(
                    AttemptOutcome.SUCCEEDED,
                    AttemptOutcome.DECLINED,
                    AttemptOutcome.FAILED_NOT_SENT,
                    AttemptOutcome.FAILED_DEFINITE,
                    AttemptOutcome.UNKNOWN),
                Arbitraries.longs().between(-5, 12_000))
            .as(Step::new);
    return Combinators.combine(
            Arbitraries.longs().between(1, 10_000),
            Arbitraries.integers().between(0, 10_000),
            Arbitraries.longs().between(0, 500),
            step.list().ofMinSize(1).ofMaxSize(12))
        .as(Scenario::new);
  }

  /** Drives the production rules: transitions, preconditions, fees. */
  private static final class Driver {
    private final Scenario scenario;
    private PaymentStatus status = PaymentStatus.CREATED;
    private long pendingCapture;
    private final List<Effect> effects = new ArrayList<>();

    Driver(Scenario scenario) {
      this.scenario = scenario;
    }

    void apply(Step step) {
      switch (step.kind()) {
        case AUTHORIZE -> {
          if (status == PaymentStatus.CREATED) {
            send(PaymentOperation.AUTHORIZE, step.outcome(), 0);
          }
        }
        case CAPTURE -> {
          if (accepted(() -> PaymentRules.requireCapturable(payment(), step.amount()))) {
            send(PaymentOperation.CAPTURE, step.outcome(), step.amount());
          }
        }
        case CANCEL -> {
          if (accepted(() -> PaymentRules.requireAuthorized(payment()))) {
            send(PaymentOperation.CANCEL, step.outcome(), 0);
          }
        }
        case RESOLVE -> {
          Optional<PaymentOperation> pending = PaymentOperation.pendingIn(status);
          if (status.unknown() && step.outcome().recordedByProcessor()) {
            move(PaymentRules.after(pending.orElseThrow(), step.outcome()));
          }
        }
      }
    }

    private void send(PaymentOperation operation, AttemptOutcome outcome, long amount) {
      move(operation.inFlight());
      pendingCapture = amount;
      move(PaymentRules.after(operation, outcome));
    }

    private void move(PaymentStatus next) {
      assertThat(status.canMoveTo(PaymentMethod.CARD, next)).as(status + " -> " + next).isTrue();
      status = next;
      if (next == PaymentStatus.CAPTURED) {
        effects.add(
            new Effect(
                pendingCapture, Fees.fee(pendingCapture, scenario.feeBps(), scenario.feeFixed())));
      }
    }

    private Payment payment() {
      return Payments.card(status, scenario.authorized());
    }

    private static boolean accepted(Runnable check) {
      try {
        check.run();
        return true;
      } catch (PaymentException e) {
        return false;
      }
    }
  }

  /** A naive model written from the lifecycle description, sharing no code with the rules. */
  private static final class Model {
    private final Scenario scenario;
    private String status = "CREATED";
    private long pendingCapture;
    private final List<Effect> effects = new ArrayList<>();

    Model(Scenario scenario) {
      this.scenario = scenario;
    }

    void apply(Step step) {
      String o = step.outcome().name();
      switch (step.kind()) {
        case AUTHORIZE -> {
          if (status.equals("CREATED")) {
            status = authorizeResult(o);
          }
        }
        case CAPTURE -> {
          if (status.equals("AUTHORIZED")
              && step.amount() > 0
              && step.amount() <= scenario.authorized()) {
            pendingCapture = step.amount();
            if (o.equals("SUCCEEDED")) {
              capture();
            } else if (o.equals("UNKNOWN")) {
              status = "CAPTURE_UNKNOWN";
            }
          }
        }
        case CANCEL -> {
          if (status.equals("AUTHORIZED")) {
            if (o.equals("SUCCEEDED")) {
              status = "CANCELED";
            } else if (o.equals("UNKNOWN")) {
              status = "CANCEL_UNKNOWN";
            }
          }
        }
        case RESOLVE -> {
          boolean recorded =
              o.equals("SUCCEEDED") || o.equals("DECLINED") || o.equals("FAILED_DEFINITE");
          if (!recorded) {
            return;
          }
          switch (status) {
            case "AUTH_UNKNOWN" -> status = authorizeResult(o);
            case "CAPTURE_UNKNOWN" -> {
              if (o.equals("SUCCEEDED")) {
                capture();
              } else {
                status = "AUTHORIZED";
              }
            }
            case "CANCEL_UNKNOWN" -> status = o.equals("SUCCEEDED") ? "CANCELED" : "AUTHORIZED";
            default -> {}
          }
        }
      }
    }

    private static String authorizeResult(String outcome) {
      return switch (outcome) {
        case "SUCCEEDED" -> "AUTHORIZED";
        case "DECLINED" -> "DECLINED";
        case "UNKNOWN" -> "AUTH_UNKNOWN";
        default -> "FAILED";
      };
    }

    private void capture() {
      status = "CAPTURED";
      effects.add(new Effect(pendingCapture, fee(pendingCapture)));
    }

    private long fee(long amount) {
      BigInteger[] qr =
          BigInteger.valueOf(amount)
              .multiply(BigInteger.valueOf(scenario.feeBps()))
              .divideAndRemainder(BigInteger.valueOf(10_000));
      long quotient = qr[0].longValueExact();
      long twice = qr[1].longValueExact() * 2;
      if (twice > 10_000 || (twice == 10_000 && quotient % 2 == 1)) {
        quotient++;
      }
      return Math.min(quotient + scenario.feeFixed(), amount);
    }
  }
}
