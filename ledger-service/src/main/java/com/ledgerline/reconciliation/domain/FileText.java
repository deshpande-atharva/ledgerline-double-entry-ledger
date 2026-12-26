package com.ledgerline.reconciliation.domain;

import java.util.ArrayList;
import java.util.List;

/**
 * Splits an inbound file into lines under strict rules, before anything is parsed: printable
 * US-ASCII only, LF line endings with a final LF, no carriage returns, no quote characters (fields
 * are never quoted, so a quote can only be an attempt to smuggle a separator), bounded line length
 * and line count. File content is untrusted input.
 */
public final class FileText {

  public static final int MAX_LINE_LENGTH = 1024;
  public static final int MAX_LINES = 200_000;

  private FileText() {}

  public static List<String> lines(byte[] content) {
    if (content.length == 0) {
      throw new FileRejection(RejectReason.EMPTY_FILE, "the file is empty");
    }
    if (content[content.length - 1] != '\n') {
      throw new FileRejection(RejectReason.NOT_TEXT, "the file does not end with a line feed");
    }
    List<String> lines = new ArrayList<>();
    StringBuilder line = new StringBuilder();
    for (int i = 0; i < content.length; i++) {
      int b = content[i] & 0xff;
      if (b == '\n') {
        if (lines.size() == MAX_LINES) {
          throw new FileRejection(
              RejectReason.TOO_MANY_LINES, "the file has more than " + MAX_LINES + " lines");
        }
        lines.add(line.toString());
        line.setLength(0);
        continue;
      }
      if (b < 0x20 || b > 0x7e || b == '"') {
        throw new FileRejection(
            RejectReason.NOT_TEXT,
            "line %d has a byte that is not printable US-ASCII or is a quote (0x%02x)"
                .formatted(lines.size() + 1, b));
      }
      if (line.length() == MAX_LINE_LENGTH) {
        throw new FileRejection(
            RejectReason.LINE_TOO_LONG,
            "line %d is longer than %d characters".formatted(lines.size() + 1, MAX_LINE_LENGTH));
      }
      line.append((char) b);
    }
    return List.copyOf(lines);
  }

  /** The comma-separated fields of a line; fields are never quoted. */
  public static String[] fields(String line) {
    return line.split(",", -1);
  }
}
