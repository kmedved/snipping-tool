#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Snipping Tool"
EXECUTABLE_NAME="SnippingTool"
BUNDLE_ID="com.kmedved.SnippingTool"
LOCAL_APP="/Applications/$APP_NAME.app"

DO_BUILD=false
DO_LAUNCH=true
HOSTS=()

usage() {
    cat <<EOF
Usage: $(basename "$0") [--build] [--no-launch] <ssh-host> [ssh-host ...]

Deploys the signed /Applications/$APP_NAME.app bundle from this Mac to one or
more remote Macs over SSH. Because the same pinned code-signing certificate is
preserved, remote Macs retain their macOS Screen Recording permission across
future deploys.

Options:
  --build      Rebuild and sign locally via scripts/build-app.sh --release first
  --no-launch  Install on the remote Mac(s) without launching the app
  -h, --help   Show this help message

Examples:
  ./scripts/deploy.sh mac-mini
  ./scripts/deploy.sh --build mac-mini mac-studio
  ./scripts/deploy.sh user@other-mac.local
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --build) DO_BUILD=true; shift ;;
        --no-launch) DO_LAUNCH=false; shift ;;
        -h|--help) usage; exit 0 ;;
        --) shift; HOSTS+=("$@"); break ;;
        -*) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *) HOSTS+=("$1"); shift ;;
    esac
done

if [[ ${#HOSTS[@]} -eq 0 ]]; then
    usage >&2
    exit 1
fi

if [[ "$DO_BUILD" == true ]]; then
    "$ROOT_DIR/scripts/build-app.sh" --release
fi

if [[ ! -d "$LOCAL_APP" ]]; then
    echo "ERROR: $LOCAL_APP not found. Run ./scripts/build-app.sh --release first (or pass --build)." >&2
    exit 1
fi

echo "Verifying local bundle signature..."
codesign --verify --strict "$LOCAL_APP"

LOCAL_ARCHS="$(lipo -archs "$LOCAL_APP/Contents/MacOS/$EXECUTABLE_NAME")"

# Base64-encode the remote installer so SSH stdin remains dedicated to the tar
# stream and argument/quoting behavior is identical across zsh, bash, and fish.
REMOTE_SCRIPT_B64="$(base64 <<'REMOTE_SCRIPT' | tr -d '\n'
set -euo pipefail

APP_NAME="$1"
EXECUTABLE_NAME="$2"
BUNDLE_ID="$3"
DO_LAUNCH="$4"

DEST_APP="/Applications/$APP_NAME.app"
LEGACY_APP="$HOME/Applications/$APP_NAME.app"
STAGE_DIR="/Applications/.${APP_NAME}.deploy.$$"
BACKUP_APP="/Applications/.${APP_NAME}.backup.$$.app"

if [[ ! -w /Applications ]]; then
    echo "ERROR: /Applications is not writable by $(whoami) on $(hostname)." >&2
    exit 1
fi

cleanup() {
    rm -rf "$STAGE_DIR"
    if [[ ! -d "$DEST_APP" && -d "$BACKUP_APP" ]]; then
        mv "$BACKUP_APP" "$DEST_APP" 2>/dev/null || true
    fi
}
trap cleanup EXIT

mkdir -p "$STAGE_DIR"
tar -C "$STAGE_DIR" -xf -

STAGED_APP="$STAGE_DIR/$APP_NAME.app"
if [[ ! -d "$STAGED_APP" ]]; then
    echo "ERROR: Staged bundle missing after transfer." >&2
    exit 1
fi

codesign --verify --strict "$STAGED_APP"

if pgrep -x "$EXECUTABLE_NAME" >/dev/null 2>&1; then
    echo "  Quitting running $APP_NAME..."
    osascript -e "tell application \"$APP_NAME\" to quit" >/dev/null 2>&1 || true
    sleep 0.4
    pkill -x "$EXECUTABLE_NAME" >/dev/null 2>&1 || true
    sleep 0.2
fi

rm -rf "$BACKUP_APP"
if [[ -d "$DEST_APP" ]]; then
    mv "$DEST_APP" "$BACKUP_APP"
fi

if mv "$STAGED_APP" "$DEST_APP"; then
    rm -rf "$BACKUP_APP"
else
    echo "ERROR: Failed to swap bundle into $DEST_APP; restoring backup." >&2
    if [[ -d "$BACKUP_APP" ]]; then
        mv "$BACKUP_APP" "$DEST_APP"
    fi
    exit 1
fi

if [[ -d "$LEGACY_APP" ]]; then
    LEGACY_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$LEGACY_APP/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "$LEGACY_ID" == "$BUNDLE_ID" ]]; then
        rm -rf "$LEGACY_APP"
    fi
fi

echo "  Installed and verified: $DEST_APP"

if [[ "$DO_LAUNCH" == true ]]; then
    if open "$DEST_APP" </dev/null >/dev/null 2>&1; then
        sleep 1
        PID="$(pgrep -x "$EXECUTABLE_NAME" | head -n 1 || true)"
        echo "  Launched $APP_NAME${PID:+ (PID $PID)}."
    else
        echo "  Note: Could not launch GUI app (no active desktop session); open $DEST_APP locally."
    fi
fi
REMOTE_SCRIPT
)"

for host in "${HOSTS[@]}"; do
    echo ""
    echo "==> Deploying $APP_NAME.app to $host..."

    REMOTE_ARCH="$(ssh -n -o ConnectTimeout=8 "$host" 'uname -m')"
    if [[ " $LOCAL_ARCHS " != *" $REMOTE_ARCH "* ]]; then
        echo "ERROR: $host architecture is '$REMOTE_ARCH', but local bundle contains '$LOCAL_ARCHS'. Build from source on $host instead." >&2
        exit 1
    fi

    COPYFILE_DISABLE=1 tar -C /Applications -cf - "$APP_NAME.app" | \
        ssh -o ConnectTimeout=8 "$host" \
        "bash -euo pipefail -c 'eval \"\$(printf %s $REMOTE_SCRIPT_B64 | base64 -d)\"' _ '$APP_NAME' '$EXECUTABLE_NAME' '$BUNDLE_ID' '$DO_LAUNCH'"
done

echo ""
echo "Deploy complete."
