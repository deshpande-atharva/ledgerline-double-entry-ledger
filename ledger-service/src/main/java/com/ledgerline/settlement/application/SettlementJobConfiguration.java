package com.ledgerline.settlement.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.settlement.domain.SettleableItem;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementItem;
import com.ledgerline.settlement.persistence.SettlementBatchRepository;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.time.LocalDate;
import java.time.format.DateTimeParseException;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.batch.core.configuration.annotation.StepScope;
import org.springframework.batch.core.job.Job;
import org.springframework.batch.core.job.JobExecution;
import org.springframework.batch.core.job.builder.JobBuilder;
import org.springframework.batch.core.job.parameters.DefaultJobParametersValidator;
import org.springframework.batch.core.listener.JobExecutionListener;
import org.springframework.batch.core.repository.JobRepository;
import org.springframework.batch.core.step.Step;
import org.springframework.batch.core.step.builder.StepBuilder;
import org.springframework.batch.infrastructure.item.ExecutionContext;
import org.springframework.batch.infrastructure.item.ItemProcessor;
import org.springframework.batch.infrastructure.item.ItemStreamReader;
import org.springframework.batch.infrastructure.item.ItemWriter;
import org.springframework.batch.infrastructure.repeat.RepeatStatus;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.transaction.PlatformTransactionManager;

/**
 * The settlement job. {@code assignItemsStep} reads the processor's captures and refunds that
 * settle on or before the job's settlement date and are in no batch yet, prices each with the fee
 * schedule and inserts them into the date's batch, one chunk per transaction. {@code
 * closeBatchStep} closes and posts the batch in one transaction.
 *
 * <p>The identifying parameters (integration, ledger, currency, settlement date) make one job
 * instance per batch: a completed instance is not run again, and a failed one resumes at the step
 * that failed. Correctness never rests on that bookkeeping alone: an item can enter only one batch
 * (unique source transaction), the reader skips items already assigned, and a closed batch is never
 * closed or posted again.
 */
@Configuration(proxyBeanMethods = false)
@EnableConfigurationProperties(SettlementSettings.class)
class SettlementJobConfiguration {

  static final String JOB_NAME = "settlementAssignmentJob";
  static final String ASSIGN_STEP = "assignItemsStep";
  static final String CLOSE_STEP = "closeBatchStep";

  static final String INTEGRATION = "integration";
  static final String LEDGER = "ledger";
  static final String CURRENCY = "currency";
  static final String SETTLEMENT_DATE = "settlementDate";
  static final String PRINCIPAL = "principal";

  @Bean
  Job settlementAssignmentJob(
      JobRepository repository,
      Step assignItemsStep,
      Step closeBatchStep,
      SettlementMetrics metrics) {
    return new JobBuilder(JOB_NAME, repository)
        .validator(
            new DefaultJobParametersValidator(
                new String[] {INTEGRATION, LEDGER, CURRENCY, SETTLEMENT_DATE},
                new String[] {PRINCIPAL}))
        .listener(
            new JobExecutionListener() {
              @Override
              public void afterJob(JobExecution execution) {
                metrics.jobFinished(execution.getStatus().name());
              }
            })
        .start(assignItemsStep)
        .next(closeBatchStep)
        .build();
  }

  @Bean
  Step assignItemsStep(
      JobRepository repository,
      PlatformTransactionManager transactionManager,
      SettleableItemReader settleableItemReader,
      ItemProcessor<SettleableItem, SettlementItem> settlementItemPricer,
      ItemWriter<SettlementItem> settlementItemWriter,
      SettlementSettings settings) {
    return new StepBuilder(ASSIGN_STEP, repository)
        .<SettleableItem, SettlementItem>chunk(settings.chunkSize())
        .transactionManager(transactionManager)
        .reader(settleableItemReader)
        .processor(settlementItemPricer)
        .writer(settlementItemWriter)
        .build();
  }

  @Bean
  Step closeBatchStep(
      JobRepository repository,
      PlatformTransactionManager transactionManager,
      SettlementCloseTasklet settlementCloseTasklet) {
    return new StepBuilder(CLOSE_STEP, repository)
        .tasklet(settlementCloseTasklet, transactionManager)
        .build();
  }

  @Bean
  @StepScope
  SettlementRunParameters settlementRunParameters(
      SettlementRunResolver resolver,
      @Value("#{jobParameters['" + INTEGRATION + "']}") String integration,
      @Value("#{jobParameters['" + LEDGER + "']}") String ledger,
      @Value("#{jobParameters['" + CURRENCY + "']}") String currency,
      @Value("#{jobParameters['" + SETTLEMENT_DATE + "']}") LocalDate settlementDate,
      @Value("#{jobParameters['" + PRINCIPAL + "']}") String principal) {
    try {
      return new SettlementRunParameters(
          resolver.resolve(
              integration,
              LedgerId.of(UUID.fromString(ledger)),
              CurrencyCode.of(currency),
              settlementDate,
              principal == null
                  ? SettlementJobService.SYSTEM_PRINCIPAL
                  : PrincipalId.of(UUID.fromString(principal))));
    } catch (IllegalArgumentException | DateTimeParseException e) {
      throw new IllegalStateException("settlement job parameters are invalid", e);
    }
  }

  @Bean
  @StepScope
  SettleableItemReader settleableItemReader(
      SettlementRunParameters parameters,
      SettlementBatchRepository batches,
      SettlementSettings settings) {
    return new SettleableItemReader(batches, parameters.run(), settings.chunkSize());
  }

  @Bean
  @StepScope
  ItemProcessor<SettleableItem, SettlementItem> settlementItemPricer(
      SettlementRunParameters parameters) {
    SettlementRun run = parameters.run();
    return item -> {
      LocalDate settles =
          SettlementDates.settlementDate(item.recordedAt(), run.terms(), run.calendar());
      if (settles.isAfter(run.settlementDate())) {
        return null;
      }
      long fee = run.feeSchedule().feeFor(item.kind(), item.grossMinor());
      return SettlementItem.assign(item, fee, settles.isBefore(run.settlementDate()));
    };
  }

  @Bean
  @StepScope
  ItemWriter<SettlementItem> settlementItemWriter(
      SettlementRunParameters parameters, SettlementBatchService service) {
    SettlementRun run = parameters.run();
    return chunk -> service.assign(run, List.copyOf(chunk.getItems()));
  }

  @Bean
  @StepScope
  SettlementCloseTasklet settlementCloseTasklet(
      SettlementRunParameters parameters, SettlementBatchService service) {
    return new SettlementCloseTasklet(service, parameters.run());
  }

  /** The resolved run of the current step; a class rather than a record so it can be scoped. */
  static class SettlementRunParameters {

    private final SettlementRun run;

    SettlementRunParameters(SettlementRun run) {
      this.run = run;
    }

    SettlementRun run() {
      return run;
    }
  }

  /** Closes the run's batch; one transaction, managed by the step. */
  static class SettlementCloseTasklet
      implements org.springframework.batch.core.step.tasklet.Tasklet {

    private final SettlementBatchService service;
    private final SettlementRun run;

    SettlementCloseTasklet(SettlementBatchService service, SettlementRun run) {
      this.service = service;
      this.run = run;
    }

    @Override
    public RepeatStatus execute(
        org.springframework.batch.core.step.StepContribution contribution,
        org.springframework.batch.core.scope.context.ChunkContext chunkContext) {
      service.close(run);
      return RepeatStatus.FINISHED;
    }
  }

  /**
   * Reads settleable items in pages by keyset on (recorded, transaction), remembering the last key
   * in the step's execution context so a restart continues after it. Items assigned in the meantime
   * are excluded by the query itself.
   */
  static class SettleableItemReader implements ItemStreamReader<SettleableItem> {

    private static final String LAST_AT = "settleable.lastRecordedAt";
    private static final String LAST_TRANSACTION = "settleable.lastTransactionId";

    private final SettlementBatchRepository batches;
    private final SettlementRun run;
    private final Instant before;
    private final int pageSize;
    private final Deque<SettleableItem> buffer = new ArrayDeque<>();
    private Instant lastAt;
    private UUID lastTransaction;
    private boolean exhausted;

    SettleableItemReader(SettlementBatchRepository batches, SettlementRun run, int pageSize) {
      this.batches = batches;
      this.run = run;
      this.before = run.settledBefore();
      this.pageSize = pageSize;
    }

    @Override
    public void open(ExecutionContext context) {
      if (context.containsKey(LAST_AT) && context.containsKey(LAST_TRANSACTION)) {
        lastAt = Instant.parse(context.getString(LAST_AT));
        lastTransaction = UUID.fromString(context.getString(LAST_TRANSACTION));
      }
    }

    @Override
    public SettleableItem read() {
      if (buffer.isEmpty() && !exhausted) {
        List<SettleableItem> page =
            batches.settleable(
                run.processorId(),
                before,
                Optional.ofNullable(lastAt),
                Optional.ofNullable(lastTransaction),
                pageSize);
        buffer.addAll(page);
        exhausted = page.size() < pageSize;
      }
      SettleableItem next = buffer.poll();
      if (next != null) {
        lastAt = next.recordedAt();
        lastTransaction = next.sourceTransactionId();
      }
      return next;
    }

    @Override
    public void update(ExecutionContext context) {
      if (lastAt != null) {
        context.putString(LAST_AT, lastAt.toString());
        context.putString(LAST_TRANSACTION, lastTransaction.toString());
      }
    }
  }
}
