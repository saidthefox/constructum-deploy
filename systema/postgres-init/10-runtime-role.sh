#!/bin/sh
set -eu

: "${POSTGRES_USER:?POSTGRES_USER is required}"
: "${POSTGRES_DB:?POSTGRES_DB is required}"
: "${SYSTEMA_DB_MIGRATOR_PASSWORD:?SYSTEMA_DB_MIGRATOR_PASSWORD is required}"
: "${SYSTEMA_DB_RUNTIME_PASSWORD:?SYSTEMA_DB_RUNTIME_PASSWORD is required}"
: "${SYSTEMA_DB_BACKUP_PASSWORD:?SYSTEMA_DB_BACKUP_PASSWORD is required}"
: "${SYSTEMA_DB_DIAGNOSTICS_PASSWORD:?SYSTEMA_DB_DIAGNOSTICS_PASSWORD is required}"

if [ "$POSTGRES_USER" != "systema_admin" ]; then
  echo >&2 "refusing Systema role bootstrap: POSTGRES_USER must be systema_admin"
  exit 1
fi

# Read the password from the environment inside psql. Passing it with --set
# would expose it in the process argv during first boot.
psql --set=ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<'SQL'
\getenv database_name POSTGRES_DB
\getenv migrator_password SYSTEMA_DB_MIGRATOR_PASSWORD
\getenv runtime_password SYSTEMA_DB_RUNTIME_PASSWORD
\getenv backup_password SYSTEMA_DB_BACKUP_PASSWORD
\getenv diagnostics_password SYSTEMA_DB_DIAGNOSTICS_PASSWORD

SELECT current_database() = :'database_name' AS connected_to_expected_database \gset
\if :connected_to_expected_database
\else
  \echo 'role bootstrap is connected to the wrong database'
  \quit 1
\endif

BEGIN;

SELECT 'CREATE ROLE systema_migrator LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'systema_migrator')
\gexec

ALTER ROLE systema_migrator WITH
  LOGIN
  PASSWORD :'migrator_password'
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOINHERIT
  NOREPLICATION
  NOBYPASSRLS;

SELECT 'CREATE ROLE systema LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'systema')
\gexec

ALTER ROLE systema WITH
  LOGIN
  PASSWORD :'runtime_password'
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOINHERIT
  NOREPLICATION
  NOBYPASSRLS;

SELECT 'CREATE ROLE systema_backup LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'systema_backup')
\gexec

ALTER ROLE systema_backup WITH
  LOGIN
  PASSWORD :'backup_password'
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOINHERIT
  NOREPLICATION
  NOBYPASSRLS;
ALTER ROLE systema_backup SET default_transaction_read_only = on;

SELECT 'CREATE ROLE systema_diagnostics LOGIN'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'systema_diagnostics')
\gexec

ALTER ROLE systema_diagnostics WITH
  LOGIN
  PASSWORD :'diagnostics_password'
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOINHERIT
  NOREPLICATION
  NOBYPASSRLS
  CONNECTION LIMIT 1;
ALTER ROLE systema_diagnostics SET default_transaction_read_only = on;

DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_auth_members membership
    JOIN pg_catalog.pg_roles member ON member.oid = membership.member
    WHERE member.rolname = 'systema_diagnostics'
  ) THEN
    RAISE EXCEPTION 'systema_diagnostics must have no granted role memberships';
  END IF;
END
$$;

ALTER DATABASE :"database_name" OWNER TO systema_migrator;
ALTER SCHEMA public OWNER TO systema_migrator;
REVOKE ALL ON DATABASE :"database_name" FROM PUBLIC;
REVOKE ALL ON DATABASE :"database_name" FROM systema_diagnostics;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"database_name" TO systema_migrator;
GRANT CONNECT ON DATABASE :"database_name" TO systema;
GRANT USAGE ON SCHEMA public TO systema;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO systema;
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO systema;
GRANT CONNECT ON DATABASE :"database_name" TO systema_backup;
GRANT USAGE ON SCHEMA public TO systema_backup;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO systema_backup;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO systema_backup;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE :"database_name" TO systema_diagnostics;
GRANT USAGE ON SCHEMA public TO systema_diagnostics;

ALTER DEFAULT PRIVILEGES FOR ROLE systema_migrator IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO systema;
ALTER DEFAULT PRIVILEGES FOR ROLE systema_migrator IN SCHEMA public
  GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO systema;
ALTER DEFAULT PRIVILEGES FOR ROLE systema_migrator IN SCHEMA public
  GRANT SELECT ON TABLES TO systema_backup;
ALTER DEFAULT PRIVILEGES FOR ROLE systema_migrator IN SCHEMA public
  GRANT SELECT ON SEQUENCES TO systema_backup;
ALTER DEFAULT PRIVILEGES FOR ROLE systema_migrator IN SCHEMA public
  REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

DO $$
BEGIN
  IF pg_catalog.has_database_privilege('systema_diagnostics', current_database(), 'CREATE') OR
     pg_catalog.has_database_privilege('systema_diagnostics', current_database(), 'TEMPORARY') OR
     pg_catalog.has_schema_privilege('systema_diagnostics', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'systema_diagnostics retains database/schema creation authority';
  END IF;
END
$$;

COMMIT;

SQL
