#!/usr/bin/env bash
set -euo pipefail

APP_PATH="/Applications/Snipping Tool.app"
OUT_DIR="${1:-$HOME/Library/Caches/SnippingToolSelfTest}"
LOG_FILE="$OUT_DIR/selftest.log"
REPORT_FILE="$OUT_DIR/result.json"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

if [[ ! -d "$APP_PATH" ]]; then
    echo "ERROR: $APP_PATH does not exist. Run ./scripts/build-app.sh first." >&2
    exit 1
fi

echo "Running in-app self-test via LaunchServices (30s timeout)..."
perl -e 'alarm 30; exec @ARGV' \
    open -n -W -g \
    --stdout "$LOG_FILE" \
    --stderr "$LOG_FILE" \
    "$APP_PATH" \
    --args --self-test --out "$OUT_DIR"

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
