package com.ledgerline.api;

import com.ledgerline.ledger.domain.NormalBalance;
import io.swagger.v3.oas.annotations.media.Schema;
import java.util.List;
import java.util.UUID;

record FxPositionListResponse(List<Position> positions) {

  record Position(
      String currency,
      UUID accountId,
      String accountCode,
      NormalBalance normalBalance,
      @Schema(
              description =
                  "Posted balance of the FX position account, positive on its normal side")
          MoneyJson posted) {}
}
