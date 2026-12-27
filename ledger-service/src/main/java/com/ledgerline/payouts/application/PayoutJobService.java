package com.ledgerline.payouts.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutFile;
import com.ledgerline.payouts.domain.PayoutFileFormat;
import com.ledgerline.payouts.persistence.PayoutFileRepository;
import com.ledgerline.payouts.persistence.PayoutRepository;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Clock;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.ZoneOffset;
import java.util.Comparator;
import java.util.List;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import javax.sql.DataSource;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.batch.core.BatchStatus;
import org.springframework.batch.core.job.Job;
import org.springframework.batch.core.job.JobExecution;
import org.springframework.batch.core.job.JobInstance;
import org.springframework.batch.core.job.parameters.InvalidJobParametersException;
import org.springframework.batch.core.job.parameters.JobParameters;
import org.springframework.batch.core.job.parameters.JobParametersBuilder;
import org.springframework.batch.core.launch.JobExecutionAlreadyRunningException;
import org.springframework.batch.core.launch.JobInstanceAlreadyCompleteException;
import org.springframework.batch.core.launch.JobOperator;
import org.springframework.batch.core.launch.JobRestartException;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.batch.core.step.StepExecution;
import org.springframework.jdbc.datasource.DataSourceUtils;
import org.springframework.stereotype.Service;
import org.springframework.transaction.support.TransactionSynchronizationManager;

/**
 * Launches, restarts and reports the payout jobs.
 *
 * <p>Jobs run synchronously in the calling thread. The jobs of one ledger, currency and payout
 * date, assembly and file alike, are serialized across application instances by a PostgreSQL
 * session advisory lock held on a dedicated connection for the whole run, outside any transaction;
 * a launch that finds it taken is refused with PAYOUT_JOB_RUNNING. The jobs stay correct without
 * that lock.
 */
@Service
public class PayoutJobService {

  private static final Logger log = LoggerFactory.getLogger(PayoutJobService.class);

  /** The principal of scheduled jobs: the system API key. */
  public static final PrincipalId SYSTEM_PRINCIPAL = PrincipalId.of(new UUID(0, 0));

  private static final Set<String> JOBS =
      Set.of(PayoutJobConfiguration.ASSEMBLY_JOB, PayoutJobConfiguration.FILE_JOB);

  private final JobOperator operator;
  private final JobRepository repository;
  private final Job assemblyJob;
  private final Job fileJob;
  private final PayoutRepository payouts;
  private final PayoutFileRepository files;
  private final DataSource dataSource;
  private final Clock clock;

  PayoutJobService(
      JobOperator operator,
      JobRepository repository,
      Job payoutAssemblyJob,
      Job payoutFileJob,
      PayoutRepository payouts,
      PayoutFileRepository files,
      DataSource dataSource,
      Clock clock) {
    this.operator = operator;
    this.repository = repository;
    this.assemblyJob = payoutAssemblyJob;
    this.fileJob = payoutFileJob;
    this.payouts = payouts;
    this.files = files;
    this.dataSource = dataSource;
    this.clock = clock;
  }

  /** The payout jobs. */
  public enum Kind {
    ASSEMBLY,
    FILE
  }

  /** A step of a job execution. */
  public record StepView(
      String name,
      String status,
      long readCount,
      long writeCount,
      long commitCount,
      long rollbackCount) {}

  /** A payout job execution. */
  public record JobView(
      long executionId,
      long instanceId,
      Kind kind,
      String status,
      String exitCode,
      String exitDescription,
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate payoutDate,
      Optional<Integer> fileSequence,
      Optional<UUID> payoutFileId,
      Optional<LocalDateTime> startedAt,
      Optional<LocalDateTime> endedAt,
      List<StepView> steps,
      boolean alreadyComplete) {}

  /**
   * Assembles the payouts of a ledger, currency and payout date. An assembly already completed for
   * the date is not run again: its last execution is returned with {@code alreadyComplete}.
   *
   * @throws PayoutException INVALID_PAYOUT_JOB for a payout date after today (UTC), since wallet
   *     items would become payable early; PAYOUT_JOB_RUNNING when a job of the date is running
   */
  public JobView launchAssembly(
      LedgerId ledgerId, CurrencyCode currency, LocalDate payoutDate, PrincipalId principal) {
    requireNotFuture(payoutDate);
    return locked(
        ledgerId,
        currency,
        payoutDate,
        () -> start(assemblyJob, parameters(ledgerId, currency, payoutDate, null, principal)));
  }

  /**
   * Records, submits and writes the next payout file of a ledger, currency and payout date. When
   * the date's latest file was recorded but its job did not complete, that job is resumed instead.
   *
   * @throws PayoutException INVALID_PAYOUT_JOB for a future date or when there is no CREATED payout
   *     to submit; PAYOUT_JOB_RUNNING when a job of the date is running
   */
  public JobView launchFile(
      LedgerId ledgerId, CurrencyCode currency, LocalDate payoutDate, PrincipalId principal) {
    requireNotFuture(payoutDate);
    return locked(
        ledgerId,
        currency,
        payoutDate,
        () -> {
          List<PayoutFile> existing = files.ofDate(ledgerId.value(), currency, payoutDate);
          int latest = existing.stream().mapToInt(PayoutFile::fileSequence).max().orElse(0);
          if (latest > 0) {
            JobParameters previous = parameters(ledgerId, currency, payoutDate, latest, principal);
            JobExecution last =
                repository.getLastJobExecution(PayoutJobConfiguration.FILE_JOB, previous);
            if (last != null && last.getStatus() != BatchStatus.COMPLETED) {
              return start(fileJob, previous);
            }
          }
          if (payouts.countCreated(ledgerId.value(), currency, payoutDate) == 0) {
            throw new PayoutException(
                PayoutErrorCode.INVALID_PAYOUT_JOB,
                "no CREATED payouts in %s for %s in ledger %s"
                    .formatted(currency, payoutDate, ledgerId));
          }
          return start(fileJob, parameters(ledgerId, currency, payoutDate, latest + 1, principal));
        });
  }

  /**
   * Runs a failed, stopped or abandoned execution again, from where it failed.
   *
   * @throws PayoutException PAYOUT_JOB_NOT_FOUND, PAYOUT_JOB_NOT_RESTARTABLE when the execution
   *     completed, or PAYOUT_JOB_RUNNING when a job of its date is still running
   */
  public JobView restart(long executionId) {
    JobExecution execution = execution(executionId);
    if (execution.getStatus() == BatchStatus.COMPLETED) {
      throw new PayoutException(
          PayoutErrorCode.PAYOUT_JOB_NOT_RESTARTABLE,
          "payout job " + executionId + " is " + execution.getStatus());
    }
    Job job =
        PayoutJobConfiguration.ASSEMBLY_JOB.equals(execution.getJobInstance().getJobName())
            ? assemblyJob
            : fileJob;
    JobParameters p = execution.getJobParameters();
    return locked(
        LedgerId.of(UUID.fromString(p.getString(PayoutJobConfiguration.LEDGER))),
        CurrencyCode.of(p.getString(PayoutJobConfiguration.CURRENCY)),
        p.getLocalDate(PayoutJobConfiguration.PAYOUT_DATE),
        () -> start(job, p));
  }

  /** The execution with this id. */
  public JobView status(long executionId) {
    return view(execution(executionId), false);
  }

  /** The executions of one job instance, latest first. */
  public List<JobView> executions(
      Kind kind,
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate payoutDate,
      Integer fileSequence) {
    String name =
        kind == Kind.ASSEMBLY
            ? PayoutJobConfiguration.ASSEMBLY_JOB
            : PayoutJobConfiguration.FILE_JOB;
    JobInstance instance =
        repository.getJobInstance(
            name, parameters(ledgerId, currency, payoutDate, fileSequence, null));
    if (instance == null) {
      return List.of();
    }
    return repository.getJobExecutions(instance).stream()
        .sorted(Comparator.comparingLong(JobExecution::getId).reversed())
        .map(e -> view(e, false))
        .toList();
  }

  private JobView locked(
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate date,
      java.util.function.Supplier<JobView> body) {
    if (TransactionSynchronizationManager.isActualTransactionActive()) {
      throw new IllegalStateException("payout jobs run outside any transaction");
    }
    String lockKey = "payout-job:%s:%s:%s".formatted(ledgerId.value(), currency.value(), date);
    Connection connection = DataSourceUtils.getConnection(dataSource);
    try {
      if (!advisoryLock(connection, "pg_try_advisory_lock", lockKey)) {
        throw running(ledgerId, currency, date);
      }
      try {
        return body.get();
      } finally {
        advisoryLock(connection, "pg_advisory_unlock", lockKey);
      }
    } finally {
      DataSourceUtils.releaseConnection(connection, dataSource);
    }
  }

  private JobView start(Job job, JobParameters parameters) {
    try {
      recoverAbandoned(job.getName(), parameters);
      JobExecution execution = operator.start(job, parameters);
      if (execution.getStatus() != BatchStatus.COMPLETED) {
        log.error(
            "Payout job {} {} for {} {} ended {}: {}",
            job.getName(),
            execution.getId(),
            parameters.getString(PayoutJobConfiguration.CURRENCY),
            parameters.getLocalDate(PayoutJobConfiguration.PAYOUT_DATE),
            execution.getStatus(),
            execution.getAllFailureExceptions());
      }
      return view(execution, false);
    } catch (JobInstanceAlreadyCompleteException e) {
      return view(repository.getLastJobExecution(job.getName(), parameters), true);
    } catch (JobExecutionAlreadyRunningException e) {
      throw running(
          LedgerId.of(UUID.fromString(parameters.getString(PayoutJobConfiguration.LEDGER))),
          CurrencyCode.of(parameters.getString(PayoutJobConfiguration.CURRENCY)),
          parameters.getLocalDate(PayoutJobConfiguration.PAYOUT_DATE));
    } catch (JobRestartException | InvalidJobParametersException e) {
      throw new PayoutException(PayoutErrorCode.PAYOUT_JOB_NOT_RESTARTABLE, e.getMessage());
    }
  }

  private void requireNotFuture(LocalDate payoutDate) {
    LocalDate today = clock.instant().atZone(ZoneOffset.UTC).toLocalDate();
    if (payoutDate.isAfter(today)) {
      throw new PayoutException(
          PayoutErrorCode.INVALID_PAYOUT_JOB,
          "payout date %s is after today (%s)".formatted(payoutDate, today));
    }
  }

  private static JobParameters parameters(
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate payoutDate,
      Integer fileSequence,
      PrincipalId principal) {
    JobParametersBuilder builder =
        new JobParametersBuilder()
            .addString(PayoutJobConfiguration.LEDGER, ledgerId.value().toString())
            .addString(PayoutJobConfiguration.CURRENCY, currency.value())
            .addLocalDate(PayoutJobConfiguration.PAYOUT_DATE, payoutDate);
    if (fileSequence != null) {
      builder.addLong(PayoutJobConfiguration.FILE_SEQUENCE, fileSequence.longValue());
    }
    if (principal != null) {
      builder.addString(PayoutJobConfiguration.PRINCIPAL, principal.value().toString(), false);
    }
    return builder.toJobParameters();
  }

  private JobExecution execution(long executionId) {
    JobExecution execution = repository.getJobExecution(executionId);
    if (execution == null || !JOBS.contains(execution.getJobInstance().getJobName())) {
      throw new PayoutException(
          PayoutErrorCode.PAYOUT_JOB_NOT_FOUND, "payout job " + executionId + " does not exist");
    }
    return execution;
  }

  private static JobView view(JobExecution e, boolean alreadyComplete) {
    JobParameters p = e.getJobParameters();
    List<StepView> steps =
        e.getStepExecutions().stream()
            .sorted(Comparator.comparingLong(StepExecution::getId))
            .map(s ->
                new StepView(
                    s.getStepName(),
                    s.getStatus().name(),
                    s.getReadCount(),
                    s.getWriteCount(),
                    s.getCommitCount(),
                    s.getRollbackCount()))
            .toList();
    boolean assembly = PayoutJobConfiguration.ASSEMBLY_JOB.equals(e.getJobInstance().getJobName());
    LedgerId ledgerId = LedgerId.of(UUID.fromString(p.getString(PayoutJobConfiguration.LEDGER)));
    CurrencyCode currency = CurrencyCode.of(p.getString(PayoutJobConfiguration.CURRENCY));
    LocalDate date = p.getLocalDate(PayoutJobConfiguration.PAYOUT_DATE);
    Long sequence = p.getLong(PayoutJobConfiguration.FILE_SEQUENCE);
    Optional<Integer> fileSequence =
        assembly || sequence == null ? Optional.empty() : Optional.of(sequence.intValue());
    return new JobView(
        e.getId(),
        e.getJobInstanceId(),
        assembly ? Kind.ASSEMBLY : Kind.FILE,
        e.getStatus().name(),
        e.getExitStatus().getExitCode(),
        e.getExitStatus().getExitDescription(),
        ledgerId,
        currency,
        date,
        fileSequence,
        fileSequence.map(
            seq -> PayoutFileFormat.fileId(ledgerId.value(), currency.value(), date, seq)),
        Optional.ofNullable(e.getStartTime()),
        Optional.ofNullable(e.getEndTime()),
        steps,
        alreadyComplete);
  }

  private static PayoutException running(LedgerId ledgerId, CurrencyCode currency, LocalDate date) {
    return new PayoutException(
        PayoutErrorCode.PAYOUT_JOB_RUNNING,
        "a payout job of %s %s in ledger %s is running"
            .formatted(currency.value(), date, ledgerId));
  }

  /**
   * Marks executions of this job instance that the repository still shows as running, but that no
   * process runs, as failed, so that the start resumes them from where they failed. Called while
   * holding the date's advisory lock: every run holds that lock until it ends, and the lock is
   * released when the session of a process that died ends, so a running execution found here was
   * abandoned.
   */
  private void recoverAbandoned(String jobName, JobParameters parameters) {
    JobInstance instance = repository.getJobInstance(jobName, parameters);
    if (instance == null) {
      return;
    }
    for (JobExecution e : repository.getJobExecutions(instance)) {
      if (e.isRunning()) {
        log.warn(
            "Payout job {} {} was left {} by a process that ended; marking it failed to resume it",
            jobName,
            e.getId(),
            e.getStatus());
        operator.recover(repository.getJobExecution(e.getId()));
      }
    }
  }

  private static boolean advisoryLock(Connection connection, String function, String key) {
    try (PreparedStatement statement =
        connection.prepareStatement("SELECT " + function + "(hashtextextended(?, 0))")) {
      statement.setString(1, key);
      try (ResultSet rs = statement.executeQuery()) {
        rs.next();
        return rs.getBoolean(1);
      }
    } catch (SQLException e) {
      throw new IllegalStateException("payout job lock failed", e);
    }
  }
}
