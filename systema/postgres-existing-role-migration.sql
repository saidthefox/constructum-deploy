\set ON_ERROR_STOP on

-- Run only against a restored copy first, connected as the legacy `systema`
-- cluster superuser. Passwords are read from the process environment and never
-- passed in psql's argv. This script assumes the cluster is dedicated to Systema.
\getenv database_name POSTGRES_DB
\getenv admin_password SYSTEMA_DB_ADMIN_PASSWORD
\getenv migrator_password SYSTEMA_DB_MIGRATOR_PASSWORD
\getenv runtime_password SYSTEMA_DB_RUNTIME_PASSWORD
\getenv backup_password SYSTEMA_DB_BACKUP_PASSWORD
\getenv diagnostics_password SYSTEMA_DB_DIAGNOSTICS_PASSWORD

\if :{?database_name}
\else
  \echo 'POSTGRES_DB is required'
  \quit 1
\endif
\if :{?migrator_password}
\else
  \echo 'SYSTEMA_DB_MIGRATOR_PASSWORD is required'
  \quit 1
\endif
\if :{?admin_password}
\else
  \echo 'SYSTEMA_DB_ADMIN_PASSWORD is required'
  \quit 1
\endif
\if :{?runtime_password}
\else
  \echo 'SYSTEMA_DB_RUNTIME_PASSWORD is required'
  \quit 1
\endif
\if :{?backup_password}
\else
  \echo 'SYSTEMA_DB_BACKUP_PASSWORD is required'
  \quit 1
\endif
\if :{?diagnostics_password}
\else
  \echo 'SYSTEMA_DB_DIAGNOSTICS_PASSWORD is required'
  \quit 1
\endif

SELECT current_database() = :'database_name' AS connected_to_expected_database \gset
\if :connected_to_expected_database
\else
  \echo 'existing-role migration is connected to the wrong database'
  \quit 1
\endif

SELECT current_user = 'systema' AND role.oid = 10 AND role.rolsuper AND role.rolcanlogin
         AS connected_as_legacy_bootstrap
  FROM pg_catalog.pg_roles role
 WHERE role.rolname = 'systema'
\gset
\if :connected_as_legacy_bootstrap
\else
  \echo 'existing-role migration requires the legacy OID-10 systema bootstrap superuser'
  \quit 1
\endif

SELECT NOT EXISTS (
  SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'systema_legacy_bootstrap'
) AS legacy_name_available
\gset
\if :legacy_name_available
\else
  \echo 'systema_legacy_bootstrap already exists; refusing an ambiguous or repeated migration'
  \quit 1
\endif

BEGIN;

SELECT 'CREATE ROLE systema_admin LOGIN SUPERUSER'
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'systema_admin')
\gexec

ALTER ROLE systema_admin WITH
  LOGIN
  PASSWORD :'admin_password'
  SUPERUSER;

COMMIT;

-- The bootstrap role owns pinned catalog objects and cannot be the source of REASSIGN OWNED.
-- Reconnect as the new maintenance identity so the old bootstrap identity can instead be
-- quarantined and replaced by a fresh, unprivileged role with the public name `systema`.
\setenv PGPASSWORD :admin_password
\connect - systema_admin

SELECT current_database() = :'database_name' AND current_user = 'systema_admin'
         AS reconnected_as_admin
\gset
\if :reconnected_as_admin
\else
  \echo 'failed to reconnect to the expected database as systema_admin'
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
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_class object
    JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = object.relowner
    WHERE owner_role.rolname = 'systema_diagnostics'
  ) OR EXISTS (
    SELECT 1 FROM pg_catalog.pg_namespace namespace
    JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = namespace.nspowner
    WHERE owner_role.rolname = 'systema_diagnostics'
  ) OR EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc procedure
    JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = procedure.proowner
    WHERE owner_role.rolname = 'systema_diagnostics'
  ) THEN
    RAISE EXCEPTION 'systema_diagnostics must not own database objects';
  END IF;
END
$$;

-- The old role is PostgreSQL's pinned OID-10 bootstrap identity, so REASSIGN OWNED cannot target
-- it at all. Transfer the supported public-schema object kinds explicitly and fail on any
-- unexpected user schema or object rather than quietly leaving application authority behind.
SET LOCAL search_path = pg_catalog;
ALTER DATABASE :"database_name" OWNER TO systema_migrator;
ALTER SCHEMA public OWNER TO systema_migrator;

DO $migration$
DECLARE
  owned record;
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_stat_activity
     WHERE usename = 'systema' AND backend_type = 'client backend'
       AND pid <> pg_catalog.pg_backend_pid()
  ) THEN
    RAISE EXCEPTION 'legacy systema sessions are still active; stop every writer before migration';
  END IF;
  IF EXISTS (
    SELECT 1
      FROM pg_catalog.pg_namespace namespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = namespace.nspowner
     WHERE owner_role.rolname = 'systema'
       AND namespace.nspname <> 'public'
       AND namespace.nspname <> 'information_schema'
       AND namespace.nspname NOT LIKE 'pg\_%' ESCAPE '\'
  ) OR EXISTS (
    SELECT 1
      FROM pg_catalog.pg_class relation
      JOIN pg_catalog.pg_namespace namespace ON namespace.oid = relation.relnamespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = relation.relowner
     WHERE owner_role.rolname = 'systema'
       AND namespace.nspname <> 'public'
       AND namespace.nspname <> 'information_schema'
       AND namespace.nspname NOT LIKE 'pg\_%' ESCAPE '\'
  ) THEN
    RAISE EXCEPTION 'legacy systema owns an unsupported non-public user schema or relation';
  END IF;
  IF EXISTS (
    SELECT 1
      FROM pg_catalog.pg_extension extension
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = extension.extowner
     WHERE owner_role.rolname = 'systema' AND extension.extname <> 'plpgsql'
  ) THEN
    RAISE EXCEPTION 'legacy systema owns a non-system extension; migrate it explicitly first';
  END IF;

  FOR owned IN
    SELECT namespace.nspname, relation.relname, relation.relkind
      FROM pg_catalog.pg_class relation
      JOIN pg_catalog.pg_namespace namespace ON namespace.oid = relation.relnamespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = relation.relowner
     WHERE owner_role.rolname = 'systema' AND namespace.nspname = 'public'
       AND relation.relkind IN ('r', 'p', 'S', 'v', 'm', 'f')
     -- Owned serial/identity sequences cannot move before their table. Table ownership normally
     -- moves the linked sequence too; processing the original cursor row afterward is harmless.
     ORDER BY CASE WHEN relation.relkind = 'S' THEN 1 ELSE 0 END, relation.oid
  LOOP
    CASE owned.relkind
      WHEN 'r' THEN EXECUTE format('ALTER TABLE %I.%I OWNER TO systema_migrator', owned.nspname, owned.relname);
      WHEN 'p' THEN EXECUTE format('ALTER TABLE %I.%I OWNER TO systema_migrator', owned.nspname, owned.relname);
      WHEN 'S' THEN EXECUTE format('ALTER SEQUENCE %I.%I OWNER TO systema_migrator', owned.nspname, owned.relname);
      WHEN 'v' THEN EXECUTE format('ALTER VIEW %I.%I OWNER TO systema_migrator', owned.nspname, owned.relname);
      WHEN 'm' THEN EXECUTE format('ALTER MATERIALIZED VIEW %I.%I OWNER TO systema_migrator', owned.nspname, owned.relname);
      WHEN 'f' THEN EXECUTE format('ALTER FOREIGN TABLE %I.%I OWNER TO systema_migrator', owned.nspname, owned.relname);
    END CASE;
  END LOOP;

  FOR owned IN
    SELECT type.oid, namespace.nspname, type.typname, type.typtype
      FROM pg_catalog.pg_type type
      JOIN pg_catalog.pg_namespace namespace ON namespace.oid = type.typnamespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = type.typowner
     WHERE owner_role.rolname = 'systema' AND namespace.nspname = 'public'
       AND type.typelem = 0 AND type.typrelid = 0 AND type.typtype IN ('d', 'e')
     ORDER BY type.oid
  LOOP
    IF owned.typtype = 'd' THEN
      EXECUTE format('ALTER DOMAIN %I.%I OWNER TO systema_migrator', owned.nspname, owned.typname);
    ELSE
      EXECUTE format('ALTER TYPE %I.%I OWNER TO systema_migrator', owned.nspname, owned.typname);
    END IF;
  END LOOP;

  FOR owned IN
    SELECT procedure.oid::regprocedure::text AS identity
      FROM pg_catalog.pg_proc procedure
      JOIN pg_catalog.pg_namespace namespace ON namespace.oid = procedure.pronamespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = procedure.proowner
     WHERE owner_role.rolname = 'systema' AND namespace.nspname = 'public'
       AND procedure.prokind IN ('f', 'p', 'w')
     ORDER BY procedure.oid
  LOOP
    EXECUTE format('ALTER ROUTINE %s OWNER TO systema_migrator', owned.identity);
  END LOOP;

  IF EXISTS (
    SELECT 1
      FROM pg_catalog.pg_class relation
      JOIN pg_catalog.pg_namespace namespace ON namespace.oid = relation.relnamespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = relation.relowner
     WHERE owner_role.rolname = 'systema' AND namespace.nspname = 'public'
  ) OR EXISTS (
    SELECT 1
      FROM pg_catalog.pg_type type
      JOIN pg_catalog.pg_namespace namespace ON namespace.oid = type.typnamespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = type.typowner
     WHERE owner_role.rolname = 'systema' AND namespace.nspname = 'public'
       AND type.typelem = 0
  ) OR EXISTS (
    SELECT 1
      FROM pg_catalog.pg_proc procedure
      JOIN pg_catalog.pg_namespace namespace ON namespace.oid = procedure.pronamespace
      JOIN pg_catalog.pg_roles owner_role ON owner_role.oid = procedure.proowner
     WHERE owner_role.rolname = 'systema' AND namespace.nspname = 'public'
  ) THEN
    RAISE EXCEPTION 'legacy systema still owns an unsupported public-schema object';
  END IF;
END
$migration$;

REVOKE ALL ON DATABASE :"database_name" FROM PUBLIC;
REVOKE ALL ON DATABASE :"database_name" FROM systema_diagnostics;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE :"database_name" TO systema_migrator;
REVOKE ALL ON SCHEMA public FROM systema;
REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM systema;
REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public FROM systema;

ALTER ROLE systema RENAME TO systema_legacy_bootstrap;
ALTER ROLE systema_legacy_bootstrap WITH
  NOLOGIN
  PASSWORD NULL
  -- PostgreSQL requires its pinned OID-10 bootstrap identity to remain SUPERUSER. Renaming it,
  -- clearing its password, forbidding login, and granting it to nobody quarantine that power.
  SUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOINHERIT
  NOREPLICATION
  NOBYPASSRLS
  CONNECTION LIMIT 0;

CREATE ROLE systema WITH
  LOGIN
  PASSWORD :'runtime_password'
  NOSUPERUSER
  NOCREATEDB
  NOCREATEROLE
  NOINHERIT
  NOREPLICATION
  NOBYPASSRLS;

GRANT CONNECT ON DATABASE :"database_name" TO systema;
GRANT USAGE ON SCHEMA public TO systema;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO systema;
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO systema;
REVOKE ALL ON SCHEMA public FROM systema_backup;
REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM systema_backup;
REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public FROM systema_backup;
GRANT CONNECT ON DATABASE :"database_name" TO systema_backup;
GRANT USAGE ON SCHEMA public TO systema_backup;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO systema_backup;
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO systema_backup;
REVOKE ALL ON SCHEMA public FROM systema_diagnostics;
REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM systema_diagnostics;
REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public FROM systema_diagnostics;
REVOKE ALL PRIVILEGES ON ALL FUNCTIONS IN SCHEMA public FROM systema_diagnostics;
-- Function EXECUTE is granted to PUBLIC by default. A role-specific REVOKE cannot cancel that
-- ambient capability, so remove it before the column-limited diagnostics migration is applied.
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
\setenv PGPASSWORD
