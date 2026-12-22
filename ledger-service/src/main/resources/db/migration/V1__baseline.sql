CREATE TABLE ledger.schema_info (
    id               smallint    PRIMARY KEY CHECK (id = 1),
    baseline_version text        NOT NULL,
    created_at       timestamptz NOT NULL DEFAULT now()
);

COMMENT ON TABLE ledger.schema_info IS 'Single-row marker recording the schema baseline.';

INSERT INTO ledger.schema_info (id, baseline_version) VALUES (1, '1');
