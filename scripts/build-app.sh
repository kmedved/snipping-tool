#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Snipping Tool"
EXECUTABLE_NAME="SnippingTool"
BUNDLE_ID="com.kmedved.SnippingTool"
INSTALL_DIR="/Applications"
APP_PATH="$INSTALL_DIR/$APP_NAME.app"
LEGACY_APP_PATH="$HOME/Applications/$APP_NAME.app"

DEV_DIR="$HOME/Library/Application Support/SnippingToolDev"
KEYCHAIN="$DEV_DIR/signing.keychain-db"
PASS_FILE="$DEV_DIR/keychain.pass"
SHA1_FILE="$DEV_DIR/cert.sha1"

CONFIG="release"
DO_LAUNCH=false
DO_QUIT=true

for arg in "$@"; do
    case "$arg" in
        --debug) CONFIG="debug" ;;
        --release) CONFIG="release" ;;
        --launch) DO_LAUNCH=true ;;
        --no-quit) DO_QUIT=false ;;
        *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
done

# Ensure local signing identity exists.
"$ROOT_DIR/scripts/setup-signing.sh"

PASS="$(cat "$PASS_FILE")"
PINNED_SHA1="$(tr -d '[:space:]' < "$SHA1_FILE")"

if [[ "$DO_QUIT" == true ]]; then
    if pgrep -x "$EXECUTABLE_NAME" >/dev/null 2>&1; then
        echo "Quitting running $APP_NAME..."
        osascript -e "tell application \"$APP_NAME\" to quit" 2>/dev/null || true
        sleep 0.4
        pkill -x "$EXECUTABLE_NAME" 2>/dev/null || true
        sleep 0.2
    fi
fi

echo "Building $EXECUTABLE_NAME ($CONFIG)..."
cd "$ROOT_DIR"
swift build -c "$CONFIG"
BIN_PATH="$(swift build -c "$CONFIG" --show-bin-path)/$EXECUTABLE_NAME"

if [[ ! -x "$BIN_PATH" ]]; then
    echo "ERROR: Built executable not found at $BIN_PATH" >&2
    exit 1
fi

ICON_CACHE="$ROOT_DIR/.build/AppIcon.icns"
if [[ ! -f "$ICON_CACHE" || "$ROOT_DIR/scripts/generate-icon.swift" -nt "$ICON_CACHE" ]]; then
    echo "Generating AppIcon.icns..."
    swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICON_CACHE"
fi

mkdir -p "$INSTALL_DIR"
STAGE_APP="$INSTALL_DIR/.$APP_NAME.staging.app"
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"

cp "$BIN_PATH" "$STAGE_APP/Contents/MacOS/$EXECUTABLE_NAME"
chmod +x "$STAGE_APP/Contents/MacOS/$EXECUTABLE_NAME"
cp "$ICON_CACHE" "$STAGE_APP/Contents/Resources/AppIcon.icns"

cat > "$STAGE_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$EXECUTABLE_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleURLName</key>
            <string>$BUNDLE_ID</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>snip</string>
            </array>
        </dict>
    </array>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Image</string>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.image</string>
            </array>
        </dict>
    </array>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Snipping Tool needs Screen Recording permission to freeze and capture regions, windows, and displays.</string>
</dict>
</plist>
EOF

# Sign the staged bundle with Hardened Runtime (--options runtime) and pinned SHA-1 identity.
security unlock-keychain -p "$PASS" "$KEYCHAIN"
echo "Signing with pinned identity $PINNED_SHA1 (--options runtime)..."
perl -e 'alarm 60; exec @ARGV' codesign \
    --force \
    --keychain "$KEYCHAIN" \
    -s "$PINNED_SHA1" \
    --options runtime \
    --timestamp=none \
    "$STAGE_APP"

# Verify signature integrity & designated requirement gate (must pin certificate hash, never cdhash).
codesign --verify --strict --verbose=2 "$STAGE_APP"
DR_OUTPUT="$(codesign -dr - "$STAGE_APP" 2>&1)"
echo "Designated requirement: $DR_OUTPUT"

if echo "$DR_OUTPUT" | grep -qi "cdhash"; then
    echo "ERROR: App was ad-hoc signed (cdhash detected)! TCC Screen Recording grants would break on rebuild." >&2
    exit 1
fi
if ! echo "$DR_OUTPUT" | grep -qi "$PINNED_SHA1"; then
    echo "ERROR: Designated requirement does not contain pinned SHA-1 $PINNED_SHA1!" >&2
    exit 1
fi

# Atomic recoverable replacement: keep previous bundle until the new bundle is in place.
BACKUP_APP="$INSTALL_DIR/.$APP_NAME.backup.$$.app"
rm -rf "$BACKUP_APP"
if [[ -d "$APP_PATH" ]]; then
    mv "$APP_PATH" "$BACKUP_APP"
fi
if mv "$STAGE_APP" "$APP_PATH"; then
    rm -rf "$BACKUP_APP"
else
    echo "ERROR: Failed to move staged bundle into $APP_PATH; restoring previous bundle." >&2
    if [[ -d "$BACKUP_APP" ]]; then
        mv "$BACKUP_APP" "$APP_PATH"
    fi
    exit 1
fi

# Remove stale ~/Applications copy ONLY if its CFBundleIdentifier matches our app.
if [[ -d "$LEGACY_APP_PATH" ]]; then
    LEGACY_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$LEGACY_APP_PATH/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "$LEGACY_ID" == "$BUNDLE_ID" ]]; then
        rm -rf "$LEGACY_APP_PATH"
    fi
fi
echo "Installed signed bundle: $APP_PATH"

if [[ "$DO_LAUNCH" == true ]]; then
    echo "Launching via LaunchServices..."
    open "$APP_PATH"
fi
