package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.application.ReconciliationJobService.JobRun;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.FileStatus;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.domain.ReconciliationErrorCode;
import com.ledgerline.reconciliation.domain.ReconciliationException;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import java.util.Optional;
import java.util.UUID;
import java.util.regex.Pattern;
import org.springframework.stereotype.Service;

/**
 * Registers inbound files, from the upload API and the directory poller alike, and runs their job.
 * The same bytes are registered once (sha256 is unique): submitting them again returns the existing
 * file, and runs its job again only if it never finished.
 */
@Service
public class InboundFileService {

  private static final Pattern SOURCE = Pattern.compile("^[A-Za-z0-9._-]{1,64}$");

  private final InboundFileRepository files;
  private final ReconciliationJobService jobs;
  private final LedgerQueryService ledger;
  private final ReconciliationProperties properties;

  InboundFileService(
      InboundFileRepository files,
      ReconciliationJobService jobs,
      LedgerQueryService ledger,
      ReconciliationProperties properties) {
    this.files = files;
    this.jobs = jobs;
    this.ledger = ledger;
    this.properties = properties;
  }

  /** A registered file, whether this submission created it, and its last job run. */
  public record Submission(InboundFile file, boolean created, Optional<JobRun> job) {}

  /**
   * Registers a file and runs its job, outside any transaction. Submitting bytes that are already
   * registered returns that file as it stands and runs nothing; an unfinished file is resumed with
   * {@link #retry}.
   *
   * @throws ReconciliationException INBOUND_FILE_TOO_LARGE; INVALID_INBOUND_FILE for an empty file,
   *     a malformed source or file name, or bytes already registered for another ledger;
   *     INBOUND_FILE_NOT_FOUND for an unknown ledger
   */
  public Submission submit(
      LedgerId ledgerId,
      FileKind kind,
      String source,
      String fileName,
      byte[] content,
      PrincipalId principal) {
    if (content.length > properties.maxFileBytes()) {
      throw new ReconciliationException(
          ReconciliationErrorCode.INBOUND_FILE_TOO_LARGE,
          "the file has %d bytes; at most %d are accepted"
              .formatted(content.length, properties.maxFileBytes()));
    }
    if (content.length == 0) {
      throw invalid("the file is empty");
    }
    if (source == null || !SOURCE.matcher(source).matches()) {
      throw invalid("source must be 1 to 64 letters, digits, dots, underscores or hyphens");
    }
    String name = fileName == null || fileName.isBlank() ? null : fileName.strip();
    if (name != null && (name.length() > 255 || name.chars().anyMatch(c -> c < 0x20 || c > 0x7e))) {
      throw invalid("the file name must be at most 255 printable ASCII characters");
    }
    if (ledger.ledger(ledgerId).isEmpty()) {
      throw new ReconciliationException(
          ReconciliationErrorCode.INBOUND_FILE_NOT_FOUND, "ledger " + ledgerId + " does not exist");
    }
    String sha256 = sha256(content);
    boolean created =
        files.insertIfAbsent(
            UUID.randomUUID(),
            kind,
            source,
            ledgerId.value(),
            sha256,
            name,
            content,
            principal.value());
    InboundFile file = files.findBySha256(sha256).orElseThrow();
    if (!file.ledgerId().equals(ledgerId.value())) {
      throw invalid("the same bytes were already registered elsewhere; files are registered once");
    }
    Optional<JobRun> job = created ? jobs.run(file.id()) : jobs.last(file.id());
    return new Submission(files.find(file.id()).orElseThrow(), created, job);
  }

  /**
   * Runs a file's job again: after a failure it resumes at the failed step.
   *
   * @throws ReconciliationException RECONCILIATION_JOB_RUNNING while the file's job runs elsewhere
   */
  public Submission retry(LedgerId ledgerId, UUID fileId) {
    InboundFile file = file(ledgerId, fileId);
    Optional<JobRun> job = unfinished(file) ? jobs.run(fileId) : jobs.last(fileId);
    return new Submission(files.find(fileId).orElseThrow(), false, job);
  }

  public InboundFile file(LedgerId ledgerId, UUID fileId) {
    return files
        .find(fileId)
        .filter(f -> f.ledgerId().equals(ledgerId.value()))
        .orElseThrow(() ->
            new ReconciliationException(
                ReconciliationErrorCode.INBOUND_FILE_NOT_FOUND,
                "inbound file " + fileId + " does not exist"));
  }

  public Optional<JobRun> lastJob(UUID fileId) {
    return jobs.last(fileId);
  }

  private static boolean unfinished(InboundFile file) {
    return file.status() == FileStatus.RECEIVED || file.status() == FileStatus.PARSED;
  }

  private static ReconciliationException invalid(String message) {
    return new ReconciliationException(ReconciliationErrorCode.INVALID_INBOUND_FILE, message);
  }

  static String sha256(byte[] content) {
    try {
      return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(content));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException("SHA-256 is unavailable", e);
    }
  }
}
