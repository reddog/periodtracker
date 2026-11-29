#!/bin/bash

set -euo pipefail

export MSYS2_ARG_CONV_EXCL="*"

TARGET_ACCOUNT_ID=""
REGION="eu-west-2"
DATABASE_HOST=""
DATABASE_USERNAME=""
DATABASE_PORT="5432"
DATABASE_NAME=""
BUCKET_NAME=""
BUCKET_WAS_PROVIDED="false"

usage() {
  cat <<'EOF'
Usage:
  export-database.sh --target-account-id ID --database-host HOST \
    --database-username USER --database-name NAME [options]

Required:
  --target-account-id ACCOUNT_ID        account that will import the dump
  --database-host HOST                  source database endpoint
  --database-username USER              source database login
  --database-name NAME                  source database name

Options:
  --region REGION                       default: eu-west-2
  --database-port PORT                  default: 5432
  --bucket-name NAME                    reuse an existing source-account bucket

The source database password is requested with hidden terminal input and is
never accepted as a command-line argument.
EOF
}

postgres_major_version() {
  local version="$1"
  printf '%s\n' "${version%%.*}"
}

offer_postgres_client_update() {
  local tool="$1"
  local current_major="$2"
  local required_major="$3"
  local answer

  echo "$tool is PostgreSQL $current_major, but the database requires a client at least as new as PostgreSQL $required_major." >&2
  if ! command -v sudo >/dev/null 2>&1 || ! command -v dnf >/dev/null 2>&1; then
    echo "Install PostgreSQL $required_major client tools manually, then rerun the export." >&2
    return 1
  fi

  printf 'Update the PostgreSQL client tools to version %s now? [y/N]: ' "$required_major" >&2
  read -r answer
  case "$answer" in
    y|Y|yes|YES)
      sudo dnf swap -y "postgresql${current_major}" "postgresql${required_major}" || return 1
      ;;
    *)
      echo "PostgreSQL client update declined; export cancelled." >&2
      return 1
      ;;
  esac
}

while [ $# -gt 0 ]; do
  case "$1" in
    --target-account-id) TARGET_ACCOUNT_ID="${2:?--target-account-id requires a value}"; shift 2 ;;
    --region) REGION="${2:?--region requires a value}"; shift 2 ;;
    --database-host) DATABASE_HOST="${2:?--database-host requires a value}"; shift 2 ;;
    --database-username) DATABASE_USERNAME="${2:?--database-username requires a value}"; shift 2 ;;
    --database-port) DATABASE_PORT="${2:?--database-port requires a value}"; shift 2 ;;
    --database-name) DATABASE_NAME="${2:?--database-name requires a value}"; shift 2 ;;
    --bucket-name) BUCKET_NAME="${2:?--bucket-name requires a value}"; BUCKET_WAS_PROVIDED="true"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [ -z "$TARGET_ACCOUNT_ID" ] ||
   [ -z "$DATABASE_HOST" ] ||
   [ -z "$DATABASE_USERNAME" ] ||
   [ -z "$DATABASE_NAME" ]; then
  echo "--target-account-id, --database-host, --database-username, and --database-name are required." >&2
  usage >&2
  exit 1
fi

for command in aws jq openssl psql pg_dump pg_restore sha256sum; do
  if ! command -v "$command" >/dev/null 2>&1; then
    echo "Required command is not installed: $command" >&2
    exit 1
  fi
done

SOURCE_ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
if [ "$TARGET_ACCOUNT_ID" = "$SOURCE_ACCOUNT_ID" ]; then
  echo "Refusing database export: target and source accounts are the same." >&2
  exit 1
fi

if [ -z "$BUCKET_NAME" ]; then
  RANDOM_NAME=$(openssl rand -hex 8)
  BUCKET_NAME="oky-db-${RANDOM_NAME}-${SOURCE_ACCOUNT_ID}-${REGION}-an"
fi
EXPORT_TIMESTAMP=$(date -u +%Y%m%dT%H%M%SZ)
EXPORT_FILENAME="${EXPORT_TIMESTAMP}.dump"

printf 'Source database password for %s@%s: ' "$DATABASE_USERNAME" "$DATABASE_HOST"
read -r -s DATABASE_PASSWORD
echo
if [ -z "$DATABASE_PASSWORD" ]; then
  echo "The source database password cannot be empty." >&2
  exit 1
fi

TEMP_DIR=$(mktemp -d)
ARCHIVE_FILE="$TEMP_DIR/database.dump"
MANIFEST_FILE="$TEMP_DIR/database.manifest.json"
CHECKSUM_FILE="$TEMP_DIR/database.dump.sha256"
BUCKET_POLICY_FILE="$TEMP_DIR/bucket-policy.json"
STAGING_URI="s3://${BUCKET_NAME}/${EXPORT_FILENAME}"

EXISTING_EXPORT_COUNT=$(aws s3api list-objects-v2 \
  --bucket "$BUCKET_NAME" \
  --prefix "$EXPORT_FILENAME" \
  --query "length(Contents[?Key=='${EXPORT_FILENAME}'])" \
  --output text \
  --region "$REGION" 2>/dev/null || printf '0')
if [ "$EXISTING_EXPORT_COUNT" -gt 0 ]; then
  echo "An export with the same timestamp already exists: $STAGING_URI" >&2
  echo "Wait until the next second and rerun the export." >&2
  exit 1
fi

cleanup() {
  rm -f "$ARCHIVE_FILE" "$MANIFEST_FILE" "$CHECKSUM_FILE" "$BUCKET_POLICY_FILE"
  rmdir "$TEMP_DIR" 2>/dev/null || true
  unset PGPASSWORD
}
trap cleanup EXIT

export PGHOST="$DATABASE_HOST"
export PGPORT="$DATABASE_PORT"
export PGDATABASE="$DATABASE_NAME"
export PGUSER="$DATABASE_USERNAME"
export PGPASSWORD="$DATABASE_PASSWORD"
export PGSSLMODE="${PGSSLMODE:-require}"
unset DATABASE_PASSWORD

psql -X --set=ON_ERROR_STOP=1 --quiet --command 'SELECT 1;' >/dev/null

SERVER_VERSION=$(psql -X --tuples-only --no-align --set=ON_ERROR_STOP=1 \
  --command 'SHOW server_version')
SERVER_MAJOR=$(postgres_major_version "$SERVER_VERSION")
PG_DUMP_VERSION=$(pg_dump --version | awk '{print $3}')
PG_DUMP_MAJOR=$(postgres_major_version "$PG_DUMP_VERSION")
if [ "$PG_DUMP_MAJOR" -lt "$SERVER_MAJOR" ]; then
  offer_postgres_client_update pg_dump "$PG_DUMP_MAJOR" "$SERVER_MAJOR"
  PG_DUMP_VERSION=$(pg_dump --version | awk '{print $3}')
  PG_DUMP_MAJOR=$(postgres_major_version "$PG_DUMP_VERSION")
  if [ "$PG_DUMP_MAJOR" -lt "$SERVER_MAJOR" ]; then
    echo "pg_dump is still PostgreSQL $PG_DUMP_VERSION; version $SERVER_VERSION or newer is required." >&2
    exit 1
  fi
fi

if [ "$BUCKET_WAS_PROVIDED" = "true" ]; then
  if ! aws s3api head-bucket \
    --bucket "$BUCKET_NAME" \
    --region "$REGION" 2>/dev/null; then
    echo "The requested bucket does not exist or is not accessible in the source account: $BUCKET_NAME" >&2
    exit 1
  fi
  echo "Using existing bucket $BUCKET_NAME"
else
  CREATE_BUCKET_ARGS=(
    --bucket "$BUCKET_NAME"
    --region "$REGION"
    --bucket-namespace account-regional
  )
  if [ "$REGION" != "us-east-1" ]; then
    CREATE_BUCKET_ARGS+=(
      --create-bucket-configuration "LocationConstraint=$REGION"
    )
  fi
  if ! aws s3api create-bucket "${CREATE_BUCKET_ARGS[@]}"; then
    echo "Unable to create account-regional bucket $BUCKET_NAME." >&2
    exit 1
  fi
  echo "Created account-regional bucket $BUCKET_NAME"
fi

aws s3api put-public-access-block \
  --bucket "$BUCKET_NAME" \
  --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true \
  --region "$REGION"
aws s3api put-bucket-encryption \
  --bucket "$BUCKET_NAME" \
  --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}' \
  --region "$REGION"
aws s3api put-bucket-ownership-controls \
  --bucket "$BUCKET_NAME" \
  --ownership-controls '{"Rules":[{"ObjectOwnership":"BucketOwnerEnforced"}]}' \
  --region "$REGION"

jq -n \
  --arg exportArn "arn:aws:s3:::${BUCKET_NAME}/*" \
  --arg targetAccount "arn:aws:iam::${TARGET_ACCOUNT_ID}:root" \
  '{
    Version: "2012-10-17",
    Statement: [
      {
        Sid: "AllowTargetAccountReadExport",
        Effect: "Allow",
        Principal: { AWS: $targetAccount },
        Action: "s3:GetObject",
        Resource: $exportArn
      }
    ]
  }' > "$BUCKET_POLICY_FILE"

aws s3api put-bucket-policy \
  --bucket "$BUCKET_NAME" \
  --policy "file://$BUCKET_POLICY_FILE" \
  --region "$REGION"

echo "Exporting database $DATABASE_NAME as $DATABASE_USERNAME from $DATABASE_HOST"
pg_dump \
  --format=custom \
  --compress=9 \
  --no-owner \
  --file="$ARCHIVE_FILE"

pg_restore --list "$ARCHIVE_FILE" >/dev/null
unset PGPASSWORD

jq -n \
  --arg formatVersion "1" \
  --arg sourceAccountId "$SOURCE_ACCOUNT_ID" \
  --arg targetAccountId "$TARGET_ACCOUNT_ID" \
  --arg sourceDatabase "$DATABASE_NAME" \
  --arg sourceRole "$DATABASE_USERNAME" \
  --arg sourceServerVersion "$SERVER_VERSION" \
  --arg sourceClientVersion "$PG_DUMP_VERSION" \
  --arg createdAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{
    formatVersion: $formatVersion,
    sourceAccountId: $sourceAccountId,
    targetAccountId: $targetAccountId,
    sourceDatabase: $sourceDatabase,
    sourceRole: $sourceRole,
    sourceServerVersion: $sourceServerVersion,
    sourceClientVersion: $sourceClientVersion,
    createdAt: $createdAt
  }' > "$MANIFEST_FILE"

sha256sum "$ARCHIVE_FILE" | awk '{print $1}' > "$CHECKSUM_FILE"

aws s3 cp "$ARCHIVE_FILE" "$STAGING_URI" \
  --region "$REGION"
aws s3 cp "$MANIFEST_FILE" "${STAGING_URI%.dump}.manifest.json" \
  --content-type application/json \
  --region "$REGION"
aws s3 cp "$CHECKSUM_FILE" "${STAGING_URI}.sha256" \
  --region "$REGION"

echo "Database export uploaded to $STAGING_URI"
echo "Run the target-account import with:"
echo "./import-database.sh --staging-uri $STAGING_URI"
echo "To repeat the export into this bucket, pass:"
echo "--bucket-name $BUCKET_NAME"
