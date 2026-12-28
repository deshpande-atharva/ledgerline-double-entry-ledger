package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.stream.Stream;
import org.junit.jupiter.api.Test;

/**
 * Keeps the public documentation from claiming what Ledgerline does not do. The README and every
 * Markdown file under docs/ are split into sections at their headings; a forbidden phrase may only
 * appear in a section whose heading says what the project does not claim ("does not claim" or "do
 * not claim"). Phrases are matched case-insensitively across line breaks.
 *
 * <p>The list is deliberately short: each entry is a claim the project must never make, namely
 * regulatory compliance, exactly-once delivery, Nacha conformance and production readiness.
 */
class DocumentationClaimsTest {

  static final List<Pattern> FORBIDDEN =
      Stream.of(
              "exactly[- ]once delivery",
              "end[- ]to[- ]end exactly[- ]once",
              "\\bcompliant with\\b",
              "\\bcomplies with\\b",
              "\\bfully compliant\\b",
              "\\bFDIC (rule )?requires\\b",
              "\\bnacha[- ](conformant|compliant)\\b",
              "\\bproduction[- ]ready\\b",
              "\\bused in production\\b")
          .map(p -> Pattern.compile(p, Pattern.CASE_INSENSITIVE))
          .toList();

  private static final Pattern HEADING = Pattern.compile("^(#{1,6})\\s+(.*)$");
  private static final Pattern ALLOWED_HEADING =
      Pattern.compile("\\bdo(es)? not claim\\b", Pattern.CASE_INSENSITIVE);

  record Section(int level, String heading, boolean allowed, StringBuilder text) {}

  record Violation(String file, String heading, String phrase) {
    @Override
    public String toString() {
      return file + " [" + heading + "]: \"" + phrase + "\"";
    }
  }

  @Test
  void publicDocumentsMakeNoForbiddenClaimsOutsideTheirDisclaimers() {
    List<Violation> violations = new ArrayList<>();
    for (Path file : documents()) {
      violations.addAll(scan(repositoryRoot().relativize(file).toString(), read(file)));
    }
    assertThat(violations).as("forbidden claims in public documents").isEmpty();
  }

  @Test
  void theReadmeAndKnownLimitationsStateWhatIsNotClaimed() {
    for (Path file :
        List.of(
            repositoryRoot().resolve("README.md"),
            repositoryRoot().resolve("docs/KNOWN_LIMITATIONS.md"))) {
      assertThat(sections(read(file)))
          .as("%s has a section on what is not claimed", file.getFileName())
          .anyMatch(Section::allowed);
    }
  }

  @Test
  void aForbiddenPhraseOutsideADisclaimerIsReported() {
    String text = "# Title\n\nEvents use exactly-once\ndelivery to every consumer.\n";
    assertThat(scan("sample.md", text))
        .singleElement()
        .satisfies(v -> {
          assertThat(v.heading()).isEqualTo("Title");
          assertThat(v.phrase()).isEqualToIgnoringCase("exactly-once delivery");
        });
  }

  @Test
  void aForbiddenPhraseInsideADisclaimerIsAllowedUntilTheNextPeerHeading() {
    String text =
        String.join(
            "\n",
            "# Ledgerline",
            "## What Ledgerline does not claim",
            "- No exactly-once delivery.",
            "### Detail",
            "Nothing here is compliant with any rule.",
            "## Status",
            "The service is production-ready.");
    assertThat(scan("sample.md", text))
        .singleElement()
        .satisfies(v -> {
          assertThat(v.heading()).isEqualTo("Status");
          assertThat(v.phrase()).isEqualToIgnoringCase("production-ready");
        });
  }

  @Test
  void headingsInsideCodeBlocksDoNotOpenSections() {
    String text =
        String.join(
            "\n",
            "## What we do not claim",
            "```sh",
            "# a shell comment, not a heading",
            "```",
            "Payout files are not Nacha-conformant.");
    assertThat(scan("sample.md", text)).isEmpty();
  }

  static List<Violation> scan(String file, String text) {
    List<Violation> violations = new ArrayList<>();
    for (Section section : sections(text)) {
      if (section.allowed()) {
        continue;
      }
      String flat = section.text().toString().replaceAll("\\s+", " ");
      for (Pattern pattern : FORBIDDEN) {
        Matcher m = pattern.matcher(flat);
        while (m.find()) {
          violations.add(new Violation(file, section.heading(), m.group()));
        }
      }
    }
    return violations;
  }

  static List<Section> sections(String text) {
    List<Section> sections = new ArrayList<>();
    List<Section> open = new ArrayList<>();
    Section current = new Section(0, "(top)", false, new StringBuilder());
    sections.add(current);
    boolean fenced = false;
    for (String line : text.split("\\R", -1)) {
      if (line.strip().startsWith("```")) {
        fenced = !fenced;
      }
      Matcher heading = fenced ? null : HEADING.matcher(line);
      if (heading != null && heading.matches()) {
        int level = heading.group(1).length();
        String title = heading.group(2).strip();
        open.removeIf(s -> s.level() >= level);
        boolean allowed =
            ALLOWED_HEADING.matcher(title).find() || open.stream().anyMatch(Section::allowed);
        current = new Section(level, title, allowed, new StringBuilder());
        open.add(current);
        sections.add(current);
        continue;
      }
      current.text().append(line).append('\n');
    }
    return sections;
  }

  private static List<Path> documents() {
    Path root = repositoryRoot();
    List<Path> files = new ArrayList<>();
    files.add(root.resolve("README.md"));
    try (Stream<Path> docs = Files.walk(root.resolve("docs"))) {
      docs.filter(p -> p.getFileName().toString().toLowerCase(Locale.ROOT).endsWith(".md"))
          .sorted()
          .forEach(files::add);
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
    return files;
  }

  private static Path repositoryRoot() {
    return Path.of(System.getProperty("ledgerline.repository.root"));
  }

  private static String read(Path file) {
    try {
      return Files.readString(file);
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }
}
