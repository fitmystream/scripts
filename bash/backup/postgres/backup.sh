#!/bin/bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"
LOG_FILE="/var/log/postgres_backup.log"

# логирование
exec >> "$LOG_FILE" 2>&1

echo "=== Backup started at $(date) ==="

cleanup_on_error() {
  local exit_code=$?
  echo "ERROR: backup aborted at $(date) with exit code ${exit_code}"
  exit "$exit_code"
}

trap cleanup_on_error ERR

if [ ! -f "$ENV_FILE" ]; then
  echo "ERROR: env file not found: $ENV_FILE"
  exit 1
fi

set -a
source "$ENV_FILE"
set +a

DATE=$(date +%F)
DAY_DIR="$BACKUP_DIR/$DATE"

mkdir -p "$DAY_DIR"

if ! PGPASSWORD="$DB_PASSWORD" psql \
  "host=$DB_HOST port=$DB_PORT user=$DB_USER dbname=$DB_BASE sslmode=require" \
  -c '\q' 2>/dev/null; then
  echo "ERROR: cannot connect to DB"
  exit 1
fi

if [ -z "${DB_LIST:-}" ]; then
  echo "ERROR: DB_LIST is empty"
  exit 1
fi

IFS=',' read -ra DBS <<< "$DB_LIST"

for DB in "${DBS[@]}"; do
  DB=$(echo "$DB" | xargs)

  DUMP_FILE="${DB}_${DATE}.dump"
  ZIP_FILE="${DB}_${DATE}.zip"
  DUMP_PATH="$DAY_DIR/$DUMP_FILE"
  ZIP_PATH="$DAY_DIR/$ZIP_FILE"

  echo "Backing up $DB..."

  if ! PGPASSWORD="$DB_PASSWORD" pg_dump \
    "host=$DB_HOST port=$DB_PORT user=$DB_USER dbname=$DB sslmode=require" \
    -Fc \
    --no-owner \
    --no-acl \
    -f "$DUMP_PATH"; then
    echo "ERROR: pg_dump failed for $DB"
    exit 1
  fi

  if ! pg_restore --list "$DUMP_PATH" > /dev/null 2>&1; then
    echo "ERROR: dump validation failed for $DB"
    rm -f "$DUMP_PATH"
    exit 1
  fi

  echo "Zipping $DB..."

  if ! zip -j -q "$ZIP_PATH" "$DUMP_PATH"; then
    echo "ERROR: zip failed for $DB"
    exit 1
  fi

  rm -f "$DUMP_PATH"

  echo "Uploading $DB to S3..."

  if s3cmd put "$ZIP_PATH" "s3://$S3_BUCKET/$DATE/$ZIP_FILE"; then
    echo "Upload success -> removing local zip"
    rm -f "$ZIP_PATH"
  else
    echo "ERROR: upload failed for $DB"
    echo "Keeping local file: $ZIP_PATH"
    exit 1
  fi
done

# Если дошли сюда, все архивы успешно выгружены в S3.
rm -rf "$DAY_DIR"

echo "Removed local backup directory: $DAY_DIR"
echo "=== Backup finished at $(date) ==="

