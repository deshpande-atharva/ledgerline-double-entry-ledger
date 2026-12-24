package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.util.Optional;

/** A payment intent and its current state. */
public record Payment(
    PaymentId id,
    LedgerId ledgerId,
    MerchantId merchantId,
    PaymentMethod method,
    long amountMinor,
    CurrencyCode currency,
    CaptureMode captureMode,
    Optional<String> cardToken,
    Optional<AccountId> walletAccountId,
    Optional<HoldId> holdId,
    Optional<ProcessorId> processorId,
    Optional<String> processorReference,
    PaymentStatus status,
    Optional<String> failureCode,
    int feeBps,
    long feeFixedMinor,
    Optional<Long> capturedAmountMinor,
    Optional<Long> feeMinor,
    Optional<AccountId> feeAccountId,
    Optional<TransactionId> captureTransactionId,
    Optional<TransactionId> feeTransactionId,
    Optional<String> description,
    Optional<String> externalReference,
    Optional<Instant> nextResolutionAt,
    Optional<FenceState> fenceState,
    Optional<Instant> authorizationExpiresAt,
    PrincipalId createdBy,
    Instant createdAt,
    Instant updatedAt,
    long version) {

  public Payment withStatus(PaymentStatus next, String failure) {
    return toBuilder().status(next).failureCode(Optional.ofNullable(failure)).build();
  }

  public Payment withStatus(PaymentStatus next) {
    return toBuilder().status(next).build();
  }

  public Payment withProcessor(ProcessorId processor) {
    return toBuilder().processorId(Optional.of(processor)).build();
  }

  public Payment withProcessorReference(String reference) {
    return toBuilder().processorReference(Optional.of(reference)).build();
  }

  public Payment withHold(HoldId hold) {
    return toBuilder().holdId(Optional.of(hold)).build();
  }

  /** Records a confirmed capture: the amount, the fee and the ledger transactions moving them. */
  public Payment withCapture(
      long captured,
      long fee,
      AccountId feeAccount,
      TransactionId captureTransaction,
      TransactionId feeTransaction) {
    return toBuilder()
        .status(PaymentStatus.CAPTURED)
        .capturedAmountMinor(Optional.of(captured))
        .feeMinor(Optional.of(fee))
        .feeAccountId(Optional.of(feeAccount))
        .captureTransactionId(Optional.ofNullable(captureTransaction))
        .feeTransactionId(Optional.ofNullable(feeTransaction))
        .build();
  }

  public Payment withNextResolutionAt(Instant next) {
    return toBuilder().nextResolutionAt(Optional.ofNullable(next)).build();
  }

  /** Records when the authorization stops being capturable; it is set once. */
  public Payment withAuthorizationExpiresAt(Instant expiresAt) {
    return toBuilder().authorizationExpiresAt(Optional.of(expiresAt)).build();
  }

  /** Whether the authorization can no longer be captured at {@code now}. */
  public boolean authorizationExpired(Instant now) {
    return authorizationExpiresAt.map(at -> !now.isBefore(at)).orElse(false);
  }

  public Payment withFenceState(FenceState state) {
    return toBuilder().fenceState(Optional.ofNullable(state)).build();
  }

  public Builder toBuilder() {
    Builder b = new Builder();
    b.id = id;
    b.ledgerId = ledgerId;
    b.merchantId = merchantId;
    b.method = method;
    b.amountMinor = amountMinor;
    b.currency = currency;
    b.captureMode = captureMode;
    b.cardToken = cardToken;
    b.walletAccountId = walletAccountId;
    b.holdId = holdId;
    b.processorId = processorId;
    b.processorReference = processorReference;
    b.status = status;
    b.failureCode = failureCode;
    b.feeBps = feeBps;
    b.feeFixedMinor = feeFixedMinor;
    b.capturedAmountMinor = capturedAmountMinor;
    b.feeMinor = feeMinor;
    b.feeAccountId = feeAccountId;
    b.captureTransactionId = captureTransactionId;
    b.feeTransactionId = feeTransactionId;
    b.description = description;
    b.externalReference = externalReference;
    b.nextResolutionAt = nextResolutionAt;
    b.fenceState = fenceState;
    b.authorizationExpiresAt = authorizationExpiresAt;
    b.createdBy = createdBy;
    b.createdAt = createdAt;
    b.updatedAt = updatedAt;
    b.version = version;
    return b;
  }

  public static Builder builder() {
    return new Builder();
  }

  /** Builds a payment field by field; unset optional fields are empty. */
  public static final class Builder {
    private PaymentId id;
    private LedgerId ledgerId;
    private MerchantId merchantId;
    private PaymentMethod method;
    private long amountMinor;
    private CurrencyCode currency;
    private CaptureMode captureMode;
    private Optional<String> cardToken = Optional.empty();
    private Optional<AccountId> walletAccountId = Optional.empty();
    private Optional<HoldId> holdId = Optional.empty();
    private Optional<ProcessorId> processorId = Optional.empty();
    private Optional<String> processorReference = Optional.empty();
    private PaymentStatus status;
    private Optional<String> failureCode = Optional.empty();
    private int feeBps;
    private long feeFixedMinor;
    private Optional<Long> capturedAmountMinor = Optional.empty();
    private Optional<Long> feeMinor = Optional.empty();
    private Optional<AccountId> feeAccountId = Optional.empty();
    private Optional<TransactionId> captureTransactionId = Optional.empty();
    private Optional<TransactionId> feeTransactionId = Optional.empty();
    private Optional<String> description = Optional.empty();
    private Optional<String> externalReference = Optional.empty();
    private Optional<Instant> nextResolutionAt = Optional.empty();
    private Optional<FenceState> fenceState = Optional.empty();
    private Optional<Instant> authorizationExpiresAt = Optional.empty();
    private PrincipalId createdBy;
    private Instant createdAt;
    private Instant updatedAt;
    private long version;

    private Builder() {}

    public Builder id(PaymentId value) {
      this.id = value;
      return this;
    }

    public Builder ledgerId(LedgerId value) {
      this.ledgerId = value;
      return this;
    }

    public Builder merchantId(MerchantId value) {
      this.merchantId = value;
      return this;
    }

    public Builder method(PaymentMethod value) {
      this.method = value;
      return this;
    }

    public Builder amountMinor(long value) {
      this.amountMinor = value;
      return this;
    }

    public Builder currency(CurrencyCode value) {
      this.currency = value;
      return this;
    }

    public Builder captureMode(CaptureMode value) {
      this.captureMode = value;
      return this;
    }

    public Builder cardToken(Optional<String> value) {
      this.cardToken = value;
      return this;
    }

    public Builder walletAccountId(Optional<AccountId> value) {
      this.walletAccountId = value;
      return this;
    }

    public Builder holdId(Optional<HoldId> value) {
      this.holdId = value;
      return this;
    }

    public Builder processorId(Optional<ProcessorId> value) {
      this.processorId = value;
      return this;
    }

    public Builder processorReference(Optional<String> value) {
      this.processorReference = value;
      return this;
    }

    public Builder status(PaymentStatus value) {
      this.status = value;
      return this;
    }

    public Builder failureCode(Optional<String> value) {
      this.failureCode = value;
      return this;
    }

    public Builder feeBps(int value) {
      this.feeBps = value;
      return this;
    }

    public Builder feeFixedMinor(long value) {
      this.feeFixedMinor = value;
      return this;
    }

    public Builder capturedAmountMinor(Optional<Long> value) {
      this.capturedAmountMinor = value;
      return this;
    }

    public Builder feeMinor(Optional<Long> value) {
      this.feeMinor = value;
      return this;
    }

    public Builder feeAccountId(Optional<AccountId> value) {
      this.feeAccountId = value;
      return this;
    }

    public Builder captureTransactionId(Optional<TransactionId> value) {
      this.captureTransactionId = value;
      return this;
    }

    public Builder feeTransactionId(Optional<TransactionId> value) {
      this.feeTransactionId = value;
      return this;
    }

    public Builder description(Optional<String> value) {
      this.description = value;
      return this;
    }

    public Builder externalReference(Optional<String> value) {
      this.externalReference = value;
      return this;
    }

    public Builder nextResolutionAt(Optional<Instant> value) {
      this.nextResolutionAt = value;
      return this;
    }

    public Builder fenceState(Optional<FenceState> value) {
      this.fenceState = value;
      return this;
    }

    public Builder authorizationExpiresAt(Optional<Instant> value) {
      this.authorizationExpiresAt = value;
      return this;
    }

    public Builder createdBy(PrincipalId value) {
      this.createdBy = value;
      return this;
    }

    public Builder createdAt(Instant value) {
      this.createdAt = value;
      return this;
    }

    public Builder updatedAt(Instant value) {
      this.updatedAt = value;
      return this;
    }

    public Builder version(long value) {
      this.version = value;
      return this;
    }

    public Payment build() {
      return new Payment(
          id,
          ledgerId,
          merchantId,
          method,
          amountMinor,
          currency,
          captureMode,
          cardToken,
          walletAccountId,
          holdId,
          processorId,
          processorReference,
          status,
          failureCode,
          feeBps,
          feeFixedMinor,
          capturedAmountMinor,
          feeMinor,
          feeAccountId,
          captureTransactionId,
          feeTransactionId,
          description,
          externalReference,
          nextResolutionAt,
          fenceState,
          authorizationExpiresAt,
          createdBy,
          createdAt,
          updatedAt,
          version);
    }
  }
}
