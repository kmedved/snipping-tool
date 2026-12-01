#!/usr/bin/env bash
set -euo pipefail

APP_PATH="/Applications/Snipping Tool.app"
OUT_PARENT="${1:-$HOME/Library/Caches/SnippingToolSelfTest}"

if [[ ! -d "$APP_PATH" ]]; then
    echo "ERROR: $APP_PATH does not exist. Run ./scripts/build-app.sh first." >&2
    exit 1
fi

# Create a fresh run subdirectory inside OUT_PARENT without ever deleting a caller-supplied directory.
mkdir -p "$OUT_PARENT"
RUN_DIR="$(mktemp -d "$OUT_PARENT/run-XXXXXXXX")"
LOG_FILE="$RUN_DIR/selftest.log"
REPORT_FILE="$RUN_DIR/result.json"

echo "Running in-app self-test via LaunchServices (30s timeout)..."
echo "Output directory: $RUN_DIR"
perl -e 'alarm 30; exec @ARGV' \
    open -n -W -g \
    --stdout "$LOG_FILE" \
    --stderr "$LOG_FILE" \
    "$APP_PATH" \
    --args --self-test --out "$RUN_DIR"

# Keep a convenient `latest` symlink alongside the timestamped run directory.
ln -sfn "$RUN_DIR" "$OUT_PARENT/latest"

echo "--- Self-Test Log ---"
cat "$LOG_FILE" || true
echo "--- Self-Test Report ($REPORT_FILE) ---"
if [[ -f "$REPORT_FILE" ]]; then
    cat "$REPORT_FILE"
    echo ""
    if grep -q '"status" : "passed"' "$REPORT_FILE"; then
        exit 0
    elif grep -q '"status" : "needs_permission"' "$REPORT_FILE"; then
        exit 2
    else
        exit 1
    fi
else
    echo "ERROR: No result.json produced." >&2
    exit 1
fi
