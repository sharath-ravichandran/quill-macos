#!/bin/bash
# One-time: creates a self-signed code-signing certificate "Quill Local Signing" in your login
# keychain, so rebuilt copies of Quill keep their Accessibility permission.
set -euo pipefail
NAME="Quill Local Signing"
if security find-identity -p codesigning | grep -q "$NAME"; then echo "Already exists."; exit 0; fi
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/cfg" <<CFG
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $NAME
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CFG
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -config "$TMP/cfg"
openssl pkcs12 -export -legacy -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:quill 2>/dev/null \
  || openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" -out "$TMP/id.p12" -passout pass:quill
security import "$TMP/id.p12" -k ~/Library/Keychains/login.keychain-db -P quill -T /usr/bin/codesign
security add-trusted-cert -p codeSign -k ~/Library/Keychains/login.keychain-db "$TMP/cert.pem"
echo "Created '$NAME'. Rebuild with scripts/build_app.sh."
