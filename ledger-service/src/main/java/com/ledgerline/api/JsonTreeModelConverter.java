package com.ledgerline.api;

import io.swagger.v3.core.converter.AnnotatedType;
import io.swagger.v3.core.converter.ModelConverter;
import io.swagger.v3.core.converter.ModelConverterContext;
import io.swagger.v3.core.util.Json;
import io.swagger.v3.oas.models.media.JsonSchema;
import io.swagger.v3.oas.models.media.Schema;
import java.lang.reflect.Type;
import java.util.Iterator;
import java.util.Set;
import tools.jackson.databind.JsonNode;

/**
 * Documents Jackson 3 tree types as free-form JSON objects. Without it, the schema generator
 * introspects them as beans and fails, or describes them as strings.
 */
class JsonTreeModelConverter implements ModelConverter {

  @Override
  public Schema<?> resolve(
      AnnotatedType type, ModelConverterContext context, Iterator<ModelConverter> chain) {
    if (isJsonTree(type.getType())) {
      return new JsonSchema().types(Set.of("object"));
    }
    return chain.hasNext() ? chain.next().resolve(type, context, chain) : null;
  }

  private static boolean isJsonTree(Type type) {
    return type != null
        && JsonNode.class.isAssignableFrom(Json.mapper().constructType(type).getRawClass());
  }
}
