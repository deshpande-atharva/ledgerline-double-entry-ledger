package com.ledgerline.payments.domain;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payments.domain.CallbackRules.Verdict;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;

/**
 * Random interleavings of card payment operations, refunds, inquiries and processor callbacks,
 * including duplicated, reordered and contradicting callbacks, driven through the payment and
 * callback rules and compared with a naive model of the lifecycle written from its description.
 *
 * <p>Every request that reaches the processor has a true outcome there. The answer the client sees
 * is either that outcome or a lost answer (unknown). Inquiries report the true outcome of an
 * operation still awaiting one; callbacks report the outcome of any operation ever sent, in any
 * order and any number of times, and sometimes contradict it.
 */
class PaymentInterleavingProperties {

  enum Kind {
    AUTHORIZE,
    CAPTURE,
    CANCEL,
    REFUND,
    INQUIRE,
    CALLBACK
  }

  record Step(
      Kind kind,
      AttemptOutcome truth,
      boolean answered,
      boolean notSent,
      long amount,
      int target,
      boolean contradict) {}

  record Scenario(long authorized, List<Step> steps) {}

  @Property(tries = 1000)
  void callbacksAndInquiriesNeverMoveAPaymentBackwardsOrRepeatAnEffect(
      @ForAll("scenarios") Scenario scenario) {
    Driver driver = new Driver(scenario.authorized());
    Model model = new Model(scenario.authorized());
    for (Step step : scenario.steps()) {
      String before = driver.snapshot();
      boolean capturedBefore = driver.status.captured();
      long refundedBefore = PaymentRules.refunded(driver.refunds);

      Verdict verdict = driver.apply(step);
      model.apply(step);

      assertThat(driver.status.name()).as(step.toString()).isEqualTo(model.status);
      assertThat(driver.effects).as(step.toString()).isEqualTo(model.effects);
      if (verdict == Verdict.NO_OP || verdict == Verdict.CONFLICT) {
        assertThat(driver.snapshot()).as("%s on %s", verdict, step).isEqualTo(before);
      }
      if (capturedBefore) {
        assertThat(driver.status.captured()).as(step.toString()).isTrue();
      }
      assertThat(PaymentRules.refunded(driver.refunds)).isGreaterThanOrEqualTo(refundedBefore);
    }

    assertThat(driver.conflicts).isEqualTo(model.conflicts);
    assertThat(driver.noOps).isEqualTo(model.noOps);
    long captures = driver.effects.stream().filter(e -> e.startsWith("CAPTURE")).count();
    assertThat(captures).isLessThanOrEqualTo(1);
    long refundedByEffects =
        driver.effects.stream()
            .filter(e -> e.startsWith("REFUND"))
            .mapToLong(e -> Long.parseLong(e.substring("REFUND ".length())))
            .sum();
    assertThat(refundedByEffects).isEqualTo(PaymentRules.refunded(driver.refunds));
    assertThat(refundedByEffects).isLessThanOrEqualTo(driver.captured);
  }

  @Provide
  Arbitrary<Scenario> scenarios() {
    Arbitrary<Step> step =
        Combinators.combine(
                Arbitraries.of(Kind.class),
                Arbitraries.of(
                    AttemptOutcome.SUCCEEDED,
                    AttemptOutcome.DECLINED,
                    AttemptOutcome.FAILED_DEFINITE),
                Arbitraries.of(true, true, false),
                Arbitraries.of(false, false, false, false, true),
                Arbitraries.longs().between(-2, 1_200),
                Arbitraries.integers().between(0, 50),
                Arbitraries.of(false, false, false, true))
            .as(Step::new);
    return Arbitraries.longs()
        .between(1, 1_000)
        .flatMap(authorized ->
            step.list().ofMinSize(1).ofMaxSize(25).map(steps -> new Scenario(authorized, steps)));
  }

  private static AttemptOutcome callbackOutcome(AttemptOutcome truth, boolean contradict) {
    if (!contradict) {
      return truth;
    }
    return truth == AttemptOutcome.SUCCEEDED
        ? AttemptOutcome.FAILED_DEFINITE
        : AttemptOutcome.SUCCEEDED;
  }

  /** Drives the production rules. */
  private static final class Driver {

    /** A request that reached the processor. */
    private static final class Sent {
      final PaymentOperation operation;
      final AttemptOutcome truth;
      final long amount;
      final int refund;
      Optional<AttemptOutcome> recorded = Optional.empty();
      boolean awaiting;

      Sent(PaymentOperation operation, AttemptOutcome truth, long amount, int refund) {
        this.operation = operation;
        this.truth = truth;
        this.amount = amount;
        this.refund = refund;
      }
    }

    private final long authorized;
    private PaymentStatus status = PaymentStatus.CREATED;
    private long captured;
    private final List<Refund> refunds = new ArrayList<>();
    private final List<Sent> sent = new ArrayList<>();
    private final List<String> effects = new ArrayList<>();
    private int conflicts;
    private int noOps;

    Driver(long authorized) {
      this.authorized = authorized;
    }

    String snapshot() {
      return status
          + " "
          + captured
          + " "
          + refunds.stream().map(r -> r.status().name()).toList()
          + " "
          + effects;
    }

    Verdict apply(Step step) {
      switch (step.kind()) {
        case AUTHORIZE -> {
          if (status == PaymentStatus.CREATED) {
            send(PaymentOperation.AUTHORIZE, step, 0, -1);
          }
        }
        case CAPTURE -> {
          if (accepted(() -> PaymentRules.requireCapturable(payment(), step.amount()))) {
            send(PaymentOperation.CAPTURE, step, step.amount(), -1);
          }
        }
        case CANCEL -> {
          if (accepted(() -> PaymentRules.requireAuthorized(payment()))) {
            send(PaymentOperation.CANCEL, step, 0, -1);
          }
        }
        case REFUND -> {
          if (accepted(() -> PaymentRules.requireRefundable(payment(), step.amount(), refunds))) {
            refunds.add(Payments.refund(step.amount(), RefundStatus.PROCESSING));
            send(PaymentOperation.REFUND, step, step.amount(), refunds.size() - 1);
          }
        }
        case INQUIRE -> {
          List<Sent> awaiting = sent.stream().filter(s -> s.awaiting).toList();
          if (!awaiting.isEmpty()) {
            Sent target = awaiting.get(step.target() % awaiting.size());
            resolve(target, target.truth);
          }
        }
        case CALLBACK -> {
          if (sent.isEmpty()) {
            return null;
          }
          Sent target = sent.get(step.target() % sent.size());
          return callback(target, callbackOutcome(target.truth, step.contradict()));
        }
      }
      return null;
    }

    private Verdict callback(Sent target, AttemptOutcome outcome) {
      ProcessorCallback callback =
          new ProcessorCallback(
              "evt",
              target.operation,
              "key",
              outcome,
              Optional.empty(),
              target.amount > 0 ? OptionalLong.of(target.amount) : OptionalLong.empty(),
              Instant.EPOCH);
      Verdict verdict =
          CallbackRules.verdict(
              target.awaiting,
              target.recorded,
              callback,
              target.amount > 0 ? OptionalLong.of(target.amount) : OptionalLong.empty());
      switch (verdict) {
        case APPLY -> resolve(target, outcome);
        case NO_OP -> noOps++;
        case CONFLICT -> conflicts++;
      }
      return verdict;
    }

    private void send(PaymentOperation operation, Step step, long amount, int refund) {
      AttemptOutcome observed;
      Sent request = null;
      if (step.notSent()) {
        observed = AttemptOutcome.FAILED_NOT_SENT;
      } else {
        request = new Sent(operation, step.truth(), amount, refund);
        sent.add(request);
        observed = step.answered() ? step.truth() : AttemptOutcome.UNKNOWN;
      }
      if (operation != PaymentOperation.REFUND) {
        move(operation.inFlight());
      }
      record(operation, request, observed, amount, refund);
    }

    private void resolve(Sent target, AttemptOutcome outcome) {
      record(target.operation, target, outcome, target.amount, target.refund);
    }

    private void record(
        PaymentOperation operation, Sent request, AttemptOutcome outcome, long amount, int refund) {
      if (request != null) {
        request.awaiting = outcome == AttemptOutcome.UNKNOWN;
        if (!request.awaiting) {
          request.recorded = Optional.of(outcome);
        }
      }
      if (operation == PaymentOperation.REFUND) {
        Refund current = refunds.get(refund);
        RefundStatus next = PaymentRules.refundAfter(outcome);
        assertThat(current.status().canMoveTo(next)).as(current.status() + " -> " + next).isTrue();
        refunds.set(refund, current.withStatus(next, Instant.EPOCH));
        if (next == RefundStatus.SUCCEEDED) {
          effects.add("REFUND " + amount);
          PaymentStatus after =
              PaymentRules.statusAfterRefunds(captured, PaymentRules.refunded(refunds));
          if (after != status) {
            move(after);
          }
        }
        return;
      }
      PaymentStatus next = PaymentRules.after(operation, outcome);
      if (next == PaymentStatus.CAPTURED) {
        captured = amount;
        effects.add("CAPTURE " + amount);
      }
      move(next);
    }

    private void move(PaymentStatus next) {
      assertThat(status.canMoveTo(PaymentMethod.CARD, next)).as(status + " -> " + next).isTrue();
      status = next;
    }

    private Payment payment() {
      Payment payment = Payments.card(status, authorized);
      return status.captured()
          ? payment.toBuilder()
              .capturedAmountMinor(Optional.of(captured))
              .feeMinor(Optional.of(0L))
              .build()
          : payment;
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

  /** A naive model sharing no code with the rules. */
  private static final class Model {

    private static final class Sent {
      final String operation;
      final String truth;
      final long amount;
      final int refund;
      String recorded;
      boolean awaiting;

      Sent(String operation, String truth, long amount, int refund) {
        this.operation = operation;
        this.truth = truth;
        this.amount = amount;
        this.refund = refund;
      }
    }

    private final long authorized;
    private String status = "CREATED";
    private long captured;
    private final List<String> refundStatus = new ArrayList<>();
    private final List<Long> refundAmount = new ArrayList<>();
    private final List<Sent> sent = new ArrayList<>();
    private final List<String> effects = new ArrayList<>();
    private int conflicts;
    private int noOps;

    Model(long authorized) {
      this.authorized = authorized;
    }

    void apply(Step step) {
      long amount = step.amount();
      switch (step.kind()) {
        case AUTHORIZE -> {
          if (status.equals("CREATED")) {
            send("AUTHORIZE", step, 0, -1);
          }
        }
        case CAPTURE -> {
          if (status.equals("AUTHORIZED") && amount > 0 && amount <= authorized) {
            send("CAPTURE", step, amount, -1);
          }
        }
        case CANCEL -> {
          if (status.equals("AUTHORIZED")) {
            send("CANCEL", step, 0, -1);
          }
        }
        case REFUND -> {
          boolean captureDone =
              status.equals("CAPTURED")
                  || status.equals("PARTIALLY_REFUNDED")
                  || status.equals("REFUNDED");
          long reserved = 0;
          for (int i = 0; i < refundStatus.size(); i++) {
            if (!refundStatus.get(i).equals("FAILED")) {
              reserved += refundAmount.get(i);
            }
          }
          if (captureDone && amount > 0 && amount <= captured - reserved) {
            refundStatus.add("PROCESSING");
            refundAmount.add(amount);
            send("REFUND", step, amount, refundStatus.size() - 1);
          }
        }
        case INQUIRE -> {
          List<Sent> awaiting = sent.stream().filter(s -> s.awaiting).toList();
          if (!awaiting.isEmpty()) {
            Sent target = awaiting.get(step.target() % awaiting.size());
            outcome(target, target.truth);
          }
        }
        case CALLBACK -> {
          if (sent.isEmpty()) {
            return;
          }
          Sent target = sent.get(step.target() % sent.size());
          String reported =
              !step.contradict()
                  ? target.truth
                  : target.truth.equals("SUCCEEDED") ? "FAILED_DEFINITE" : "SUCCEEDED";
          if (target.awaiting) {
            outcome(target, reported);
          } else if (reported.equals("SUCCEEDED") == target.recorded.equals("SUCCEEDED")) {
            noOps++;
          } else {
            conflicts++;
          }
        }
      }
    }

    private void send(String operation, Step step, long amount, int refund) {
      if (step.notSent()) {
        outcome(operation, null, "NOT_SENT", amount, refund);
        return;
      }
      Sent request = new Sent(operation, step.truth().name(), amount, refund);
      sent.add(request);
      outcome(operation, request, step.answered() ? request.truth : "UNKNOWN", amount, refund);
    }

    private void outcome(Sent target, String result) {
      outcome(target.operation, target, result, target.amount, target.refund);
    }

    private void outcome(String operation, Sent request, String result, long amount, int refund) {
      if (request != null) {
        request.awaiting = result.equals("UNKNOWN");
        request.recorded = result;
      }
      boolean applied = result.equals("SUCCEEDED");
      boolean unknown = result.equals("UNKNOWN");
      switch (operation) {
        case "AUTHORIZE" ->
            status =
                applied
                    ? "AUTHORIZED"
                    : unknown ? "AUTH_UNKNOWN" : result.equals("DECLINED") ? "DECLINED" : "FAILED";
        case "CAPTURE" -> {
          if (applied) {
            status = "CAPTURED";
            captured = amount;
            effects.add("CAPTURE " + amount);
          } else {
            status = unknown ? "CAPTURE_UNKNOWN" : "AUTHORIZED";
          }
        }
        case "CANCEL" -> status = applied ? "CANCELED" : unknown ? "CANCEL_UNKNOWN" : "AUTHORIZED";
        case "REFUND" -> {
          refundStatus.set(refund, applied ? "SUCCEEDED" : unknown ? "UNKNOWN" : "FAILED");
          if (applied) {
            effects.add("REFUND " + amount);
            long refunded = 0;
            for (int i = 0; i < refundStatus.size(); i++) {
              if (refundStatus.get(i).equals("SUCCEEDED")) {
                refunded += refundAmount.get(i);
              }
            }
            status =
                refunded == captured
                    ? "REFUNDED"
                    : refunded > 0 ? "PARTIALLY_REFUNDED" : "CAPTURED";
          }
        }
        default -> throw new IllegalStateException(operation);
      }
    }
  }
}
