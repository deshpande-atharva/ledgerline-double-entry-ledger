-- A named check for the capture limit, so that a capture beyond the authorized amount is reported
-- as that rule. CHECK constraints are evaluated in name order, so it fires before
-- holds_state_consistent, which also covers it.
ALTER TABLE ledger.holds
    ADD CONSTRAINT holds_captured_within_authorized CHECK (
        captured_amount_minor IS NULL OR captured_amount_minor <= authorized_amount_minor);
