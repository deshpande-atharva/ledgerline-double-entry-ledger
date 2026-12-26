package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.FileStatus;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.stream.Stream;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.scheduling.annotation.Scheduled;
import org.springframework.stereotype.Component;

/**
 * Registers files dropped under {@code <directory>/inbox/<ledgerId>/<KIND>/<source>/} through the
 * same service as the upload API, attributed to the system principal, and moves each to {@code
 * processed/} or {@code rejected/} under the same relative path once its job has run. A file whose
 * job did not finish (for example a settlement report whose batch is not closed yet) stays in the
 * inbox and is submitted again on the next poll, which resumes its job. Off unless enabled.
 */
@Component
@ConditionalOnProperty(name = "ledgerline.reconciliation.poller.enabled", havingValue = "true")
public class InboundFilePoller {

  private static final Logger log = LoggerFactory.getLogger(InboundFilePoller.class);
  private static final PrincipalId SYSTEM_PRINCIPAL = PrincipalId.of(new UUID(0, 0));

  private final InboundFileService intake;
  private final Path root;

  InboundFilePoller(InboundFileService intake, ReconciliationProperties properties) {
    this.intake = intake;
    this.root = properties.poller().directory();
  }

  @Scheduled(
      initialDelayString = "${ledgerline.reconciliation.poller.interval:PT1M}",
      fixedDelayString = "${ledgerline.reconciliation.poller.interval:PT1M}")
  public void poll() {
    pollOnce();
  }

  /** Processes every file in the inbox once; returns how many were moved out of it. */
  public int pollOnce() {
    Path inbox = root.resolve("inbox");
    if (!Files.isDirectory(inbox)) {
      return 0;
    }
    List<Path> found = new ArrayList<>();
    try (Stream<Path> walk = Files.walk(inbox, 4)) {
      walk.filter(Files::isRegularFile).sorted().forEach(found::add);
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
    int moved = 0;
    for (Path path : found) {
      Path relative = inbox.relativize(path);
      if (relative.getNameCount() != 4) {
        log.warn("Ignoring inbound file {}: expected <ledgerId>/<KIND>/<source>/<file>", relative);
        continue;
      }
      try {
        LedgerId ledgerId = LedgerId.of(UUID.fromString(relative.getName(0).toString()));
        FileKind kind = FileKind.valueOf(relative.getName(1).toString());
        String source = relative.getName(2).toString();
        InboundFileService.Submission submission =
            intake.submit(
                ledgerId,
                kind,
                source,
                relative.getFileName().toString(),
                Files.readAllBytes(path),
                SYSTEM_PRINCIPAL);
        if (!submission.created()
            && (submission.file().status() == FileStatus.RECEIVED
                || submission.file().status() == FileStatus.PARSED)) {
          submission = intake.retry(ledgerId, submission.file().id());
        }
        FileStatus status = submission.file().status();
        if (status == FileStatus.RECONCILED || status == FileStatus.REJECTED) {
          Path target =
              root.resolve(status == FileStatus.RECONCILED ? "processed" : "rejected")
                  .resolve(relative);
          Files.createDirectories(target.getParent());
          Files.move(path, target, StandardCopyOption.REPLACE_EXISTING);
          moved++;
        }
      } catch (IOException e) {
        log.warn("Inbound file {} could not be read or moved: {}", relative, e.getMessage());
      } catch (RuntimeException e) {
        log.warn("Inbound file {} was not registered: {}", relative, e.getMessage());
      }
    }
    return moved;
  }
}
