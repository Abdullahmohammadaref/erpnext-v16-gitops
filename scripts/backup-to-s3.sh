#!/usr/bin/env bash
set -euo pipefail

MODE="${1:-full}"   # "db" (hourly) or "full" (daily DB + files + site_config.json)
if [ "$MODE" != "db" ] && [ "$MODE" != "full" ]; then
  echo "Usage: $0 [db|full]" >&2
  exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
set -a
# shellcheck source=/dev/null
source "$REPO_DIR/.env"
set +a

LOCK_FILE="/tmp/erpnext-backup.lock"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  echo "Another backup is already running; skipping." >&2
  exit 0
fi

COMPOSE_PROJECT="${PROJECT:-erpnext-prod}"
COMPOSE_FILE="$REPO_DIR/docker-compose.rendered.yml"
LOCAL_BACKUP_KEEP_DAYS="${LOCAL_BACKUP_KEEP_DAYS:-2}"
BACKUP_PREFIX="${BACKUP_PREFIX:-prod}"
TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
TMP_DIR="$(mktemp -d /tmp/erpnext-bk-XXXXXX)"
cleanup() {
  rm -rf "$TMP_DIR"
}
on_error() {
  local rc=$?
  if [ -n "${BACKUP_HEALTHCHECK_URL:-}" ]; then
    curl -fsS -m 10 "${BACKUP_HEALTHCHECK_URL}/fail" >/dev/null 2>&1 || true
  fi
  exit "$rc"
}
trap cleanup EXIT
trap on_error ERR

# Import GPG public key into ephemeral keyring (private key stays offline!)
export GNUPGHOME="$TMP_DIR/gnupg"
mkdir -p "$GNUPGHOME"
chmod 700 "$GNUPGHOME"
gpg --batch --import "$BACKUP_GPG_PUBKEY_FILE"

echo "=== [1/4] Running bench backup ($MODE) for $SITE_NAME ==="
if [ "$MODE" = "full" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
    bench --site "$SITE_NAME" backup --with-files
else
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
    bench --site "$SITE_NAME" backup
fi

BACKUP_PATH="$(docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  bash -c "find \"sites/${SITE_NAME}/private/backups\" -maxdepth 1 -name '*-database.sql.gz' -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-" | tr -d '\r' | xargs)"

if [ -z "$BACKUP_PATH" ]; then
  echo "ERROR: No database dump found after bench backup!" >&2
  exit 1
fi
BACKUP_STEM="$(basename "$BACKUP_PATH" | sed 's/-database\.sql\.gz$//')"
BACKUP_DIR_IN_CONTAINER="sites/${SITE_NAME}/private/backups"

mkdir -p "$TMP_DIR/payload"
echo "=== [2/4] Copying backup artifacts ==="
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp \
  "backend:/home/frappe/frappe-bench/${BACKUP_DIR_IN_CONTAINER}/${BACKUP_STEM}-database.sql.gz" \
  "$TMP_DIR/payload/"

if [ "$MODE" = "full" ]; then
  docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp \
    "backend:/home/frappe/frappe-bench/sites/${SITE_NAME}/site_config.json" \
    "$TMP_DIR/payload/site_config.json"

  for suffix in "-files.tar" "-private-files.tar"; do
    if docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
      test -f "${BACKUP_DIR_IN_CONTAINER}/${BACKUP_STEM}${suffix}"; then
      docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" cp \
        "backend:/home/frappe/frappe-bench/${BACKUP_DIR_IN_CONTAINER}/${BACKUP_STEM}${suffix}" \
        "$TMP_DIR/payload/"
    else
      echo "WARN: ${BACKUP_STEM}${suffix} not present (empty/new site)." >&2
    fi
  done
fi

echo "=== [3/4] Archiving, checksumming & asymmetric GPG-encrypting ==="
ARCHIVE="$TMP_DIR/erpnext-${SITE_NAME}-${MODE}-${TIMESTAMP}.tar.gz"
ENCRYPTED="${ARCHIVE}.gpg"
tar -C "$TMP_DIR/payload" -czf "$ARCHIVE" .
gpg --batch --yes --trust-model always \
  --recipient "$BACKUP_GPG_RECIPIENT" \
  --encrypt -o "$ENCRYPTED" "$ARCHIVE"
(cd "$TMP_DIR" && sha256sum "$(basename "$ENCRYPTED")" > "$(basename "$ENCRYPTED").sha256")

echo "=== [4/4] Uploading encrypted archive + .sha256 (write-only) ==="
BACKEND="${RCLONE_BACKEND:-s3}"
if [ "$BACKEND" = "s3" ]; then
  export RCLONE_CONFIG_BACKUP_TYPE=s3
  export RCLONE_CONFIG_BACKUP_PROVIDER="${RCLONE_S3_PROVIDER:-Other}"
  export RCLONE_CONFIG_BACKUP_ENDPOINT="$RCLONE_S3_ENDPOINT"
  export RCLONE_CONFIG_BACKUP_REGION="$RCLONE_S3_REGION"
  export RCLONE_CONFIG_BACKUP_ACCESS_KEY_ID="$RCLONE_S3_ACCESS_KEY_ID"
  export RCLONE_CONFIG_BACKUP_SECRET_ACCESS_KEY="$RCLONE_S3_SECRET_ACCESS_KEY"
  export RCLONE_CONFIG_BACKUP_FORCE_PATH_STYLE="${RCLONE_S3_FORCE_PATH_STYLE:-false}"
  export RCLONE_CONFIG_BACKUP_ENV_AUTH=false
elif [ "$BACKEND" = "azureblob" ]; then
  export RCLONE_CONFIG_BACKUP_TYPE=azureblob
  export RCLONE_CONFIG_BACKUP_ACCOUNT="$RCLONE_AZURE_ACCOUNT"
  export RCLONE_CONFIG_BACKUP_SAS_URL="$RCLONE_AZURE_SAS_URL"
else
  echo "ERROR: Unsupported RCLONE_BACKEND='$BACKEND' (expected s3 or azureblob)." >&2
  exit 1
fi

REMOTE_PATH="backup:${BACKUP_BUCKET}/${BACKUP_PREFIX}/${SITE_NAME}/${MODE}"
rclone copyto "$ENCRYPTED" "${REMOTE_PATH}/$(basename "$ENCRYPTED")"
rclone copyto "${ENCRYPTED}.sha256" "${REMOTE_PATH}/$(basename "$ENCRYPTED").sha256"

# Prune old IN-CONTAINER local backups only AFTER remote upload succeeded
docker compose -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" exec -T backend \
  find "$BACKUP_DIR_IN_CONTAINER" -type f -mtime +"$LOCAL_BACKUP_KEEP_DAYS" -delete || \
  echo "WARN: Failed to prune old in-container backups." >&2

if [ -n "${BACKUP_HEALTHCHECK_URL:-}" ]; then
  if ! curl -fsS -m 10 --retry 3 "$BACKUP_HEALTHCHECK_URL" >/dev/null; then
    echo "WARN: Dead-man's switch ping failed for $BACKUP_HEALTHCHECK_URL" >&2
  fi
fi

echo "Backup uploaded & verified: ${REMOTE_PATH}/$(basename "$ENCRYPTED")"
