#!/usr/bin/env bash
set -euo pipefail

export TZ="${TZ:-Asia/Dhaka}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY_SCRIPT="$REPO_ROOT/scripts/deploy-dbbl.sh"

WORK_DIR="$(mktemp -d /tmp/dbbl-retention-dryrun-XXXXXX)"
MOCK_BIN="$WORK_DIR/bin"
BACKUP_DIR="$WORK_DIR/app/backups"
LEDGER_STUB="$WORK_DIR/app/data/ledger.db"
PASS_SMOKE="$WORK_DIR/passing-smoke.js"
PASS_INSPECT="$WORK_DIR/passing-inspect.sh"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$MOCK_BIN" "$WORK_DIR/app/data" "$BACKUP_DIR"
touch "$LEDGER_STUB"

cat << 'EOF' > "$WORK_DIR/app/docker-compose.yml"
services:
  dbbl-gateway:
    image: dbbl-nexus-gateway:latest
EOF

OLD_SNAPSHOT="$BACKUP_DIR/pre-deploy-20261115-010000.db"
RECENT_SNAPSHOT="$BACKUP_DIR/pre-deploy-20261204-010000.db"

touch "$OLD_SNAPSHOT" "$RECENT_SNAPSHOT"
touch -d "20 days ago" "$OLD_SNAPSHOT"
touch -d "1 day ago" "$RECENT_SNAPSHOT"

cat << 'EOF' > "$PASS_SMOKE"
console.log("[PASS] Smoke test succeeded");
process.exit(0);
EOF

cat << 'EOF' > "$PASS_INSPECT"
#!/usr/bin/env bash
echo "[PASS] Stack inspection succeeded"
exit 0
EOF
chmod +x "$PASS_INSPECT"

cat << 'EOF' > "$MOCK_BIN/sqlite3"
#!/usr/bin/env bash
SQL_CMD="${2:-}"

if echo "$SQL_CMD" | grep -qi "VACUUM INTO"; then
  SNAP_PATH="$(echo "$SQL_CMD" | sed -n "s/.*VACUUM INTO '\([^']*\)'.*/\1/p")"
  if [ -n "$SNAP_PATH" ]; then
    touch "$SNAP_PATH"
  fi
  exit 0
fi

if echo "$SQL_CMD" | grep -qi "PRAGMA integrity_check"; then
  echo "ok"
  exit 0
fi

exit 0
EOF
chmod +x "$MOCK_BIN/sqlite3"

cat << 'EOF' > "$MOCK_BIN/docker"
#!/usr/bin/env bash
case "$1" in
  image)
    exit 0
    ;;
  tag)
    exit 0
    ;;
  inspect)
    echo "healthy"
    exit 0
    ;;
  compose)
    shift
    if [ "$1" = "config" ] || [ "$1" = "up" ]; then
      exit 0
    fi
    ;;
esac
exit 0
EOF
chmod +x "$MOCK_BIN/docker"

cat << 'EOF' > "$MOCK_BIN/curl"
#!/usr/bin/env bash
echo '{"ok":true}'
exit 0
EOF
chmod +x "$MOCK_BIN/curl"

echo "[INFO] Running snapshot retention dry-run in $WORK_DIR (retention=14 days)..."
PATH="$MOCK_BIN:$PATH" \
DBBL_COMPOSE_DIR="$WORK_DIR/app" \
LEDGER_DB_PATH="$LEDGER_STUB" \
DBBL_BACKUP_DIR="$BACKUP_DIR" \
DBBL_BACKUP_RETENTION_DAYS="14" \
DBBL_DEPLOY_LOCK_FILE="$WORK_DIR/deploy.lock" \
DBBL_DIAG_DIR="$WORK_DIR/diag" \
SMOKE_BASE_URL="http://127.0.0.1:3000" \
SMOKE_TEST_SCRIPT="$PASS_SMOKE" \
INSPECT_STACK_SCRIPT="$PASS_INSPECT" \
HEALTH_WAIT_SECONDS=5 \
bash "$DEPLOY_SCRIPT" > "$WORK_DIR/deploy.out" 2> "$WORK_DIR/deploy.err"

echo "=== Remaining Snapshots in Backup Dir ==="
ls -la "$BACKUP_DIR"

if [ -e "$OLD_SNAPSHOT" ]; then
  echo "[FAIL] Expected old snapshot ($OLD_SNAPSHOT) to be removed, but it still exists." >&2
  exit 1
fi

if [ ! -e "$RECENT_SNAPSHOT" ]; then
  echo "[FAIL] Expected recent snapshot ($RECENT_SNAPSHOT) to remain, but it was removed." >&2
  exit 1
fi

echo "[PASS] Dry-run verified: old snapshot pruned and recent snapshot retained."
