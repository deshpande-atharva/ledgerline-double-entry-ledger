package com.ledgerline.chaos.oracle;

import com.ledgerline.chaos.api.HttpJson;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/** The oracle's verdict for one scenario: named checks plus observed facts, as JSON and text. */
public final class OracleReport {

  /** One named check and what it observed. */
  public record Check(String name, boolean passed, String detail) {}

  private final String scenario;
  private final Instant at = Instant.now();
  private final List<Check> checks = new ArrayList<>();
  private final Map<String, Object> facts = new LinkedHashMap<>();
  private final Map<String, Object> observations = new LinkedHashMap<>();

  public OracleReport(String scenario) {
    this.scenario = scenario;
  }

  public void check(String name, boolean passed, String detail) {
    checks.add(new Check(name, passed, detail));
  }

  public void fact(String name, Object value) {
    facts.put(name, value);
  }

  /** Records a recovery observation made by the scenario, such as a measured recovery time. */
  public void observe(String name, Object value) {
    observations.put(name, value);
  }

  public boolean passed() {
    return checks.stream().allMatch(Check::passed);
  }

  public List<Check> checks() {
    return List.copyOf(checks);
  }

  public List<Check> failures() {
    return checks.stream().filter(c -> !c.passed()).toList();
  }

  public Map<String, Object> facts() {
    return facts;
  }

  public String scenario() {
    return scenario;
  }

  public String json() {
    Map<String, Object> out = new LinkedHashMap<>();
    out.put("scenario", scenario);
    out.put("at", at.toString());
    out.put("passed", passed());
    out.put("checks", checks);
    out.put("facts", facts);
    out.put("observations", observations);
    return HttpJson.JSON.writerWithDefaultPrettyPrinter().writeValueAsString(out);
  }

  public String text() {
    StringBuilder b = new StringBuilder();
    b.append("== Oracle: ")
        .append(scenario)
        .append(" -> ")
        .append(passed() ? "PASSED" : "FAILED")
        .append('\n');
    for (Check c : checks) {
      b.append(c.passed() ? "  [ok]   " : "  [FAIL] ")
          .append(c.name())
          .append(": ")
          .append(c.detail())
          .append('\n');
    }
    observations.forEach(
        (k, v) -> b.append("  observed ").append(k).append(": ").append(v).append('\n'));
    return b.toString();
  }

  public void write(Path directory) {
    String base = scenario.replaceAll("[^A-Za-z0-9._-]", "_");
    try {
      Files.writeString(directory.resolve(base + ".json"), json());
      Files.writeString(directory.resolve(base + ".txt"), text());
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }
}
