package com.ledgerline.outbox;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.events.v1.FxConversionExecuted;
import com.ledgerline.events.v1.PaymentStatusChanged;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.util.stream.Stream;
import org.apache.avro.Schema;
import org.apache.avro.io.BinaryEncoder;
import org.apache.avro.io.DecoderFactory;
import org.apache.avro.io.EncoderFactory;
import org.apache.avro.specific.SpecificDatumReader;
import org.apache.avro.specific.SpecificDatumWriter;
import org.apache.avro.specific.SpecificRecord;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.MethodSource;
import tools.jackson.databind.ObjectMapper;
import tools.jackson.databind.json.JsonMapper;

class EventRoundTripTest {

  private static final ObjectMapper JSON = JsonMapper.builder().build();

  static Stream<SpecificRecord> events() {
    return SampleEvents.all().stream();
  }

  @ParameterizedTest
  @MethodSource("events")
  void everyEventSurvivesTheOutboxJsonAndTheKafkaBinaryEncoding(SpecificRecord event)
      throws IOException {
    String stored =
        JSON.writeValueAsString(AvroJsonTest.jsonbOrder(JSON.readTree(AvroJson.encode(event))));
    SpecificRecord fromOutbox = AvroJson.decode(stored, event.getClass());
    assertThat(fromOutbox).isEqualTo(event);
    assertThat(binaryRoundTrip(fromOutbox)).isEqualTo(event);
  }

  @Test
  void everyPublishedTypeHasASampleAndAnEnvelopeOfItsOwnType() {
    assertThat(SampleEvents.all().stream().map(Object::getClass).toList())
        .containsExactlyInAnyOrderElementsOf(EventTypes.ALL);
    for (SpecificRecord event : SampleEvents.all()) {
      Schema.Field envelope = event.getSchema().getField("envelope");
      assertThat(envelope).isNotNull();
      assertThat(event.getSchema().getField("envelope").pos()).isZero();
    }
  }

  @Test
  void moneyIsAnExactLongWithACurrencyAndDecimalsAreStringsInTheSchemas() {
    for (Class<? extends SpecificRecord> type : EventTypes.ALL) {
      Schema schema = org.apache.avro.specific.SpecificData.get().getSchema(type);
      assertThat(schema.toString())
          .doesNotContain("\"float\"")
          .doesNotContain("\"double\"")
          .doesNotContain("\"bytes\"");
    }
    PaymentStatusChanged payment = SampleEvents.payment();
    assertThat(binaryRoundTrip(payment).getAmountMinor()).isEqualTo(Long.MAX_VALUE);
    FxConversionExecuted fx = binaryRoundTrip(SampleEvents.fxConversion());
    assertThat(fx.getRate()).isEqualTo("149.500000000001");
    assertThat(fx.getUnroundedTargetMinor()).isEqualTo("1.49500000000001");
    assertThat(fx.getResidualMinor()).isEqualTo("0.49500000000001");
  }

  @SuppressWarnings("unchecked")
  private static <T extends SpecificRecord> T binaryRoundTrip(T event) {
    try {
      ByteArrayOutputStream out = new ByteArrayOutputStream();
      BinaryEncoder encoder = EncoderFactory.get().binaryEncoder(out, null);
      new SpecificDatumWriter<T>(event.getSchema()).write(event, encoder);
      encoder.flush();
      SpecificDatumReader<T> reader = new SpecificDatumReader<>((Class<T>) event.getClass());
      return reader.read(null, DecoderFactory.get().binaryDecoder(out.toByteArray(), null));
    } catch (IOException e) {
      throw new AssertionError(e);
    }
  }
}
