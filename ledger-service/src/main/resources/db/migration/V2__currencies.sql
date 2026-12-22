CREATE TABLE ledger.currencies (
    code                char(3)  PRIMARY KEY,
    minor_unit_exponent smallint NOT NULL,
    name                text     NOT NULL,
    CONSTRAINT currencies_code_format CHECK (code ~ '^[A-Z]{3}$'),
    CONSTRAINT currencies_exponent_range CHECK (minor_unit_exponent BETWEEN 0 AND 4)
);

COMMENT ON TABLE ledger.currencies IS 'Supported ISO 4217 currencies and their minor-unit exponents.';

INSERT INTO ledger.currencies (code, minor_unit_exponent, name) VALUES
    ('AUD', 2, 'Australian Dollar'),
    ('CAD', 2, 'Canadian Dollar'),
    ('CHF', 2, 'Swiss Franc'),
    ('EUR', 2, 'Euro'),
    ('GBP', 2, 'Pound Sterling'),
    ('INR', 2, 'Indian Rupee'),
    ('JPY', 0, 'Yen'),
    ('KWD', 3, 'Kuwaiti Dinar'),
    ('SGD', 2, 'Singapore Dollar'),
    ('USD', 2, 'US Dollar');

REVOKE ALL ON ledger.currencies FROM ledgerline_app;
GRANT SELECT ON ledger.currencies TO ledgerline_app;
