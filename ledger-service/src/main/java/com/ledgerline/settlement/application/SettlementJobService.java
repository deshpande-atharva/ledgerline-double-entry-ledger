package com.ledgerline.settlement.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.settlement.domain.SettlementErrorCode;
import com.ledgerline.settlement.domain.SettlementException;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Clock;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.util.Comparator;
import java.util.List;
import java.util.Optional;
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
 * Launches, restarts and reports settlement jobs.
 *
 * <p>Jobs run synchronously in the calling thread. Launches of the same batch are serialized across
 * application instances by a PostgreSQL session advisory lock held on a dedicated connection for
 * the whole run, outside any transaction; a launch that finds the lock taken is rejected with
 * SETTLEMENT_JOB_RUNNING instead of waiting. The job's own steps keep the batch correct even
 * without that lock.
 */
@Service
public class SettlementJobService {

  private static final Logger log = LoggerFactory.getLogger(SettlementJobService.class);

  /** The principal of scheduled jobs: the system API key. */
  public static final PrincipalId SYSTEM_PRINCIPAL = PrincipalId.of(new UUID(0, 0));

  private final JobOperator operator;
  private final JobRepository repository;
  private final Job job;
  private final SettlementRunResolver resolver;
  private final DataSource dataSource;
  private final Clock clock;

  SettlementJobService(
      JobOperator operator,
      JobRepository repository,
      Job settlementAssignmentJob,
      SettlementRunResolver resolver,
      DataSource dataSource,
      Clock clock) {
    this.operator = operator;
    this.repository = repository;
    this.job = settlementAssignmentJob;
    this.resolver = resolver;
    this.dataSource = dataSource;
    this.clock = clock;
  }

  /** A step of a job execution. */
  public record StepView(
      String name,
      String status,
      long readCount,
      long writeCount,
      long commitCount,
      long rollbackCount) {}

  /** A job execution and the batch it settles. */
  public record JobView(
      long executionId,
      long instanceId,
      String status,
      String exitCode,
      String exitDescription,
      String integrationCode,
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate settlementDate,
      Optional<LocalDateTime> startedAt,
      Optional<LocalDateTime> endedAt,
      List<StepView> steps,
      boolean alreadyComplete) {}

  /**
   * Runs the job for one batch and returns its execution. A job already completed for the batch is
   * not run again: its last execution is returned with {@code alreadyComplete}. A failed job is
   * resumed from its failed step.
   *
   * @throws SettlementException INTEGRATION_NOT_FOUND, PROCESSOR_NOT_FOUND,
   *     SETTLEMENT_TERMS_NOT_FOUND, CALENDAR_NOT_FOUND or FEE_SCHEDULE_NOT_FOUND when the job could
   *     not run; SETTLEMENT_JOB_RUNNING when the job of the same batch is running
   */
  public JobView launch(
      String integrationCode,
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate settlementDate,
      PrincipalId principal) {
    if (TransactionSynchronizationManager.isActualTransactionActive()) {
      throw new IllegalStateException("settlement jobs run outside any transaction");
    }
    resolver.resolve(integrationCode, ledgerId, currency, settlementDate, principal);
    JobParameters parameters =
        new JobParametersBuilder()
            .addString(SettlementJobConfiguration.INTEGRATION, integrationCode)
            .addString(SettlementJobConfiguration.LEDGER, ledgerId.value().toString())
            .addString(SettlementJobConfiguration.CURRENCY, currency.value())
            .addLocalDate(SettlementJobConfiguration.SETTLEMENT_DATE, settlementDate)
            .addString(SettlementJobConfiguration.PRINCIPAL, principal.value().toString(), false)
            .toJobParameters();
    String lockKey =
        "settlement-job:%s:%s:%s:%s"
            .formatted(integrationCode, ledgerId.value(), currency.value(), settlementDate);
    Connection connection = DataSourceUtils.getConnection(dataSource);
    try {
      if (!advisoryLock(connection, "pg_try_advisory_lock", lockKey)) {
        throw running(integrationCode, ledgerId, currency, settlementDate);
      }
      try {
        recoverAbandoned(parameters);
        JobExecution execution = operator.start(job, parameters);
        if (execution.getStatus() != BatchStatus.COMPLETED) {
          log.error(
              "Settlement job {} for {} {} {} ended {}: {}",
              execution.getId(),
              integrationCode,
              currency.value(),
              settlementDate,
              execution.getStatus(),
              execution.getAllFailureExceptions());
        }
        return view(execution, false);
      } catch (JobInstanceAlreadyCompleteException e) {
        JobExecution last =
            repository.getLastJobExecution(SettlementJobConfiguration.JOB_NAME, parameters);
        return view(last, true);
      } catch (JobExecutionAlreadyRunningException e) {
        throw running(integrationCode, ledgerId, currency, settlementDate);
      } catch (JobRestartException | InvalidJobParametersException e) {
        throw new SettlementException(
            SettlementErrorCode.SETTLEMENT_JOB_NOT_RESTARTABLE, e.getMessage());
      } finally {
        advisoryLock(connection, "pg_advisory_unlock", lockKey);
      }
    } finally {
      DataSourceUtils.releaseConnection(connection, dataSource);
    }
  }

  /**
   * Like {@link #launch}, for operators: refuses a settlement date whose cutoff has not passed,
   * since closing that batch early would leave the rest of its items to settle late in a later
   * batch.
   *
   * @throws SettlementException INVALID_SETTLEMENT_JOB when items can still settle on the date
   */
  public JobView launchAfterCutoff(
      String integrationCode,
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate settlementDate,
      PrincipalId principal) {
    SettlementRun run =
        resolver.resolve(integrationCode, ledgerId, currency, settlementDate, principal);
    if (run.settledBefore().isAfter(clock.instant())) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_SETTLEMENT_JOB,
          "items can settle on %s until %s; the batch closes after that cutoff"
              .formatted(settlementDate, run.settledBefore()));
    }
    return launch(integrationCode, ledgerId, currency, settlementDate, principal);
  }

  /**
   * Runs the batch of a failed, stopped or abandoned execution again, from its failed step.
   *
   * @throws SettlementException SETTLEMENT_JOB_NOT_FOUND, SETTLEMENT_JOB_NOT_RESTARTABLE when the
   *     execution completed, or SETTLEMENT_JOB_RUNNING when it is still running
   */
  public JobView restart(long executionId) {
    JobExecution execution = execution(executionId);
    if (execution.getStatus() == BatchStatus.COMPLETED) {
      throw new SettlementException(
          SettlementErrorCode.SETTLEMENT_JOB_NOT_RESTARTABLE,
          "settlement job " + executionId + " is " + execution.getStatus());
    }
    JobParameters p = execution.getJobParameters();
    String principal = p.getString(SettlementJobConfiguration.PRINCIPAL);
    return launch(
        p.getString(SettlementJobConfiguration.INTEGRATION),
        LedgerId.of(UUID.fromString(p.getString(SettlementJobConfiguration.LEDGER))),
        CurrencyCode.of(p.getString(SettlementJobConfiguration.CURRENCY)),
        p.getLocalDate(SettlementJobConfiguration.SETTLEMENT_DATE),
        principal == null ? SYSTEM_PRINCIPAL : PrincipalId.of(UUID.fromString(principal)));
  }

  /** The execution with this id. */
  public JobView status(long executionId) {
    return view(execution(executionId), false);
  }

  /** The executions of the job of one batch, latest first. */
  public List<JobView> executions(
      String integrationCode, LedgerId ledgerId, CurrencyCode currency, LocalDate settlementDate) {
    JobParameters parameters =
        new JobParametersBuilder()
            .addString(SettlementJobConfiguration.INTEGRATION, integrationCode)
            .addString(SettlementJobConfiguration.LEDGER, ledgerId.value().toString())
            .addString(SettlementJobConfiguration.CURRENCY, currency.value())
            .addLocalDate(SettlementJobConfiguration.SETTLEMENT_DATE, settlementDate)
            .toJobParameters();
    JobInstance instance =
        repository.getJobInstance(SettlementJobConfiguration.JOB_NAME, parameters);
    if (instance == null) {
      return List.of();
    }
    return repository.getJobExecutions(instance).stream()
        .sorted(Comparator.comparingLong(JobExecution::getId).reversed())
        .map(e -> view(e, false))
        .toList();
  }

  private JobExecution execution(long executionId) {
    JobExecution execution = repository.getJobExecution(executionId);
    if (execution == null
        || !SettlementJobConfiguration.JOB_NAME.equals(execution.getJobInstance().getJobName())) {
      throw new SettlementException(
          SettlementErrorCode.SETTLEMENT_JOB_NOT_FOUND,
          "settlement job " + executionId + " does not exist");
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
    return new JobView(
        e.getId(),
        e.getJobInstanceId(),
        e.getStatus().name(),
        e.getExitStatus().getExitCode(),
        e.getExitStatus().getExitDescription(),
        p.getString(SettlementJobConfiguration.INTEGRATION),
        LedgerId.of(UUID.fromString(p.getString(SettlementJobConfiguration.LEDGER))),
        CurrencyCode.of(p.getString(SettlementJobConfiguration.CURRENCY)),
        p.getLocalDate(SettlementJobConfiguration.SETTLEMENT_DATE),
        Optional.ofNullable(e.getStartTime()),
        Optional.ofNullable(e.getEndTime()),
        steps,
        alreadyComplete);
  }

  /**
   * Marks executions of this batch's job that the repository still shows as running, but that no
   * process runs, as failed, so that the next start resumes them from their failed step. Called
   * while holding the batch's advisory lock: every run holds that lock until it ends, and the lock
   * is released when the session of a process that died ends, so a running execution found here was
   * abandoned.
   */
  private void recoverAbandoned(JobParameters parameters) {
    JobInstance instance =
        repository.getJobInstance(SettlementJobConfiguration.JOB_NAME, parameters);
    if (instance == null) {
      return;
    }
    for (JobExecution e : repository.getJobExecutions(instance)) {
      if (e.isRunning()) {
        log.warn(
            "Settlement job {} was left {} by a process that ended; marking it failed to resume it",
            e.getId(),
            e.getStatus());
        operator.recover(repository.getJobExecution(e.getId()));
      }
    }
  }

  private static SettlementException running(
      String integrationCode, LedgerId ledgerId, CurrencyCode currency, LocalDate date) {
    return new SettlementException(
        SettlementErrorCode.SETTLEMENT_JOB_RUNNING,
        "the settlement job of %s %s %s in ledger %s is running"
            .formatted(integrationCode, currency.value(), date, ledgerId));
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
      throw new IllegalStateException("settlement job lock failed", e);
    }
  }
}
