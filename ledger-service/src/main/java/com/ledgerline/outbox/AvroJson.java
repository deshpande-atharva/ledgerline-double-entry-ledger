package com.ledgerline.outbox;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import org.apache.avro.io.DecoderFactory;
import org.apache.avro.io.EncoderFactory;
import org.apache.avro.io.JsonDecoder;
import org.apache.avro.io.JsonEncoder;
import org.apache.avro.specific.SpecificDatumReader;
import org.apache.avro.specific.SpecificDatumWriter;
import org.apache.avro.specific.SpecificRecord;

/** Converts events to and from the Avro JSON encoding stored in the outbox. */
public final class AvroJson {

  private AvroJson() {}

  public static <T extends SpecificRecord> String encode(T event) {
    @SuppressWarnings("unchecked")
    Class<T> type = (Class<T>) event.getClass();
    ByteArrayOutputStream out = new ByteArrayOutputStream();
    try {
      JsonEncoder encoder = EncoderFactory.get().jsonEncoder(event.getSchema(), out);
      new SpecificDatumWriter<>(type).write(event, encoder);
      encoder.flush();
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
    return out.toString(StandardCharsets.UTF_8);
  }

  public static <T extends SpecificRecord> T decode(String json, Class<T> type) {
    try {
      SpecificDatumReader<T> reader = new SpecificDatumReader<>(type);
      JsonDecoder decoder = DecoderFactory.get().jsonDecoder(reader.getSchema(), json);
      return reader.read(null, decoder);
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
  }
}
