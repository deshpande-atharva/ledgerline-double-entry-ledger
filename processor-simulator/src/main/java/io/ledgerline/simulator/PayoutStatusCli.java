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
 * Sends a payout instruction file to a running simulator's bank and writes the payout status file
 * and its label file to a directory. Arguments are {@code --name=value} pairs: {@code input} (the
 * payout file), {@code admin-url} (default {@code http://127.0.0.1:8091}), {@code seed} (default
 * 0), {@code rates} (for example {@code RETURNED_ACCOUNT_CLOSED=0.05,MISSING=0.02}) and {@code
 * output-dir} (default {@code build/payout-status}).
 */
public final class PayoutStatusCli {

  private PayoutStatusCli() {}

  public static void main(String[] args) throws IOException, InterruptedException {
    Map<String, String> options = parse(args);
    String input = options.get("input");
    if (input == null || input.isBlank()) {
      throw new IllegalArgumentException("--input is required");
    }
    JsonMapper json = JsonMapper.builder().build();
    ObjectNode request = json.createObjectNode();
    request.put("file", Files.readString(Path.of(input)));
    request.put("seed", Long.parseLong(options.getOrDefault("seed", "0")));
    ObjectNode rates = request.putObject("rates");
    String rateList = options.getOrDefault("rates", "");
    if (!rateList.isBlank()) {
      for (String pair : rateList.split(",")) {
        String[] parts = pair.split("=", 2);
        if (parts.length != 2) {
          throw new IllegalArgumentException("rates are NAME=value pairs: " + pair);
        }
        rates.put(PayoutOutcome.valueOf(parts[0].strip()).name(), Double.parseDouble(parts[1]));
      }
    }
    String adminUrl = options.getOrDefault("admin-url", "http://127.0.0.1:8091");
    HttpClient client = HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();
    HttpResponse<String> response =
        client.send(
            HttpRequest.newBuilder(URI.create(adminUrl + "/admin/payout-files"))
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
    Path directory = Path.of(options.getOrDefault("output-dir", "build/payout-status"));
    Files.createDirectories(directory);
    Path status = directory.resolve(answer.path("statusFileName").asString());
    Path labels = directory.resolve(answer.path("labelsFileName").asString());
    Files.writeString(status, answer.path("status").asString());
    Files.writeString(labels, answer.path("labels").asString());
    System.out.println(
        "Wrote "
            + answer.path("lines").asInt()
            + " status lines to "
            + status
            + " and labels to "
            + labels);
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
}
