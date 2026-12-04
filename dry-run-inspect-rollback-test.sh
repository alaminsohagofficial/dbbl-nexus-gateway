#!/usr/bin/env bash
set -euo pipefail

export TZ="${TZ:-Asia/Dhaka}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY_SCRIPT="$REPO_ROOT/scripts/deploy-dbbl.sh"

WORK_DIR="$(mktemp -d /tmp/dbbl-inspect-rollback-XXXXXX)"
MOCK_BIN="$WORK_DIR/bin"
ALERT_LOG="$WORK_DIR/alerts.log"
DOCKER_CALL_LOG="$WORK_DIR/docker-calls.log"
PASS_SMOKE="$WORK_DIR/passing-smoke.js"
FAIL_INSPECT="$WORK_DIR/failing-inspect.sh"
NOOP_BACKUP="$WORK_DIR/noop-backup.sh"

cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$MOCK_BIN" "$WORK_DIR/app"

cat << 'EOF' > "$WORK_DIR/app/docker-compose.yml"
services:
  dbbl-gateway:
    image: dbbl-nexus-gateway:latest
EOF

cat << 'EOF' > "$NOOP_BACKUP"
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$NOOP_BACKUP"

cat << 'EOF' > "$PASS_SMOKE"
console.log("[PASS] Health check -> 200");
console.log("[PASS] Checkout -> 200");
console.log("[PASS] Webhook signature rejection -> 401");
process.exit(0);
EOF

cat << 'EOF' > "$FAIL_INSPECT"
#!/usr/bin/env bash
echo "=== 4. SQLite WAL Mode & Ledger Health (/data/ledger.db) ==="
echo "journal_mode = delete"
echo "[ERROR] Expected SQLite journal_mode to be wal, got: delete" >&2
exit 1
EOF
chmod +x "$FAIL_INSPECT"

cat << EOF > "$MOCK_BIN/docker"
#!/usr/bin/env bash
echo "\$*" >> "$DOCKER_CALL_LOG"

case "\$1" in
  image)
    if [ "\$2" = "inspect" ]; then
      exit 0
    fi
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
    if [ "\$1" = "config" ]; then
      exit 0
    fi
    if [ "\$1" = "up" ]; then
      exit 0
    fi
    if [ "\$1" = "logs" ]; then
      echo "[mock container log] post-deploy stack check failed"
      exit 0
    fi
    ;;
esac
exit 0
EOF
chmod +x "$MOCK_BIN/docker"

cat << EOF > "$MOCK_BIN/curl"
#!/usr/bin/env bash
ARGS="\$*"
if echo "\$ARGS" | grep -q "/health"; then
  echo '{"ok":true}'
  exit 0
fi
if echo "\$ARGS" | grep -q -- "-X POST"; then
  echo "[\$(date -Iseconds)] \$ARGS" >> "$ALERT_LOG"
  exit 0
fi
exit 0
EOF
chmod +x "$MOCK_BIN/curl"

echo "[INFO] Running stack inspection rollback dry-run in $WORK_DIR..."
set +e
PATH="$MOCK_BIN:$PATH" \
DBBL_COMPOSE_DIR="$WORK_DIR/app" \
DBBL_BACKUP_SCRIPT="$NOOP_BACKUP" \
DBBL_DEPLOY_LOCK_FILE="$WORK_DIR/deploy.lock" \
DBBL_DIAG_DIR="$WORK_DIR/diag" \
SMOKE_BASE_URL="http://127.0.0.1:3000" \
SMOKE_TEST_SCRIPT="$PASS_SMOKE" \
INSPECT_STACK_SCRIPT="$FAIL_INSPECT" \
DBBL_ALERT_WEBHOOK_URL="https://hooks.slack.com/services/TEST/INSPECT/ROLLBACK" \
HEALTH_WAIT_SECONDS=5 \
bash "$DEPLOY_SCRIPT" > "$WORK_DIR/deploy.out" 2> "$WORK_DIR/deploy.err"
EXIT_CODE=$?
set -e

echo "=== Exit Code (expected 1) ==="
echo "$EXIT_CODE"

echo "=== Docker Invocations ==="
cat "$DOCKER_CALL_LOG"

echo "=== Captured Alert Calls ==="
cat "$ALERT_LOG"

echo "=== Stderr Output ==="
cat "$WORK_DIR/deploy.err"

if [ "$EXIT_CODE" -ne 1 ]; then
  echo "[FAIL] Expected exit code 1 after stack inspection failure, got $EXIT_CODE" >&2
  exit 1
fi

if ! grep -q "up -d --no-build dbbl-gateway" "$DOCKER_CALL_LOG"; then
  echo "[FAIL] Expected rollback compose command was not invoked" >&2
  exit 1
fi

if ! grep -q "post-deploy stack inspection failed" "$WORK_DIR/deploy.err"; then
  echo "[FAIL] Expected failure reason 'post-deploy stack inspection failed' in alert/error output" >&2
  exit 1
fi

if ! grep -q "hooks.slack.com/services/TEST/INSPECT/ROLLBACK" "$ALERT_LOG"; then
  echo "[FAIL] Expected alert webhook was not triggered" >&2
  exit 1
fi

echo "[PASS] Dry-run verified: stack inspection failure triggered alert and rollback command."
