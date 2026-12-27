package com.ledgerline.reconciliation.application;

import com.ledgerline.reconciliation.domain.ReconciliationErrorCode;
import com.ledgerline.reconciliation.domain.ReconciliationException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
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
import org.springframework.jdbc.datasource.DataSourceUtils;
import org.springframework.stereotype.Service;
import org.springframework.transaction.support.TransactionSynchronizationManager;

/**
 * Runs the inbound file job of a file synchronously in the calling thread, outside any transaction,
 * holding a session advisory lock of the file so that one job of a file runs at a time. Running it
 * again after a failure restarts it at the failed step; running it after it completed does nothing.
 */
@Service
public class ReconciliationJobService {

  private static final Logger log = LoggerFactory.getLogger(ReconciliationJobService.class);
  private static final String JOB_NAME = ReconciliationJobConfiguration.JOB;

  private final JobOperator operator;
  private final JobRepository repository;
  private final Job job;
  private final DataSource dataSource;

  ReconciliationJobService(
      JobOperator operator, JobRepository repository, Job inboundFileJob, DataSource dataSource) {
    this.operator = operator;
    this.repository = repository;
    this.job = inboundFileJob;
    this.dataSource = dataSource;
  }

  /** The last execution of a file's job: its status and, when it failed, why. */
  public record JobRun(long executionId, String status, Optional<String> failure) {}

  public Optional<JobRun> run(UUID fileId) {
    if (TransactionSynchronizationManager.isActualTransactionActive()) {
      throw new IllegalStateException("the inbound file job runs outside any transaction");
    }
    String lockKey = "inbound-file-job:" + fileId;
    Connection connection = DataSourceUtils.getConnection(dataSource);
    try {
      if (!advisoryLock(connection, "pg_try_advisory_lock", lockKey)) {
        throw new ReconciliationException(
            ReconciliationErrorCode.RECONCILIATION_JOB_RUNNING,
            "the job of inbound file " + fileId + " is running");
      }
      try {
        return start(fileId);
      } finally {
        advisoryLock(connection, "pg_advisory_unlock", lockKey);
      }
    } finally {
      DataSourceUtils.releaseConnection(connection, dataSource);
    }
  }

  private Optional<JobRun> start(UUID fileId) {
    JobParameters parameters = parameters(fileId);
    try {
      recoverAbandoned(fileId, parameters);
      JobExecution execution = operator.start(job, parameters);
      if (execution.getStatus() != BatchStatus.COMPLETED) {
        log.warn(
            "Inbound file job {} for file {} ended {}: {}",
            execution.getId(),
            fileId,
            execution.getStatus(),
            execution.getAllFailureExceptions().stream().map(Throwable::getMessage).toList());
      }
      return Optional.of(view(execution));
    } catch (JobInstanceAlreadyCompleteException | JobExecutionAlreadyRunningException e) {
      return last(fileId);
    } catch (JobRestartException | InvalidJobParametersException e) {
      throw new IllegalStateException("inbound file job for " + fileId + " cannot run", e);
    }
  }

  /**
   * Marks executions of the file's job that the repository still shows as running, but that no
   * process runs, as failed, so that the start resumes them from their failed step. Called while
   * holding the file's advisory lock: every run holds that lock until it ends, and the lock is
   * released when the session of a process that died ends, so a running execution found here was
   * abandoned.
   */
  private void recoverAbandoned(UUID fileId, JobParameters parameters) {
    JobInstance instance = repository.getJobInstance(JOB_NAME, parameters);
    if (instance == null) {
      return;
    }
    for (JobExecution e : repository.getJobExecutions(instance)) {
      if (e.isRunning()) {
        log.warn(
            "Inbound file job {} of file {} was left {} by a process that ended; marking it failed"
                + " to resume it",
            e.getId(),
            fileId,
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
      throw new IllegalStateException("inbound file job lock failed", e);
    }
  }

  public Optional<JobRun> last(UUID fileId) {
    return Optional.ofNullable(repository.getLastJobExecution(JOB_NAME, parameters(fileId)))
        .map(ReconciliationJobService::view);
  }

  private static JobParameters parameters(UUID fileId) {
    return new JobParametersBuilder()
        .addString(ReconciliationJobConfiguration.FILE, fileId.toString())
        .toJobParameters();
  }

  private static JobRun view(JobExecution e) {
    Optional<String> failure =
        e.getAllFailureExceptions().stream()
            .map(t -> {
              Throwable root = t;
              while (root.getCause() != null && root.getCause() != root) {
                root = root.getCause();
              }
              return root.getMessage() == null
                  ? root.getClass().getSimpleName()
                  : root.getMessage();
            })
            .findFirst();
    return new JobRun(e.getId(), e.getStatus().name(), failure);
  }
}
