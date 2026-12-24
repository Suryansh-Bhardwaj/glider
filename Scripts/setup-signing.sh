#!/usr/bin/env bash
set -euo pipefail

# Creates a reusable self-signed local code-signing certificate named "GliderDev"
# in the user's login keychain so macOS TCC / Accessibility / Microphone permissions
# stay pinned across Glider rebuilds instead of breaking on ad-hoc signature changes.

CERT_NAME="${1:-GliderDev}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
OPENSSL_BIN="/usr/bin/openssl"
if [[ ! -x "$OPENSSL_BIN" ]]; then
  OPENSSL_BIN="openssl"
fi

if security find-certificate -c "$CERT_NAME" "$KEYCHAIN" >/dev/null 2>&1; then
  echo "Code-signing certificate '$CERT_NAME' already exists in login keychain."
  exit 0
fi

TMP_DIR="$(mktemp -d /tmp/glider-cert.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "$TMP_DIR/cert.cnf" << EOF_CNF
[ req ]
default_bits       = 2048
distinguished_name = req_distinguished_name
x509_extensions    = v3_codesign
prompt             = no

[ req_distinguished_name ]
CN = ${CERT_NAME}

[ v3_codesign ]
keyUsage               = critical, digitalSignature
extendedKeyUsage       = critical, codeSigning
basicConstraints       = critical, CA:false
subjectKeyIdentifier   = hash
EOF_CNF

"$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP_DIR/key.pem" \
  -out "$TMP_DIR/cert.pem" \
  -days 3650 \
  -config "$TMP_DIR/cert.cnf" \
  -extensions v3_codesign 2>/dev/null

"$OPENSSL_BIN" pkcs12 -export \
  -inkey "$TMP_DIR/key.pem" \
  -in "$TMP_DIR/cert.pem" \
  -out "$TMP_DIR/cert.p12" \
  -passout pass:gliderdev-local 2>/dev/null

security import "$TMP_DIR/cert.p12" \
  -k "$KEYCHAIN" \
  -P "gliderdev-local" \
  -T /usr/bin/codesign \
  -T /usr/bin/security >/dev/null

# Mark trusted for code signing in the login keychain (may prompt once for Touch ID/password).
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem" 2>/dev/null || true

echo "Created and imported stable local code-signing identity '$CERT_NAME' into login keychain."
