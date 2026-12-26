package com.ledgerline.payouts.application;

import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutFileFormat;
import com.ledgerline.payouts.domain.PayoutSettings;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import java.time.LocalDate;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.UUID;
import org.springframework.batch.core.configuration.annotation.StepScope;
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
import org.springframework.batch.core.step.tasklet.Tasklet;
import org.springframework.batch.infrastructure.item.ExecutionContext;
import org.springframework.batch.infrastructure.item.ItemStreamReader;
import org.springframework.batch.infrastructure.item.ItemWriter;
import org.springframework.batch.infrastructure.repeat.RepeatStatus;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.context.properties.EnableConfigurationProperties;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.transaction.PlatformTransactionManager;

/**
 * The payout jobs.
 *
 * <p>{@code payoutAssemblyJob} reads the merchants with payout settings in a ledger and currency
 * and assembles each one's payout for the payout date in a transaction of its own. Its identifying
 * parameters (ledger, currency, payout date) make one instance per date: a completed instance is
 * not run again and a failed one resumes after the last merchant it committed. No payout is ever
 * made twice even without that bookkeeping: assembly re-checks under the merchant's lock, and the
 * partial unique indexes on payouts and on active payout items reject a duplicate.
 *
 * <p>{@code payoutFileJob} records a payout file with every CREATED payout of the date and submits
 * them in one transaction ({@code recordFileStep}), then writes the file out ({@code
 * writeFileStep}), rendering it again from the database and checking its SHA-256. The file sequence
 * is an identifying parameter, so each file of a date is its own instance.
 */
@Configuration(proxyBeanMethods = false)
@EnableConfigurationProperties(PayoutProperties.class)
class PayoutJobConfiguration {

  static final String ASSEMBLY_JOB = "payoutAssemblyJob";
  static final String FILE_JOB = "payoutFileJob";
  static final String ASSEMBLE_STEP = "assemblePayoutsStep";
  static final String RECORD_FILE_STEP = "recordFileStep";
  static final String WRITE_FILE_STEP = "writeFileStep";

  static final String LEDGER = "ledger";
  static final String CURRENCY = "currency";
  static final String PAYOUT_DATE = "payoutDate";
  static final String FILE_SEQUENCE = "fileSequence";
  static final String PRINCIPAL = "principal";

  @Bean
  Job payoutAssemblyJob(JobRepository repository, Step assemblePayoutsStep, PayoutMetrics metrics) {
    return new JobBuilder(ASSEMBLY_JOB, repository)
        .validator(
            new DefaultJobParametersValidator(
                new String[] {LEDGER, CURRENCY, PAYOUT_DATE}, new String[] {PRINCIPAL}))
        .listener(listener(ASSEMBLY_JOB, metrics))
        .start(assemblePayoutsStep)
        .build();
  }

  @Bean
  Job payoutFileJob(
      JobRepository repository, Step recordFileStep, Step writeFileStep, PayoutMetrics metrics) {
    return new JobBuilder(FILE_JOB, repository)
        .validator(
            new DefaultJobParametersValidator(
                new String[] {LEDGER, CURRENCY, PAYOUT_DATE, FILE_SEQUENCE},
                new String[] {PRINCIPAL}))
        .listener(listener(FILE_JOB, metrics))
        .start(recordFileStep)
        .next(writeFileStep)
        .build();
  }

  private static JobExecutionListener listener(String job, PayoutMetrics metrics) {
    return new JobExecutionListener() {
      @Override
      public void afterJob(JobExecution execution) {
        metrics.jobFinished(job, execution.getStatus().name());
      }
    };
  }

  @Bean
  Step assemblePayoutsStep(
      JobRepository repository,
      PlatformTransactionManager transactionManager,
      MerchantReader payoutMerchantReader,
      ItemWriter<UUID> payoutAssembler) {
    return new StepBuilder(ASSEMBLE_STEP, repository)
        .<UUID, UUID>chunk(1)
        .transactionManager(transactionManager)
        .reader(payoutMerchantReader)
        .writer(payoutAssembler)
        .build();
  }

  @Bean
  Step recordFileStep(
      JobRepository repository,
      PlatformTransactionManager transactionManager,
      Tasklet payoutFileRecorder) {
    return new StepBuilder(RECORD_FILE_STEP, repository)
        .tasklet(payoutFileRecorder, transactionManager)
        .build();
  }

  @Bean
  Step writeFileStep(
      JobRepository repository,
      PlatformTransactionManager transactionManager,
      Tasklet payoutFileWriter) {
    return new StepBuilder(WRITE_FILE_STEP, repository)
        .tasklet(payoutFileWriter, transactionManager)
        .build();
  }

  @Bean
  @StepScope
  PayoutRunParameters payoutRunParameters(
      LedgerQueryService ledger,
      @Value("#{jobParameters['" + LEDGER + "']}") String ledgerId,
      @Value("#{jobParameters['" + CURRENCY + "']}") String currency,
      @Value("#{jobParameters['" + PAYOUT_DATE + "']}") LocalDate payoutDate,
      @Value("#{jobParameters['" + FILE_SEQUENCE + "']}") Long fileSequence,
      @Value("#{jobParameters['" + PRINCIPAL + "']}") String principal) {
    CurrencyUnit unit =
        ledger
            .currency(CurrencyCode.of(currency))
            .orElseThrow(() ->
                new PayoutException(
                    PayoutErrorCode.INVALID_PAYOUT_JOB, "unknown currency " + currency));
    return new PayoutRunParameters(
        new PayoutRun(
            LedgerId.of(UUID.fromString(ledgerId)),
            unit,
            payoutDate,
            principal == null
                ? PayoutJobService.SYSTEM_PRINCIPAL
                : PrincipalId.of(UUID.fromString(principal))),
        fileSequence == null ? 0 : fileSequence.intValue());
  }

  @Bean
  @StepScope
  MerchantReader payoutMerchantReader(
      PayoutRunParameters parameters, PayoutSettingsRepository settings) {
    return new MerchantReader(settings, parameters.run());
  }

  @Bean
  @StepScope
  ItemWriter<UUID> payoutAssembler(PayoutRunParameters parameters, PayoutAssemblyService assembly) {
    PayoutRun run = parameters.run();
    return chunk -> {
      for (UUID merchantId : chunk.getItems()) {
        assembly.assemble(run, merchantId);
      }
    };
  }

  @Bean
  @StepScope
  Tasklet payoutFileRecorder(PayoutRunParameters parameters, PayoutFileService files) {
    return (StepContribution contribution, ChunkContext context) -> {
      files.record(parameters.run(), parameters.fileSequence());
      return RepeatStatus.FINISHED;
    };
  }

  @Bean
  @StepScope
  Tasklet payoutFileWriter(PayoutRunParameters parameters, PayoutFileService files) {
    return (StepContribution contribution, ChunkContext context) -> {
      PayoutRun run = parameters.run();
      UUID fileId =
          PayoutFileFormat.fileId(
              run.ledgerId().value(),
              run.currency().code().value(),
              run.payoutDate(),
              parameters.fileSequence());
      files.write(files.file(fileId), run.currency());
      return RepeatStatus.FINISHED;
    };
  }

  /** The resolved run of the current step; a class rather than a record so it can be scoped. */
  static class PayoutRunParameters {

    private final PayoutRun run;
    private final int fileSequence;

    PayoutRunParameters(PayoutRun run, int fileSequence) {
      this.run = run;
      this.fileSequence = fileSequence;
    }

    PayoutRun run() {
      return run;
    }

    int fileSequence() {
      return fileSequence;
    }
  }

  /**
   * Reads the merchants with payout settings in the run's ledger and currency in merchant id order
   * (the database's), remembering the last one in the step's execution context so a restart
   * continues after it.
   */
  static class MerchantReader implements ItemStreamReader<UUID> {

    private static final String LAST_MERCHANT = "payouts.lastMerchantId";

    private final PayoutSettingsRepository settings;
    private final PayoutRun run;
    private final Deque<UUID> buffer = new ArrayDeque<>();
    private UUID last;
    private boolean loaded;

    MerchantReader(PayoutSettingsRepository settings, PayoutRun run) {
      this.settings = settings;
      this.run = run;
    }

    @Override
    public void open(ExecutionContext context) {
      if (context.containsKey(LAST_MERCHANT)) {
        last = UUID.fromString(context.getString(LAST_MERCHANT));
      }
    }

    @Override
    public UUID read() {
      if (!loaded) {
        loaded = true;
        boolean past = last == null;
        for (PayoutSettings s : settings.ofLedger(run.ledgerId().value(), run.currency().code())) {
          if (past) {
            buffer.add(s.merchantId());
          } else if (s.merchantId().equals(last)) {
            past = true;
          }
        }
      }
      UUID next = buffer.poll();
      if (next != null) {
        last = next;
      }
      return next;
    }

    @Override
    public void update(ExecutionContext context) {
      if (last != null) {
        context.putString(LAST_MERCHANT, last.toString());
      }
    }
  }
}
