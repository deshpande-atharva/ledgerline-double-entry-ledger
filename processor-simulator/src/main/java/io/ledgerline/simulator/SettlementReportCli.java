package io.ledgerline.simulator;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Duration;
import java.util.HashMap;
import java.util.Map;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * Asks a running simulator for a settlement report and writes the report and its label file to a
 * directory. Arguments are {@code --name=value} pairs: {@code admin-url} (default {@code
 * http://127.0.0.1:8091}), {@code currency}, {@code date} (ISO), {@code seed} (default 0), {@code
 * rates} (for example {@code MISSING=0.05,FEE_MISMATCH=0.02}), {@code batch-reference} (optional)
 * and {@code output-dir} (default {@code build/settlement-reports}).
 */
public final class SettlementReportCli {

  private SettlementReportCli() {}

  public static void main(String[] args) throws IOException, InterruptedException {
    Map<String, String> options = parse(args);
    JsonMapper json = JsonMapper.builder().build();
    ObjectNode request = json.createObjectNode();
    request.put("currency", required(options, "currency"));
    request.put("settlementDate", required(options, "date"));
    request.put("seed", Long.parseLong(options.getOrDefault("seed", "0")));
    if (options.containsKey("batch-reference")) {
      request.put("batchReference", options.get("batch-reference"));
    }
    ObjectNode rates = request.putObject("rates");
    String rateList = options.getOrDefault("rates", "");
    if (!rateList.isBlank()) {
      for (String pair : rateList.split(",")) {
        String[] parts = pair.split("=", 2);
        if (parts.length != 2) {
          throw new IllegalArgumentException("rates are NAME=value pairs: " + pair);
        }
        rates.put(Discrepancy.valueOf(parts[0].strip()).name(), Double.parseDouble(parts[1]));
      }
    }
    String adminUrl = options.getOrDefault("admin-url", "http://127.0.0.1:8091");
    HttpClient client = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();
    HttpResponse<String> response =
        client.send(
            HttpRequest.newBuilder(URI.create(adminUrl + "/admin/settlement-reports"))
                .timeout(Duration.ofSeconds(60))
                .header("Content-Type", "application/json")
                .POST(HttpRequest.BodyPublishers.ofString(json.writeValueAsString(request)))
                .build(),
            HttpResponse.BodyHandlers.ofString());
    if (response.statusCode() != 200) {
      throw new IllegalStateException(
          "the simulator answered " + response.statusCode() + ": " + response.body());
    }
    JsonNode answer = json.readTree(response.body());
    Path directory = Path.of(options.getOrDefault("output-dir", "build/settlement-reports"));
    Files.createDirectories(directory);
    Path report = directory.resolve(answer.path("reportFileName").asString());
    Path labels = directory.resolve(answer.path("labelsFileName").asString());
    Files.writeString(report, answer.path("report").asString());
    Files.writeString(labels, answer.path("labels").asString());
    System.out.println(
        "Wrote " + answer.path("rows").asInt() + " rows to " + report + " and labels to " + labels);
  }

  private static Map<String, String> parse(String[] args) {
    Map<String, String> options = new HashMap<>();
    for (String arg : args) {
      if (!arg.startsWith("--") || !arg.contains("=")) {
        throw new IllegalArgumentException("arguments are --name=value: " + arg);
      }
      String[] parts = arg.substring(2).split("=", 2);
      options.put(parts[0], parts[1]);
    }
    return options;
  }

  private static String required(Map<String, String> options, String name) {
    String value = options.get(name);
    if (value == null || value.isBlank()) {
      throw new IllegalArgumentException("--" + name + " is required");
    }
    return value;
  }
}
