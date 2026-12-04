#!/usr/bin/env bash
set -euo pipefail

export TZ="${TZ:-Asia/Dhaka}"

LOCK_FILE="${DBBL_DEPLOY_LOCK_FILE:-/tmp/dbbl-deploy.lock}"
LOCK_WAIT_SECONDS="${DBBL_DEPLOY_LOCK_WAIT_SECONDS:-0}"

mkdir -p "$(dirname "$LOCK_FILE")"
exec 9>"$LOCK_FILE"

if [ "$LOCK_WAIT_SECONDS" -gt 0 ]; then
  echo "[INFO] Acquiring deployment lock ($LOCK_FILE, timeout=${LOCK_WAIT_SECONDS}s)..."
  if ! flock -w "$LOCK_WAIT_SECONDS" 9; then
    echo "[ERROR] Timed out waiting for deployment lock: $LOCK_FILE" >&2
    exit 1
  fi
else
  if ! flock -n 9; then
    echo "[WARN] Another deployment is already running (lock held on $LOCK_FILE); exiting to avoid collision." >&2
    exit 1
  fi
fi

PROJECT_DIR="${DBBL_COMPOSE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
SMOKE_BASE_URL="${SMOKE_BASE_URL:-http://127.0.0.1:3000}"
SMOKE_CHANNEL="${SMOKE_CHANNEL:-ROCKET}"
SMOKE_AMOUNT_BDT="${SMOKE_AMOUNT_BDT:-100}"
SMOKE_TEST_SCRIPT="${SMOKE_TEST_SCRIPT:-./scripts/smoke-test-dbbl.js}"
INSPECT_STACK_SCRIPT="${INSPECT_STACK_SCRIPT:-./scripts/inspect-dbbl-stack.sh}"
HEALTH_WAIT_SECONDS="${HEALTH_WAIT_SECONDS:-60}"
ROLLBACK_TAG="dbbl-nexus-gateway:rollback-prev"
ALERT_WEBHOOK_URL="${DBBL_ALERT_WEBHOOK_URL:-}"
DIAG_DIR="${DBBL_DIAG_DIR:-/tmp/dbbl-deploy-diag}"

LEDGER_DB_PATH="${LEDGER_DB_PATH:-./data/ledger.db}"
BACKUP_DIR="${DBBL_BACKUP_DIR:-./backups}"
BACKUP_SCRIPT="${DBBL_BACKUP_SCRIPT:-./scripts/backup-dbbl-ledger.sh}"
BACKUP_RETENTION_DAYS="${DBBL_BACKUP_RETENTION_DAYS:-14}"

S3_BUCKET="${DBBL_S3_BUCKET:-}"
S3_PREFIX="${DBBL_S3_PREFIX:-dbbl-ledger/pre-deploy}"
S3_REGION="${DBBL_S3_REGION:-auto}"
S3_ENDPOINT="${DBBL_S3_ENDPOINT:-}"
S3_REQUIRED="${DBBL_S3_REQUIRED:-false}"

mkdir -p "$DIAG_DIR"
SMOKE_LOG="$DIAG_DIR/smoke-test.log"
COMPOSE_LOG="$DIAG_DIR/docker-compose.log"
GATEWAY_LOG="$DIAG_DIR/dbbl-gateway.log"
NGINX_LOG="$DIAG_DIR/nginx.log"

cd "$PROJECT_DIR"

send_alert() {
  local message="$1"
  echo "[ALERT] $message" >&2

  if [ -n "$ALERT_WEBHOOK_URL" ]; then
    curl -fsS -X POST -H "Content-Type: application/json"       -d "{\"text\":\"${message}\"}"       "$ALERT_WEBHOOK_URL" >/dev/null 2>&1 || true
  fi
}

rollback_gateway() {
  local reason="$1"
  send_alert "DBBL Gateway deploy failed (${reason}). Attempting rollback to previous image..."

  if docker image inspect "$ROLLBACK_TAG" >/dev/null 2>&1; then
    docker tag "$ROLLBACK_TAG" dbbl-nexus-gateway:latest
    docker compose up -d --no-build dbbl-gateway || true
    send_alert "DBBL Gateway rolled back to ${ROLLBACK_TAG} on $(hostname) at $(date -Iseconds)."
  else
    send_alert "DBBL Gateway rollback skipped: no ${ROLLBACK_TAG} image found on $(hostname)."
  fi
}

upload_snapshot_to_object_store() {
  local snapshot_file="$1"

  if [ -z "$S3_BUCKET" ]; then
    echo "[INFO] DBBL_S3_BUCKET not set; skipping off-host snapshot upload."
    return 0
  fi

  if [ ! -f "$snapshot_file" ]; then
    echo "[ERROR] Snapshot file not found for upload: $snapshot_file" >&2
    return 1
  fi

  if ! command -v aws >/dev/null 2>&1; then
    echo "[WARN] 'aws' CLI not found; cannot upload $snapshot_file to s3://${S3_BUCKET}" >&2
    [ "$S3_REQUIRED" = "true" ] && return 1
    return 0
  fi

  local base_name s3_key aws_args
  base_name="$(basename "$snapshot_file")"
  s3_key="s3://${S3_BUCKET%/}/${S3_PREFIX#/}/${base_name}"
  aws_args=(s3 cp "$snapshot_file" "$s3_key" --region "$S3_REGION" --only-show-errors)

  if [ -n "$S3_ENDPOINT" ]; then
    aws_args+=(--endpoint-url "$S3_ENDPOINT")
  fi

  echo "[INFO] Uploading verified snapshot to ${s3_key}..."
  if ! AWS_ACCESS_KEY_ID="${AWS_ACCESS_KEY_ID:-}" \
       AWS_SECRET_ACCESS_KEY="${AWS_SECRET_ACCESS_KEY:-}" \
       aws "${aws_args[@]}"; then
    echo "[ERROR] Failed to upload snapshot ${snapshot_file} to ${s3_key}" >&2
    [ "$S3_REQUIRED" = "true" ] && return 1
    return 0
  fi

  echo "[OK] Uploaded snapshot to ${s3_key}."
}

prune_old_snapshots() {
  if [ ! -d "$BACKUP_DIR" ]; then
    return 0
  fi

  local retention_days="$BACKUP_RETENTION_DAYS"
  if ! [[ "$retention_days" =~ ^[0-9]+$ ]]; then
    echo "[WARN] Invalid DBBL_BACKUP_RETENTION_DAYS='$retention_days'; skipping snapshot pruning." >&2
    return 0
  fi

  echo "[INFO] Pruning pre-deploy SQLite snapshots in $BACKUP_DIR older than ${retention_days} day(s)..."
  find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name "pre-deploy-*.db" -o -name "pre-deploy-*.db.gz" -o -name "pre-deploy-*.db.zst" \) \
    -mtime +"$retention_days" \
    -print -delete || true
}

run_predeploy_backup_check() {
  mkdir -p "$BACKUP_DIR"

  if [ -x "$BACKUP_SCRIPT" ]; then
    echo "[INFO] Running pre-deploy SQLite backup script ($BACKUP_SCRIPT)..."
    bash "$BACKUP_SCRIPT"
    prune_old_snapshots
    return 0
  fi

  if [ -f "$LEDGER_DB_PATH" ] && command -v sqlite3 >/dev/null 2>&1; then
    local ts snapshot_path integrity
    ts="$(date '+%Y%m%d-%H%M%S')"
    snapshot_path="$BACKUP_DIR/pre-deploy-${ts}.db"

    echo "[INFO] Creating pre-deploy SQLite snapshot at $snapshot_path..."
    sqlite3 "$LEDGER_DB_PATH" "VACUUM INTO '${snapshot_path}';"

    integrity="$(sqlite3 "$snapshot_path" "PRAGMA integrity_check;")"
    echo "[INFO] Snapshot integrity_check = $integrity"
    if [ "$integrity" != "ok" ]; then
      echo "[ERROR] SQLite backup integrity check failed: $integrity" >&2
      return 1
    fi

    upload_snapshot_to_object_store "$snapshot_path"
    prune_old_snapshots
  else
    echo "[WARN] Skipping pre-deploy SQLite snapshot (ledger not found at $LEDGER_DB_PATH or sqlite3 unavailable)."
  fi
}

echo "[INFO] Validating Docker Compose configuration..."
docker compose config --quiet

PREV_IMAGE_ID="$(docker inspect --format='{{.Image}}' dbbl-nexus-gateway 2>/dev/null || true)"
if [ -n "$PREV_IMAGE_ID" ]; then
  docker tag "$PREV_IMAGE_ID" "$ROLLBACK_TAG"
  echo "[INFO] Saved rollback image tag: $ROLLBACK_TAG ($PREV_IMAGE_ID)"
fi

echo "[INFO] Running pre-deploy SQLite ledger backup and integrity check..."
if ! run_predeploy_backup_check; then
  rollback_gateway "pre-deploy SQLite backup integrity check failed"
  exit 1
fi

echo "[INFO] Building and starting DBBL gateway stack..."
if ! docker compose up -d --build; then
  docker compose ps >"$COMPOSE_LOG" 2>&1 || true
  docker compose logs --tail=200 dbbl-gateway >"$GATEWAY_LOG" 2>&1 || true
  rollback_gateway "docker compose up failed"
  exit 1
fi

echo "[INFO] Waiting for dbbl-gateway container to report healthy (up to ${HEALTH_WAIT_SECONDS}s)..."
DEADLINE=$((SECONDS + HEALTH_WAIT_SECONDS))
HEALTHY=0

while [ "$SECONDS" -lt "$DEADLINE" ]; do
  STATUS="$(docker inspect --format='{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' dbbl-nexus-gateway 2>/dev/null || true)"
  if [ "$STATUS" = "healthy" ] || [ "$STATUS" = "running" ]; then
    if curl -fsS "${SMOKE_BASE_URL%/}/health" >/dev/null 2>&1; then
      HEALTHY=1
      break
    fi
  fi
  sleep 2
done

if [ "$HEALTHY" -ne 1 ]; then
  docker compose ps >"$COMPOSE_LOG" 2>&1 || true
  docker compose logs --tail=200 dbbl-gateway >"$GATEWAY_LOG" 2>&1 || true
  docker compose logs --tail=200 nginx >"$NGINX_LOG" 2>&1 || true
  docker compose logs --tail=50 dbbl-gateway >&2 || true
  rollback_gateway "health check timeout after ${HEALTH_WAIT_SECONDS}s"
  exit 1
fi

echo "[INFO] Running post-deploy smoke test against ${SMOKE_BASE_URL}..."
if ! SMOKE_BASE_URL="$SMOKE_BASE_URL" \
     SMOKE_CHANNEL="$SMOKE_CHANNEL" \
     SMOKE_AMOUNT_BDT="$SMOKE_AMOUNT_BDT" \
     node "$SMOKE_TEST_SCRIPT" >"$SMOKE_LOG" 2>&1; then
  docker compose ps >"$COMPOSE_LOG" 2>&1 || true
  docker compose logs --tail=200 dbbl-gateway >"$GATEWAY_LOG" 2>&1 || true
  docker compose logs --tail=200 nginx >"$NGINX_LOG" 2>&1 || true
  cat "$SMOKE_LOG" >&2 || true
  rollback_gateway "post-deploy smoke test failed"
  exit 1
fi

echo "[INFO] Running post-deploy stack inspection (PM2, Nginx, SQLite WAL)..."
if ! DBBL_COMPOSE_DIR="$PROJECT_DIR" bash "$INSPECT_STACK_SCRIPT"; then
  docker compose ps >"$COMPOSE_LOG" 2>&1 || true
  docker compose logs --tail=200 dbbl-gateway >"$GATEWAY_LOG" 2>&1 || true
  docker compose logs --tail=200 nginx >"$NGINX_LOG" 2>&1 || true
  rollback_gateway "post-deploy stack inspection failed"
  exit 1
fi

echo "[OK] Deployment, smoke tests, and stack inspection succeeded."
