package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.util.List;

record EntryPageResponse(
    List<EntryResponse> items,
    @Schema(
            nullable = true,
            description = "Opaque cursor for the next page; absent on the last page")
        String nextCursor) {}
