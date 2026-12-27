package com.ledgerline.reconciliation.iso20022;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.reconciliation.domain.BankStatementParser;
import com.ledgerline.reconciliation.domain.Currencies;
import com.ledgerline.reconciliation.domain.ParsedFile;
import io.ledgerline.simulator.BankDiscrepancy;
import io.ledgerline.simulator.BankStatementGenerator;
import io.ledgerline.simulator.BankStatementGenerator.AgreedFee;
import io.ledgerline.simulator.BankStatementGenerator.Deposit;
import io.ledgerline.simulator.BankStatementGenerator.PaidPayout;
import io.ledgerline.simulator.Camt053Writer;
import io.ledgerline.simulator.SettlementTermsConfig;
import io.ledgerline.simulator.StatementFormat;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.OptionalInt;
import java.util.Set;
import java.util.UUID;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.constraints.IntRange;
import net.jqwik.api.constraints.LongRange;

/**
 * Statements written as camt.053 by the simulator parse back to the lines they were written from,
 * and the CSV and camt.053 forms of one generated statement parse to the same lines.
 */
class Camt053RoundTripProperties {

  private static final Currencies CURRENCIES =
      code -> {
        Integer exponent = Map.of("USD", 2, "JPY", 0, "KWD", 3).get(code);
        return exponent == null ? OptionalInt.empty() : OptionalInt.of(exponent);
      };
  private static final LocalDate DATE = LocalDate.of(2026, 12, 24);

  @Provide
  Arbitrary<List<Camt053Writer.Entry>> entries() {
    Arbitrary<LocalDate> dates = Arbitraries.integers().between(-5, 5).map(DATE::plusDays);
    Arbitrary<String> references =
        Arbitraries.strings().withChars("ABCXYZ0189.-:_").ofMinLength(1).ofMaxLength(35);
    Arbitrary<String> descriptions =
        Arbitraries.strings().withChars("ABZ09 ./:-").ofMaxLength(140).map(String::strip);
    Arbitrary<Long> amounts =
        Arbitraries.longs().between(-9_999_999_999L, 9_999_999_999L).filter(a -> a != 0);
    Arbitrary<String> parties =
        Arbitraries.oneOf(
            Arbitraries.just(""),
            Arbitraries.just("FEE"),
            Arbitraries.strings().withChars("ABC019.:-_").ofMinLength(1).ofMaxLength(64));
    return Combinators.combine(dates, references, descriptions, amounts, parties)
        .as(Camt053Writer.Entry::new)
        .list()
        .ofMaxSize(40);
  }

  @Property(tries = 300)
  void writtenEntriesParseBackToTheSameLines(
      @ForAll("entries") List<Camt053Writer.Entry> entries,
      @ForAll("currencies") String currency,
      @ForAll @LongRange(min = -1_000_000_000L, max = 1_000_000_000L) long opening) {
    long closing = opening + entries.stream().mapToLong(Camt053Writer.Entry::amount).sum();
    String xml = Camt053Writer.write("ACC-1", currency, DATE, opening, closing, entries);

    ParsedFile file = Camt053Parser.parse(xml.getBytes(StandardCharsets.UTF_8), CURRENCIES);

    List<ParsedFile.Line> expected = new ArrayList<>();
    for (int i = 0; i < entries.size(); i++) {
      Camt053Writer.Entry e = entries.get(i);
      expected.add(
          new ParsedFile.StatementLine(
              i + 1, e.valueDate(), e.bankReference(), e.description(), e.amount(), e.party()));
    }
    assertThat(List.<ParsedFile.Line>copyOf(file.lines())).isEqualTo(expected);
    assertThat(file.openingBalanceMinor()).hasValue(opening);
    assertThat(file.closingBalanceMinor()).hasValue(closing);
    assertThat(file.currency()).isEqualTo(currency);
  }

  @Provide
  Arbitrary<String> currencies() {
    return Arbitraries.of("USD", "JPY", "KWD");
  }

  @Property(tries = 100)
  void bothFormatsOfAGeneratedStatementParseToTheSameLines(
      @ForAll @IntRange(min = 0, max = 6) int depositCount,
      @ForAll @IntRange(min = 0, max = 6) int payoutCount,
      @ForAll @LongRange(min = 1, max = 1_000_000) long seed,
      @ForAll @IntRange(min = 0, max = 3) int rateStep) {
    SettlementTermsConfig terms =
        new SettlementTermsConfig(
            "USD", ZoneOffset.UTC, Set.of(), LocalTime.of(23, 59), 0, 250, 10, false);
    List<Deposit> deposits = new ArrayList<>();
    for (int i = 0; i < depositCount; i++) {
      deposits.add(new Deposit("SIM-" + i, DATE, (i % 2 == 0 ? 1 : -1) * (1_000L + 37L * i)));
    }
    List<PaidPayout> paid = new ArrayList<>();
    for (int i = 0; i < payoutCount; i++) {
      paid.add(new PaidPayout(new UUID(seed, i), 500L + 11L * i));
    }
    double rate = rateStep / 10.0;
    BankStatementGenerator.Statement statement =
        new BankStatementGenerator()
            .generate(
                "ACC-1",
                "USD",
                DATE,
                10_000,
                deposits,
                paid,
                new AgreedFee("SERVICE", 250),
                terms,
                seed,
                Map.of(
                    BankDiscrepancy.DUPLICATE_LINE, rate,
                    BankDiscrepancy.UNKNOWN_CREDIT, rate,
                    BankDiscrepancy.UNEXPLAINED_FEE, rate));

    ParsedFile csv =
        BankStatementParser.parse(
            statement.content(StatementFormat.LLBANKSTMT).getBytes(StandardCharsets.US_ASCII),
            CURRENCIES);
    ParsedFile camt =
        Camt053Parser.parse(
            statement.content(StatementFormat.CAMT_053).getBytes(StandardCharsets.UTF_8),
            CURRENCIES);

    assertThat(withoutLineNumbers(camt)).isEqualTo(withoutLineNumbers(csv));
    assertThat(camt.openingBalanceMinor()).isEqualTo(csv.openingBalanceMinor());
    assertThat(camt.closingBalanceMinor()).isEqualTo(csv.closingBalanceMinor());
    assertThat(camt.totalMinor()).isEqualTo(csv.totalMinor());
    assertThat(camt.businessDate()).isEqualTo(csv.businessDate());
    assertThat(camt.reference()).isEqualTo(csv.reference());
  }

  private static List<ParsedFile.StatementLine> withoutLineNumbers(ParsedFile file) {
    return file.lines().stream()
        .map(l -> (ParsedFile.StatementLine) l)
        .map(l ->
            new ParsedFile.StatementLine(
                0,
                l.valueDate(),
                l.bankReference(),
                l.description(),
                l.amountMinor(),
                l.counterpartyReference()))
        .toList();
  }
}
