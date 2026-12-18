#!/usr/bin/env bash
set -euo pipefail

# Destructive only to a PID-scoped disposable container and volume. The base image must already
# exist locally: an integration test must not silently change its PostgreSQL input over the network.
base_image=${SYSTEMA_POSTGRES_TEST_BASE_IMAGE:-postgres:16-alpine@sha256:16bc17c64a573ef34162af9298258d1aec548232985b33ed7b1eac33ba35c229}
[[ "$base_image" =~ ^[^[:space:]]+@sha256:[0-9a-f]{64}$ ]] || {
  echo >&2 "SYSTEMA_POSTGRES_TEST_BASE_IMAGE must be selected by sha256 digest"
  exit 64
}
docker image inspect "$base_image" >/dev/null 2>&1 || {
  echo >&2 "PostgreSQL test base is not present locally: $base_image"
  exit 69
}

package_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
test_suffix="$(date +%s)-$$"
test_container="systema-role-migration-$test_suffix"
test_volume="systema-role-migration-$test_suffix"
cleanup() {
  docker rm -f "$test_container" >/dev/null 2>&1 || true
  docker volume rm "$test_volume" >/dev/null 2>&1 || true
}
trap cleanup EXIT

psql_as() {
  local role=$1 password=$2
  shift 2
  docker exec -e "PGPASSWORD=$password" "$test_container" \
    psql -h 127.0.0.1 -U "$role" -d systema -v ON_ERROR_STOP=1 "$@"
}

expect_sql_failure() {
  local description=$1 role=$2 password=$3 sql=$4
  if psql_as "$role" "$password" -c "$sql" >/dev/null 2>&1; then
    echo >&2 "expected SQL refusal: $description"
    exit 1
  fi
}

docker volume create "$test_volume" >/dev/null
docker run -d --pull=never --name "$test_container" \
  -e POSTGRES_USER=systema \
  -e POSTGRES_DB=systema \
  -e POSTGRES_PASSWORD=test-legacy-superuser \
  -v "$test_volume:/var/lib/postgresql/data" \
  "$base_image" >/dev/null

ready=0
for _attempt in $(seq 1 120); do
  if psql_as systema test-legacy-superuser -c 'SELECT 1' >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.25
done
[[ "$ready" == 1 ]] || { docker logs "$test_container" >&2; exit 1; }

psql_as systema test-legacy-superuser -c \
  "CREATE TYPE public.legacy_state AS ENUM ('OPEN','CLOSED');
   CREATE TABLE public.legacy_item (
     id bigserial PRIMARY KEY,
     value text NOT NULL,
     state public.legacy_state NOT NULL DEFAULT 'OPEN'
   );
   INSERT INTO public.legacy_item(value) VALUES ('before');
   CREATE FUNCTION public.diagnostic_escape() RETURNS text LANGUAGE sql SECURITY DEFINER
     AS 'SELECT value FROM public.legacy_item ORDER BY id LIMIT 1';" >/dev/null

docker exec -i \
  -e POSTGRES_DB=systema \
  -e SYSTEMA_DB_ADMIN_PASSWORD=test-admin \
  -e SYSTEMA_DB_MIGRATOR_PASSWORD=test-migrator \
  -e SYSTEMA_DB_RUNTIME_PASSWORD=test-runtime \
  -e SYSTEMA_DB_BACKUP_PASSWORD=test-backup \
  -e SYSTEMA_DB_DIAGNOSTICS_PASSWORD=test-diagnostics \
  "$test_container" psql -U systema -d systema -v ON_ERROR_STOP=1 \
  <"$package_dir/postgres-existing-role-migration.sql" >/dev/null

# The public systema identity is now a fresh DML role; the pinned OID-10 bootstrap superuser is
# unreachable, and every application object belongs to the migrator.
psql_as systema test-runtime -c \
  "INSERT INTO public.legacy_item(value) VALUES ('runtime');
   SELECT count(*) FROM public.legacy_item;" >/dev/null
expect_sql_failure "runtime DDL" systema test-runtime \
  "CREATE TABLE public.runtime_escape(id integer)"
expect_sql_failure "quarantined bootstrap login" systema_legacy_bootstrap test-legacy-superuser \
  "SELECT 1"

# Backup can dump but cannot write. Diagnostics has no table-wide or ambient function access; the
# application migration later grants its exact comparison columns.
psql_as systema_backup test-backup -c "SELECT count(*) FROM public.legacy_item" >/dev/null
expect_sql_failure "backup DML" systema_backup test-backup \
  "INSERT INTO public.legacy_item(value) VALUES ('escape')"
expect_sql_failure "diagnostic table-wide SELECT" systema_diagnostics test-diagnostics \
  "SELECT count(*) FROM public.legacy_item"
expect_sql_failure "diagnostic inherited function EXECUTE" systema_diagnostics test-diagnostics \
  "SELECT public.diagnostic_escape()"

# Default privileges must cover objects created by later Prisma migrations without granting the
# diagnostic role future breadth.
psql_as systema_migrator test-migrator -c \
  "CREATE TABLE public.after_migration (id bigserial PRIMARY KEY, value text NOT NULL)" >/dev/null
psql_as systema test-runtime -c \
  "INSERT INTO public.after_migration(value) VALUES ('default grant')" >/dev/null
psql_as systema_backup test-backup -c "SELECT count(*) FROM public.after_migration" >/dev/null
expect_sql_failure "future diagnostic table access" systema_diagnostics test-diagnostics \
  "SELECT count(*) FROM public.after_migration"

role_facts=$(psql_as systema_admin test-admin -At -c \
  "SELECT tableowner FROM pg_tables
     WHERE schemaname='public' AND tablename='legacy_item';
   SELECT typowner::regrole FROM pg_type WHERE typname='legacy_state';
   SELECT rolsuper::int||':'||rolcreatedb::int||':'||rolcreaterole::int||':'||
          rolreplication::int||':'||rolbypassrls::int||':'||rolconnlimit||':'||
          COALESCE(array_to_string(rolconfig,','),'')
     FROM pg_roles WHERE rolname='systema_diagnostics';
   SELECT rolcanlogin::int||':'||rolsuper::int||':'||rolconnlimit
     FROM pg_roles WHERE rolname='systema_legacy_bootstrap';")
expected_facts=$'systema_migrator\nsystema_migrator\n0:0:0:0:0:1:default_transaction_read_only=on\n0:1:0'
[[ "$role_facts" == "$expected_facts" ]] || {
  echo >&2 "unexpected migrated role facts:"
  printf '%s\n' "$role_facts" >&2
  exit 1
}

printf '%s\n' "PostgreSQL existing-role migration integration: OK"
