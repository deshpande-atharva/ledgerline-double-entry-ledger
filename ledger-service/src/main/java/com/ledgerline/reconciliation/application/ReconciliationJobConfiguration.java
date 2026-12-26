package com.ledgerline.reconciliation.application;

import java.util.UUID;
import org.springframework.batch.core.job.Job;
import org.springframework.batch.core.job.JobExecution;
import org.springframework.batch.core.job.builder.JobBuilder;
import org.springframework.batch.core.job.parameters.DefaultJobParametersValidator;
import org.springframework.batch.core.listener.JobExecutionListener;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.batch.core.scope.context.ChunkContext;
import org.springframework.batch.core.step.Step;
import org.springframework.batch.core.step.StepContribution;
import org.springframework.batch.core.step.builder.StepBuilder;
import org.springframework.batch.infrastructure.repeat.RepeatStatus;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.transaction.PlatformTransactionManager;

/**
 * The inbound file job: {@code parseFileStep} validates the file whole and stages its lines (or
 * rejects it), and {@code reconcileFileStep} reconciles a parsed file. The file id is the only
 * identifying parameter, so each file has one job instance: a completed instance is not run again
 * and a failed one restarts at the step that failed. Each step is idempotent on its own (it acts
 * only on a file in the status it expects), and the sha256 and match uniqueness constraints, not
 * the job repository, guarantee that nothing is ingested or recorded twice.
 */
@Configuration(proxyBeanMethods = false)
@EnableConfigurationProperties(ReconciliationProperties.class)
class ReconciliationJobConfiguration {

  static final String JOB = "inboundFileJob";
  static final String PARSE_STEP = "parseFileStep";
  static final String RECONCILE_STEP = "reconcileFileStep";
  static final String FILE = "file";

  @Bean
  Job inboundFileJob(
      JobRepository repository,
      Step parseFileStep,
      Step reconcileFileStep,
      ReconciliationMetrics metrics) {
    return new JobBuilder(JOB, repository)
        .validator(new DefaultJobParametersValidator(new String[] {FILE}, new String[0]))
        .listener(
            new JobExecutionListener() {
              @Override
              public void afterJob(JobExecution execution) {
                metrics.jobFinished(execution.getStatus().name());
              }
            })
        .start(parseFileStep)
        .next(reconcileFileStep)
        .build();
  }

  @Bean
  Step parseFileStep(
      JobRepository repository,
      PlatformTransactionManager transactionManager,
      FileParsingService parsing) {
    return new StepBuilder(PARSE_STEP, repository)
        .tasklet(
            (StepContribution contribution, ChunkContext context) -> {
              parsing.parse(fileId(context));
              return RepeatStatus.FINISHED;
            },
            transactionManager)
        .build();
  }

  @Bean
  Step reconcileFileStep(
      JobRepository repository,
      PlatformTransactionManager transactionManager,
      ReconciliationService reconciliation) {
    return new StepBuilder(RECONCILE_STEP, repository)
        .tasklet(
            (StepContribution contribution, ChunkContext context) -> {
              reconciliation.reconcile(fileId(context));
              return RepeatStatus.FINISHED;
            },
            transactionManager)
        .build();
  }

  private static UUID fileId(ChunkContext context) {
    return UUID.fromString(
        context.getStepContext().getStepExecution().getJobParameters().getString(FILE));
  }
}
