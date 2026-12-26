package com.ledgerline.payouts.application;

import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutFile;
import com.ledgerline.payouts.domain.PayoutFileFormat;
import com.ledgerline.payouts.domain.PayoutFileFormat.Rendered;
import com.ledgerline.payouts.persistence.PayoutFileRepository;
import com.ledgerline.payouts.persistence.PayoutRepository;
import com.ledgerline.shared.money.CurrencyUnit;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Records payout instruction files and writes them out.
 *
 * <p>A file's content is a function of its id, date, currency and the payouts it holds, all of
 * which are fixed once it is recorded, so the file can be rendered again at any time, byte for
 * byte; the recorded SHA-256 proves it.
 */
@Service
public class PayoutFileService {

  private final PayoutRepository payouts;
  private final PayoutFileRepository files;
  private final PayoutEvents events;
  private final PayoutMetrics metrics;
  private final PayoutProperties properties;
  private final ObjectProvider<PayoutJobObserver> observer;
  private final PayoutBackstop backstop;
  private final Clock clock;

  PayoutFileService(
      PayoutRepository payouts,
      PayoutFileRepository files,
      PayoutEvents events,
      PayoutMetrics metrics,
      PayoutProperties properties,
      ObjectProvider<PayoutJobObserver> observer,
      PayoutBackstop backstop,
      Clock clock) {
    this.payouts = payouts;
    this.files = files;
    this.events = events;
    this.metrics = metrics;
    this.properties = properties;
    this.observer = observer;
    this.backstop = backstop;
    this.clock = clock;
  }

  /**
   * Records file {@code sequence} of the run's date with every CREATED payout of the date and
   * submits those payouts, in the caller's transaction. A file already recorded under the id is
   * returned as it is, so a step that committed but was not marked complete is not repeated.
   *
   * @throws PayoutException INVALID_PAYOUT_JOB when there is no CREATED payout to submit
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public PayoutFile record(PayoutRun run, int sequence) {
    UUID fileId =
        PayoutFileFormat.fileId(
            run.ledgerId().value(), run.currency().code().value(), run.payoutDate(), sequence);
    Optional<PayoutFile> existing = files.find(fileId);
    if (existing.isPresent()) {
      return existing.get();
    }
    List<Payout> created =
        payouts.lockCreated(run.ledgerId().value(), run.currency().code(), run.payoutDate());
    if (created.isEmpty()) {
      throw new PayoutException(
          PayoutErrorCode.INVALID_PAYOUT_JOB,
          "no CREATED payouts in %s for %s".formatted(run.currency().code(), run.payoutDate()));
    }
    List<UUID> ids = created.stream().map(Payout::id).toList();
    Rendered rendered =
        PayoutFileFormat.render(fileId, run.payoutDate(), run.currency(), files.linesOf(ids));
    Instant now = clock.instant().truncatedTo(ChronoUnit.MICROS);
    PayoutFile file =
        new PayoutFile(
            fileId,
            run.ledgerId().value(),
            run.currency().code(),
            run.payoutDate(),
            sequence,
            PayoutFileFormat.FORMAT_VERSION,
            rendered.payoutCount(),
            rendered.totalMinor(),
            rendered.sha256(),
            now);
    files.insert(file, run.principal());
    payouts.submit(ids, fileId, now);
    for (Payout payout : payouts.ofFile(fileId)) {
      events.reached(payout);
      metrics.transition(payout.status().name());
    }
    backstop.checkNow(run.ledgerId(), null, PayoutBackstop.Operation.RECORD_FILE);
    observer.getIfAvailable(() -> PayoutJobObserver.NONE).fileRecorded(file);
    return file;
  }

  /**
   * The content of a recorded file, rendered again from the database.
   *
   * @throws IllegalStateException when it no longer matches the recorded SHA-256
   */
  @Transactional(readOnly = true)
  public byte[] content(PayoutFile file, CurrencyUnit currency) {
    Rendered rendered =
        PayoutFileFormat.render(file.id(), file.payoutDate(), currency, files.lines(file.id()));
    if (!rendered.sha256().equals(file.sha256())) {
      throw new IllegalStateException(
          "payout file %s renders to %s, not the recorded %s"
              .formatted(file.id(), rendered.sha256(), file.sha256()));
    }
    return rendered.content();
  }

  /**
   * Writes the file to the file directory, replacing a copy with the same name atomically, and
   * returns its path.
   */
  public Path write(PayoutFile file, CurrencyUnit currency) {
    byte[] content = content(file, currency);
    Path directory =
        properties.fileDirectory().resolve(file.ledgerId().toString()).toAbsolutePath();
    Path target = directory.resolve(fileName(file));
    try {
      Files.createDirectories(directory);
      Path temporary = Files.createTempFile(directory, ".payout-", ".tmp");
      try {
        Files.write(temporary, content);
        Files.move(
            temporary, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING);
      } finally {
        Files.deleteIfExists(temporary);
      }
    } catch (IOException e) {
      throw new UncheckedIOException("writing payout file " + file.id() + " failed", e);
    }
    metrics.fileWritten(file.currency().value());
    observer.getIfAvailable(() -> PayoutJobObserver.NONE).fileWritten(file);
    return target;
  }

  /** The file's name: currency, date, sequence and id. */
  public static String fileName(PayoutFile file) {
    return "payouts-%s-%s-%03d-%s.csv"
        .formatted(file.currency().value(), file.payoutDate(), file.fileSequence(), file.id());
  }

  /** The file with this id, or PAYOUT_FILE_NOT_FOUND. */
  @Transactional(readOnly = true)
  public PayoutFile file(UUID id) {
    return files
        .find(id)
        .orElseThrow(() ->
            new PayoutException(
                PayoutErrorCode.PAYOUT_FILE_NOT_FOUND, "payout file " + id + " does not exist"));
  }
}
