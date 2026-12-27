package com.ledgerline.reconciliation.domain;

import java.util.ArrayList;
import java.util.List;

/**
 * The line-level parse errors of one file. Any error rejects the whole file (no partial files); the
 * first errors are kept in the rejection's detail, each with its line number.
 */
public final class LineErrors {

  private static final int KEPT = 5;

  private final List<String> kept = new ArrayList<>();
  private int count;

  public void add(int lineNo, String problem) {
    count++;
    if (kept.size() < KEPT) {
      kept.add("line " + lineNo + ": " + problem);
    }
  }

  public void throwIfAny() {
    if (count > 0) {
      throw new FileRejection(
          RejectReason.LINE_PARSE_ERROR, count + " line error(s); " + String.join("; ", kept));
    }
  }
}
