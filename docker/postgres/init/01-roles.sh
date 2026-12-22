#!/usr/bin/env bash
# Creates the ledgerline database, its owner role (runs migrations) and the
# least-privilege runtime role. Runs once, on first initialisation of the data directory.
set -euo pipefail

: "${LEDGERLINE_OWNER_PASSWORD:?LEDGERLINE_OWNER_PASSWORD must be set}"
: "${LEDGERLINE_APP_PASSWORD:?LEDGERLINE_APP_PASSWORD must be set}"

psql -v ON_ERROR_STOP=1 \
  --username "$POSTGRES_USER" \
  --dbname "$POSTGRES_DB" \
  -v owner_pw="$LEDGERLINE_OWNER_PASSWORD" \
  -v app_pw="$LEDGERLINE_APP_PASSWORD" <<'SQL'
CREATE ROLE ledgerline_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'owner_pw';
CREATE ROLE ledgerline_app   LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'app_pw';

CREATE DATABASE ledgerline OWNER ledgerline_owner;
REVOKE ALL ON DATABASE ledgerline FROM PUBLIC;
GRANT CONNECT ON DATABASE ledgerline TO ledgerline_app;

\connect ledgerline

REVOKE ALL ON SCHEMA public FROM PUBLIC;

CREATE SCHEMA ledger AUTHORIZATION ledgerline_owner;
REVOKE ALL ON SCHEMA ledger FROM PUBLIC;
GRANT USAGE ON SCHEMA ledger TO ledgerline_app;

-- Tables created by the owner (i.e. by migrations) are readable and appendable by the
-- runtime role. UPDATE/DELETE are granted per table in migrations, only where justified.
ALTER DEFAULT PRIVILEGES FOR ROLE ledgerline_owner IN SCHEMA ledger
  GRANT SELECT, INSERT ON TABLES TO ledgerline_app;
ALTER DEFAULT PRIVILEGES FOR ROLE ledgerline_owner IN SCHEMA ledger
  GRANT USAGE, SELECT ON SEQUENCES TO ledgerline_app;

ALTER ROLE ledgerline_owner IN DATABASE ledgerline SET search_path = ledger;
ALTER ROLE ledgerline_app   IN DATABASE ledgerline SET search_path = ledger;
SQL
