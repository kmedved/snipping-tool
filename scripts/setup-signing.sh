#!/usr/bin/env bash
set -euo pipefail

# One-time idempotent creation of a local self-signed code-signing identity
# in a dedicated keychain outside the git repository so macOS TCC Screen Recording
# permission persists across rebuilds.

DEV_DIR="$HOME/Library/Application Support/SnippingToolDev"
KEYCHAIN="$DEV_DIR/signing.keychain-db"
PASS_FILE="$DEV_DIR/keychain.pass"
SHA1_FILE="$DEV_DIR/cert.sha1"
CERT_CN="Snipping Tool Local Dev"
OPENSSL="/usr/bin/openssl"

mkdir -p "$DEV_DIR"
chmod 700 "$DEV_DIR"

if [[ -f "$KEYCHAIN" && -f "$PASS_FILE" && -f "$SHA1_FILE" ]]; then
    SHA1="$(tr -d '[:space:]' < "$SHA1_FILE")"
    echo "Existing signing identity found: SHA-1=$SHA1 ($KEYCHAIN)"
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS="$("$OPENSSL" rand -hex 24)"
printf '%s' "$PASS" > "$PASS_FILE"
chmod 600 "$PASS_FILE"

echo "Generating local self-signed code-signing certificate with $OPENSSL..."
"$OPENSSL" req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_DIR/key.pem" \
    -out "$TMP_DIR/cert.pem" \
    -days 3650 \
    -subj "/CN=$CERT_CN" \
    -addext "basicConstraints=critical,CA:FALSE" \
    -addext "keyUsage=critical,digitalSignature" \
    -addext "extendedKeyUsage=codeSigning" \
    2>/dev/null

SHA1="$("$OPENSSL" x509 -in "$TMP_DIR/cert.pem" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g' | tr '[:upper:]' '[:lower:]')"
if [[ -z "$SHA1" || ${#SHA1} -ne 40 ]]; then
    echo "ERROR: Failed to extract 40-char SHA-1 fingerprint (got '$SHA1')" >&2
    exit 1
fi

"$OPENSSL" pkcs12 -export \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -out "$TMP_DIR/identity.p12" \
    -passout "pass:$PASS"

rm -f "$KEYCHAIN"
security create-keychain -p "$PASS" "$KEYCHAIN"
# No -t flag => keychain never auto-locks on idle.
security set-keychain-settings "$KEYCHAIN"
security unlock-keychain -p "$PASS" "$KEYCHAIN"

security import "$TMP_DIR/identity.p12" \
    -k "$KEYCHAIN" \
    -P "$PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security

echo "Setting key partition list (60s watchdog)..."
if ! perl -e 'alarm 60; exec @ARGV' security set-key-partition-list \
    -S apple-tool:,apple:,codesign: -s -k "$PASS" "$KEYCHAIN" >/dev/null 2>&1; then
    echo "WARNING: set-key-partition-list did not succeed cleanly; testing codesign will verify non-interactive access." >&2
fi

printf '%s\n' "$SHA1" > "$SHA1_FILE"
chmod 600 "$SHA1_FILE"

echo "Created local signing identity:"
echo "  Keychain: $KEYCHAIN"
echo "  SHA-1:    $SHA1"
echo "  Note: temporary .pem/.key/.p12 files were deleted."
