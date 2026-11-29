#!/bin/bash

set -euo pipefail

export MSYS2_ARG_CONV_EXCL="*"

REGION="eu-west-2"
DATABASE_PORT="5432"
DATABASE_NAME=""
STAGING_URI=""
SOURCE_ROLE=""
REPLACE_EXISTING="false"

usage() {
  cat <<'EOF'
Usage:
  import-database.sh --staging-uri s3://bucket/database.dump [options]

Required:
  --staging-uri s3://bucket/database.dump

Options:
  --region REGION                       default: eu-west-2
  --replace-existing                    clean conflicting objects before restore
EOF
}

postgres_major_version() {
  local version="$1"
  printf '%s\n' "${version%%.*}"
}

offer_postgres_client_update() {
  local current_major="$1"
  local required_major="$2"
  local answer

  echo "pg_restore is PostgreSQL $current_major, but this archive requires PostgreSQL $required_major or newer." >&2
  if ! command -v sudo >/dev/null 2>&1 || ! command -v dnf >/dev/null 2>&1; then
    echo "Install PostgreSQL $required_major client tools manually, then rerun the import." >&2
    return 1
  fi

  printf 'Update the PostgreSQL client tools to version %s now? [y/N]: ' "$required_major" >&2
  read -r answer
  case "$answer" in
    y|Y|yes|YES)
      sudo dnf swap -y "postgresql${current_major}" "postgresql${required_major}" || return 1
      ;;
    *)
      echo "PostgreSQL client update declined; import cancelled." >&2
      return 1
      ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --region) REGION="${2:?--region requires a value}"; shift 2 ;;
    --staging-uri) STAGING_URI="${2:?--staging-uri requires a value}"; shift 2 ;;
    --replace-existing) REPLACE_EXISTING="true"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [ -z "$STAGING_URI" ]; then
  echo "--staging-uri is required." >&2
  usage >&2
  exit 1
fi
if [[ "$STAGING_URI" != s3://* ]] || [[ "$STAGING_URI" != *.dump ]]; then
  echo "--staging-uri must be an S3 URI ending in .dump." >&2
  exit 1
fi

for command in aws jq psql pg_restore sha256sum; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "Required command is not installed: $command" >&2
    exit 1
  fi
done

SECRET_JSON=$(aws secretsmanager get-secret-value \
  --secret-id /oky/database/credentials \
  --query SecretString --output text \
  --region "$REGION")

DATABASE_USERNAME=$(jq -er '.username' <<< "$SECRET_JSON")
DATABASE_PASSWORD=$(jq -er '.password' <<< "$SECRET_JSON")
TARGET_DATABASE_NAME=$(jq -er '.dbname // empty' <<< "$SECRET_JSON")
if [ -z "$TARGET_DATABASE_NAME" ]; then
  echo "The target database credential secret does not contain dbname." >&2
  exit 1
fi
DATABASE_HOST=$(jq -er '.host' <<< "$SECRET_JSON")
SECRET_PORT=$(jq -er '.port // empty' <<< "$SECRET_JSON")
if [ "$DATABASE_PORT" = "5432" ] && [ -n "$SECRET_PORT" ]; then
  DATABASE_PORT="$SECRET_PORT"
fi
unset SECRET_JSON

TEMP_DIR=$(mktemp -d)
ARCHIVE_FILE="$TEMP_DIR/database.dump"
MANIFEST_FILE="$TEMP_DIR/database.manifest.json"
CHECKSUM_FILE="$TEMP_DIR/database.dump.sha256"
RESTORE_LIST_FILE="$TEMP_DIR/restore.list"

cleanup() {
  rm -f "$ARCHIVE_FILE" "$MANIFEST_FILE" "$CHECKSUM_FILE" "$RESTORE_LIST_FILE"
  rmdir "$TEMP_DIR" 2>/dev/null || true
  unset PGPASSWORD
}
trap cleanup EXIT

aws s3 cp "$STAGING_URI" "$ARCHIVE_FILE" \
  --region "$REGION"
aws s3 cp "${STAGING_URI%.dump}.manifest.json" "$MANIFEST_FILE" \
  --region "$REGION"
aws s3 cp "${STAGING_URI}.sha256" "$CHECKSUM_FILE" \
  --region "$REGION"

EXPECTED_CHECKSUM=$(tr -d '[:space:]' < "$CHECKSUM_FILE")
ACTUAL_CHECKSUM=$(sha256sum "$ARCHIVE_FILE" | awk '{print $1}')
if [ "$ACTUAL_CHECKSUM" != "$EXPECTED_CHECKSUM" ]; then
  echo "The downloaded archive failed its SHA-256 verification." >&2
  exit 1
fi

FORMAT_VERSION=$(jq -er '.formatVersion' "$MANIFEST_FILE")
if [ "$FORMAT_VERSION" != "1" ]; then
  echo "Unsupported database migration format: $FORMAT_VERSION" >&2
  exit 1
fi

SOURCE_SERVER_VERSION=$(jq -er '.sourceServerVersion' "$MANIFEST_FILE")
SOURCE_SERVER_MAJOR=$(postgres_major_version "$SOURCE_SERVER_VERSION")
PG_RESTORE_VERSION=$(pg_restore --version | awk '{print $3}')
PG_RESTORE_MAJOR=$(postgres_major_version "$PG_RESTORE_VERSION")
if [ "$PG_RESTORE_MAJOR" -lt "$SOURCE_SERVER_MAJOR" ]; then
  offer_postgres_client_update "$PG_RESTORE_MAJOR" "$SOURCE_SERVER_MAJOR"
  PG_RESTORE_VERSION=$(pg_restore --version | awk '{print $3}')
  PG_RESTORE_MAJOR=$(postgres_major_version "$PG_RESTORE_VERSION")
  if [ "$PG_RESTORE_MAJOR" -lt "$SOURCE_SERVER_MAJOR" ]; then
    echo "pg_restore is still PostgreSQL $PG_RESTORE_VERSION; version $SOURCE_SERVER_VERSION or newer is required." >&2
    exit 1
  fi
fi

SOURCE_ROLE=$(jq -er '.sourceRole' "$MANIFEST_FILE")
SOURCE_DATABASE=$(jq -er '.sourceDatabase' "$MANIFEST_FILE")
DATABASE_NAME="$TARGET_DATABASE_NAME"

pg_restore --list "$ARCHIVE_FILE" >/dev/null

export PGHOST="$DATABASE_HOST"
export PGPORT="$DATABASE_PORT"
export PGDATABASE="$DATABASE_NAME"
export PGUSER="$DATABASE_USERNAME"
export PGPASSWORD="$DATABASE_PASSWORD"
export PGSSLMODE="${PGSSLMODE:-require}"
unset DATABASE_PASSWORD

psql -X --set=ON_ERROR_STOP=1 --quiet --command 'SELECT 1;' >/dev/null

TARGET_SERVER_VERSION=$(psql -X --tuples-only --no-align --set=ON_ERROR_STOP=1 \
  --command 'SHOW server_version')
TARGET_SERVER_MAJOR=$(postgres_major_version "$TARGET_SERVER_VERSION")
if [ "$TARGET_SERVER_MAJOR" -lt "$SOURCE_SERVER_MAJOR" ]; then
  echo "The target server is PostgreSQL $TARGET_SERVER_VERSION, but the archive came from PostgreSQL $SOURCE_SERVER_VERSION." >&2
  echo "Updating pg_restore cannot make a newer PostgreSQL dump compatible with an older target server." >&2
  echo "Upgrade the target server or export from a compatible PostgreSQL version before importing." >&2
  exit 1
fi

echo "Importing database $SOURCE_DATABASE into $DATABASE_NAME on $DATABASE_HOST as $DATABASE_USERNAME"

if [ "$REPLACE_EXISTING" = "true" ]; then
  pg_restore --list "$ARCHIVE_FILE" > "$RESTORE_LIST_FILE"

  ARCHIVED_TABLES=$(awk '
    /^[0-9]+;/ && / TABLE / {
      for (i = 1; i <= NF; i++) {
        if ($i == "TABLE" && $(i + 1) != "DATA" && $(i + 1) != "ATTACH") {
          print $(i + 1) "." $(i + 2)
          break
        }
      }
    }
  ' "$RESTORE_LIST_FILE" | sort -u)

  if [ -n "$ARCHIVED_TABLES" ]; then
    ARCHIVED_TABLE_JSON=$(printf '%s\n' "$ARCHIVED_TABLES" | jq -R -s 'split("\n")[:-1]')
    CONFLICTING_TABLES=$(psql -X --tuples-only --no-align --set=ON_ERROR_STOP=1 \
      --set=archived_tables="$ARCHIVED_TABLE_JSON" --command "
        SELECT table_name
        FROM jsonb_array_elements_text(:'archived_tables'::jsonb) AS archived(table_name)
        WHERE to_regclass(table_name) IS NOT NULL
        ORDER BY table_name
      ")

    echo "Tables present in this archive:"
    printf '%s\n' "$ARCHIVED_TABLES"
    if [ -n "$CONFLICTING_TABLES" ]; then
      echo
      echo "Existing target tables that --replace-existing will drop:"
      printf '%s\n' "$CONFLICTING_TABLES"
    else
      echo
      echo "No existing target tables currently conflict with archived table names."
    fi
  fi

  echo
  echo "DESTRUCTIVE ACTION: --replace-existing will drop every database object"
  echo "contained in the archive before recreating it. Data in conflicting"
  echo "tables and related objects will be removed."
  echo "Target: Host: $DATABASE_HOST / Database name: $DATABASE_NAME"
  printf 'Type REPLACE %s to continue: ' "$DATABASE_NAME"
  read -r REPLACE_CONFIRMATION
  if [ "$REPLACE_CONFIRMATION" != "REPLACE $DATABASE_NAME" ]; then
    echo "Replacement cancelled." >&2
    exit 1
  fi
fi

if [ "$SOURCE_ROLE" != "$DATABASE_USERNAME" ]; then
  psql -X --set=ON_ERROR_STOP=1 --quiet \
    --set=source_role="$SOURCE_ROLE" \
    --set=target_role="$DATABASE_USERNAME" <<'SQL'
SELECT format('CREATE ROLE %I NOLOGIN', :'source_role')
WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'source_role')
\gexec

SELECT format('GRANT %I TO %I', :'source_role', :'target_role')
WHERE EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'source_role')
\gexec
SQL
fi

RESTORE_ARGS=(
  --exit-on-error
  --no-owner
  --role="$DATABASE_USERNAME"
  --dbname="$DATABASE_NAME"
)
if [ "$REPLACE_EXISTING" = "true" ]; then
  RESTORE_ARGS+=(--clean --if-exists)
fi

pg_restore "${RESTORE_ARGS[@]}" "$ARCHIVE_FILE"
unset PGPASSWORD

echo "Database migration completed in region $REGION."
echo "The target login is $DATABASE_USERNAME; archived permissions remain attached to $SOURCE_ROLE."
