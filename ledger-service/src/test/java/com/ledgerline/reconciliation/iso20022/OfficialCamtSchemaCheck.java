package com.ledgerline.reconciliation.iso20022;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.BankDiscrepancy;
import io.ledgerline.simulator.BankStatementGenerator;
import io.ledgerline.simulator.BankStatementGenerator.AgreedFee;
import io.ledgerline.simulator.BankStatementGenerator.Deposit;
import io.ledgerline.simulator.BankStatementGenerator.PaidPayout;
import io.ledgerline.simulator.Camt053Writer;
import io.ledgerline.simulator.SettlementTermsConfig;
import io.ledgerline.simulator.StatementFormat;
import java.io.StringReader;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import javax.xml.XMLConstants;
import javax.xml.transform.stream.StreamSource;
import javax.xml.validation.Schema;
import javax.xml.validation.SchemaFactory;
import javax.xml.validation.Validator;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;

/**
 * Validates simulator-generated camt.053 statements against the official camt.053.001.08 schema
 * from a local, uncommitted path. Runs only through the {@code officialCamtSchemaCheck} task.
 */
@Tag("official-camt-schema")
class OfficialCamtSchemaCheck {

  private static final LocalDate DATE = LocalDate.of(2026, 12, 24);
  private static Schema schema;

  @BeforeAll
  static void loadSchema() throws Exception {
    Path xsd = Path.of(System.getProperty("ledgerline.official-camt-xsd", ""));
    assertThat(Files.isRegularFile(xsd)).as("official schema at %s", xsd).isTrue();
    SchemaFactory factory = SchemaFactory.newDefaultInstance();
    factory.setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true);
    factory.setProperty(XMLConstants.ACCESS_EXTERNAL_DTD, "");
    factory.setProperty(XMLConstants.ACCESS_EXTERNAL_SCHEMA, "");
    schema = factory.newSchema(xsd.toFile());
  }

  @ParameterizedTest
  @ValueSource(longs = {1, 7, 11, 23, 47})
  void generatedStatementsAreValidOfficialDocuments(long seed) throws Exception {
    SettlementTermsConfig terms =
        new SettlementTermsConfig(
            "USD", ZoneOffset.UTC, Set.of(), LocalTime.of(23, 59), 0, 250, 10, false);
    List<Deposit> deposits = new ArrayList<>();
    List<PaidPayout> paid = new ArrayList<>();
    for (int i = 0; i < 5; i++) {
      deposits.add(new Deposit("SIM-" + i, DATE, (i % 2 == 0 ? 1 : -1) * (1_000L + 37L * i)));
      paid.add(new PaidPayout(new UUID(seed, i), 500L + 11L * i));
    }
    String xml =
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
                    BankDiscrepancy.DUPLICATE_LINE, 0.3,
                    BankDiscrepancy.UNKNOWN_CREDIT, 0.3,
                    BankDiscrepancy.UNEXPLAINED_FEE, 0.3))
            .content(StatementFormat.CAMT_053);
    validate(xml);
  }

  @ParameterizedTest
  @ValueSource(strings = {"USD", "JPY", "KWD"})
  void writtenStatementsAreValidOfficialDocuments(String currency) throws Exception {
    List<Camt053Writer.Entry> entries =
        List.of(
            new Camt053Writer.Entry(DATE, "B-1", "Deposit", 12_345, "SIM-1"),
            new Camt053Writer.Entry(DATE, "B-2", "", -500, "PAYOUT:" + new UUID(1, 2)),
            new Camt053Writer.Entry(DATE, "B-3", "Service fee", -25, "FEE"),
            new Camt053Writer.Entry(DATE.minusDays(1), "B-4", "", 7, ""));
    long total = entries.stream().mapToLong(Camt053Writer.Entry::amount).sum();
    validate(Camt053Writer.write("ACC-1", currency, DATE, 1_000, 1_000 + total, entries));
  }

  private static void validate(String xml) throws Exception {
    Validator validator = schema.newValidator();
    validator.setProperty(XMLConstants.ACCESS_EXTERNAL_DTD, "");
    validator.setProperty(XMLConstants.ACCESS_EXTERNAL_SCHEMA, "");
    validator.validate(new StreamSource(new StringReader(xml)));
  }
}
