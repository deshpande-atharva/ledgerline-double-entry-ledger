package com.ledgerline.payouts.domain;

import com.ledgerline.shared.money.CurrencyUnit;
import com.ledgerline.shared.money.Money;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.LocalDate;
import java.util.Comparator;
import java.util.HexFormat;
import java.util.List;
import java.util.Objects;
import java.util.UUID;

/**
 * The synthetic payout instruction file, format {@value #FORMAT_VERSION}: ASCII lines ended by a
 * line feed. A header line {@code H,version,fileId,payoutDate,currency}; one detail line per payout
 * {@code D,payoutId,merchantCode,destinationToken,destinationLast4,amount}, ordered by merchant
 * code then payout id, with the amount in major units at the currency's exponent; and a trailer
 * {@code T,count,total,bodySha256}, where the body is the header and detail lines. The content
 * depends only on its inputs, so a file rendered again from the same payouts is identical byte for
 * byte.
 */
public final class PayoutFileFormat {

  public static final String FORMAT_VERSION = "LLPAYOUT-1";

  private PayoutFileFormat() {}

  /** One payout of a file. */
  public record Line(
      UUID payoutId, String merchantCode, String destinationToken, String last4, long amountMinor) {
    public Line {
      Objects.requireNonNull(payoutId, "payoutId");
      Objects.requireNonNull(merchantCode, "merchantCode");
      Objects.requireNonNull(destinationToken, "destinationToken");
      Objects.requireNonNull(last4, "last4");
    }
  }

  /** A rendered file: its bytes, its digest, and its count and total. */
  public record Rendered(byte[] content, String sha256, int payoutCount, long totalMinor) {}

  /** The id of the {@code sequence}-th file of a ledger, currency and payout date. */
  public static UUID fileId(UUID ledgerId, String currency, LocalDate payoutDate, int sequence) {
    return UUID.nameUUIDFromBytes(
        ("payout-file:" + ledgerId + ":" + currency + ":" + payoutDate + ":" + sequence)
            .getBytes(StandardCharsets.US_ASCII));
  }

  public static Rendered render(
      UUID fileId, LocalDate payoutDate, CurrencyUnit currency, List<Line> lines) {
    List<Line> ordered =
        lines.stream()
            .sorted(
                Comparator.comparing(Line::merchantCode)
                    .thenComparing(l -> l.payoutId().toString()))
            .toList();
    StringBuilder body = new StringBuilder();
    body.append("H,")
        .append(FORMAT_VERSION)
        .append(',')
        .append(fileId)
        .append(',')
        .append(payoutDate)
        .append(',')
        .append(currency.code().value())
        .append('\n');
    long total = 0;
    for (Line line : ordered) {
      total = Math.addExact(total, line.amountMinor());
      body.append("D,")
          .append(line.payoutId())
          .append(',')
          .append(line.merchantCode())
          .append(',')
          .append(line.destinationToken())
          .append(',')
          .append(line.last4())
          .append(',')
          .append(amount(currency, line.amountMinor()))
          .append('\n');
    }
    String bodySha = sha256(body.toString().getBytes(StandardCharsets.US_ASCII));
    String file =
        body.toString()
            + "T,"
            + ordered.size()
            + ','
            + amount(currency, total)
            + ','
            + bodySha
            + '\n';
    byte[] content = file.getBytes(StandardCharsets.US_ASCII);
    return new Rendered(content, sha256(content), ordered.size(), total);
  }

  public static String sha256(byte[] bytes) {
    try {
      return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException("SHA-256 is unavailable", e);
    }
  }

  private static String amount(CurrencyUnit currency, long minor) {
    return currency.format(Money.of(minor, currency.code()));
  }
}
