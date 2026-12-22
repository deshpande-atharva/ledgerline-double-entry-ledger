package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.junit.jupiter.api.Test;

class ComposePostgresImageTest {

  private static final Pattern IMAGE_LINE = Pattern.compile("^\\s*image:\\s*(postgres:\\S+)\\s*$");

  @Test
  void composeUsesTheSamePinnedPostgresImageAsIntegrationTests() throws IOException {
    String expected = System.getProperty("ledgerline.postgres.image");
    Path composeFile = Path.of(System.getProperty("ledgerline.compose.file"));

    List<String> images =
        Files.readAllLines(composeFile).stream()
            .map(IMAGE_LINE::matcher)
            .filter(Matcher::matches)
            .map(m -> m.group(1))
            .toList();

    assertThat(expected).matches("postgres:18\\.\\d+");
    assertThat(images).containsExactly(expected);
  }
}
