package com.ledgerline.reconciliation.domain;

import static com.ledgerline.reconciliation.domain.ParserFixtures.CURRENCIES;
import static com.ledgerline.reconciliation.domain.ParserFixtures.bytes;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.LocalDate;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.constraints.IntRange;
import net.jqwik.api.constraints.LongRange;

class ReconciliationProperties {

  private static final LocalDate DAY = LocalDate.parse("2026-12-28");

  @Provide
  Arbitrary<List<Long>> amounts() {
    return Arbitraries.longs()
        .between(-1_000_000_000L, 1_000_000_000L)
        .filter(a -> a != 0)
        .list()
        .ofMaxSize(60);
  }

  private static List<String> lines(List<Long> amounts) {
    List<String> lines = new ArrayList<>();
    for (int i = 0; i < amounts.size(); i++) {
      lines.add(DAY + ",REF-" + i + ",LINE " + i + "," + amounts.get(i) + ",");
    }
    return lines;
  }

  @Property(tries = 300)
  void openingPlusLinesIsTheClosingBalance(
      @ForAll("amounts") List<Long> amounts,
      @ForAll @LongRange(min = -1_000_000_000_000L, max = 1_000_000_000_000L) long opening) {
    ParsedFile file =
        BankStatementParser.parse(
            bytes(ParserFixtures.statement(opening, lines(amounts))), CURRENCIES);

    long sum = amounts.stream().mapToLong(Long::longValue).sum();
    assertThat(file.lines()).hasSize(amounts.size());
    assertThat(file.totalMinor()).isEqualTo(sum);
    assertThat(file.closingBalanceMinor()).hasValue(opening + sum);
    assertThat(file.openingBalanceMinor().getAsLong() + file.totalMinor())
        .isEqualTo(file.closingBalanceMinor().getAsLong());
  }

  @Property(tries = 300)
  void aClosingBalanceThatIsNotOpeningPlusLinesIsRejected(
      @ForAll("amounts") List<Long> amounts,
      @ForAll @LongRange(min = -1_000_000L, max = 1_000_000L) long opening,
      @ForAll @LongRange(min = -1_000L, max = 1_000L) long error) {
    if (error == 0) {
      return;
    }
    String valid = ParserFixtures.statement(opening, lines(amounts));
    String trailer = valid.substring(valid.lastIndexOf("T,"));
    String closing = trailer.substring(trailer.lastIndexOf(',') + 1, trailer.length() - 1);
    String tampered =
        valid.substring(0, valid.length() - closing.length() - 1)
            + (Long.parseLong(closing) + error)
            + "\n";

    assertThatThrownBy(() -> BankStatementParser.parse(bytes(tampered), CURRENCIES))
        .isInstanceOfSatisfying(
            FileRejection.class,
            e -> assertThat(e.reason()).isEqualTo(RejectReason.STATEMENT_UNBALANCED));
  }

  record Item(ExpectedItem expected, String key, boolean refund) {}

  @Provide
  Arbitrary<List<Item>> items() {
    Arbitrary<Item> item =
        Arbitraries.longs()
            .between(1, 100_000_000L)
            .flatMap(gross ->
                Arbitraries.longs()
                    .between(0, gross)
                    .flatMap(fee ->
                        Arbitraries.of(true, false)
                            .map(refund -> {
                              long g = refund ? -gross : gross;
                              long f = refund ? 0 : fee;
                              UUID id = UUID.randomUUID();
                              return new Item(
                                  new ExpectedItem(id, UUID.randomUUID(), "USD", DAY, g, f, g - f),
                                  "pay_" + id + (refund ? "_refund_1_1" : "_capture_1"),
                                  refund);
                            })));
    return item.list().ofMinSize(1).ofMaxSize(40);
  }

  private static String row(Item item, LocalDate date) {
    ExpectedItem e = item.expected();
    return date
        + ",SIM-A-20261228,ref-1,"
        + item.key()
        + ",auth-1,"
        + (item.refund() ? "REFUND" : "CAPTURE")
        + ","
        + e.grossMinor()
        + ","
        + e.feeMinor()
        + ","
        + e.netMinor()
        + ",USD,2026-12-25T10:00:00Z";
  }

  private static List<ReportLineClass> classify(List<Item> items, List<String> rows) {
    ParsedFile file = SettlementReportParser.parse(bytes(ParserFixtures.report(rows)), CURRENCIES);
    Set<String> claimed = new HashSet<>();
    List<ReportLineClass> classes = new ArrayList<>();
    for (ParsedFile.Line line : file.lines()) {
      ParsedFile.ReportLine row = (ParsedFile.ReportLine) line;
      Optional<ExpectedItem> item =
          items.stream()
              .filter(i -> i.key().equals(row.merchantReference()))
              .map(Item::expected)
              .findFirst();
      ReportLineClass c =
          SettlementMatching.classify(row, item, claimed.contains(row.merchantReference()));
      if (item.isPresent() && c != ReportLineClass.DUPLICATE_IN_REPORT) {
        claimed.add(row.merchantReference());
      }
      classes.add(c);
    }
    return classes;
  }

  @Property(tries = 200)
  void aReportOfExactlyTheExpectedItemsMatchesEveryLine(@ForAll("items") List<Item> items) {
    List<String> rows = items.stream().map(i -> row(i, DAY)).toList();

    assertThat(classify(items, rows)).hasSize(items.size()).containsOnly(ReportLineClass.MATCHED);
  }

  @Property(tries = 200)
  void anItemReportedOnAnotherDateIsTimingAndARepeatIsADuplicate(
      @ForAll("items") List<Item> items, @ForAll @IntRange(min = 1, max = 5) int shift) {
    List<String> rows = new ArrayList<>(items.stream().map(i -> row(i, DAY)).toList());
    rows.set(0, row(items.getFirst(), DAY.plusDays(shift)));
    rows.add(row(items.getLast(), DAY));

    List<ReportLineClass> classes = classify(items, rows);
    assertThat(classes.getFirst()).isEqualTo(ReportLineClass.TIMING);
    assertThat(classes.getLast()).isEqualTo(ReportLineClass.DUPLICATE_IN_REPORT);
    assertThat(classes.subList(1, classes.size() - 1)).allMatch(c -> c == ReportLineClass.MATCHED);
  }

  @Property(tries = 100)
  void parsingNeverAcceptsAQuoteOrCarriageReturn(
      @ForAll("amounts") List<Long> amounts, @ForAll @IntRange(min = 0, max = 200) int at) {
    String valid = ParserFixtures.statement(0, lines(amounts));
    int position = Math.min(at, valid.length() - 1);
    for (String injected : List.of("\"", "\r")) {
      String tampered = valid.substring(0, position) + injected + valid.substring(position);
      assertThatThrownBy(() -> BankStatementParser.parse(bytes(tampered), CURRENCIES))
          .isInstanceOfSatisfying(
              FileRejection.class, e -> assertThat(e.reason()).isEqualTo(RejectReason.NOT_TEXT));
    }
  }
}
