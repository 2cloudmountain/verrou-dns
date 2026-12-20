#!/bin/sh
# Regenerates the self-signed TLS test certificate for `dns.test.invalid`
# (test only, not a secret). Run from this directory.
#
# macOS (Security framework) only accepts a TLS server certificate that has
# extendedKeyUsage=serverAuth and a validity of 825 days or fewer, so this
# fixture expires: rerun this script when the TLS tests start failing.
set -eu
ext=$(mktemp)
csr=$(mktemp)
trap 'rm -f "$ext" "$csr"' EXIT
printf '%s\n' '[v3]' \
  'subjectAltName=DNS:dns.test.invalid' \
  'subjectKeyIdentifier=hash' \
  'basicConstraints=critical,CA:TRUE' \
  'extendedKeyUsage=serverAuth' > "$ext"
openssl ecparam -name prime256v1 -genkey -noout -out key.pem
openssl req -new -key key.pem -subj /CN=dns.test.invalid -out "$csr"
openssl x509 -req -in "$csr" -signkey key.pem -days 825 \
  -extfile "$ext" -extensions v3 -out cert.pem
