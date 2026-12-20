#!/bin/bash
# Run once. Makes a key that scripts/build-app.sh signs Deskhand with, so macOS keeps its permissions when you rebuild.
# It lives in its own keychain file, only on this Mac; your login keychain is not touched. Delete the folder to undo it.
# Any program running as you could use it to pass as Deskhand, so do not copy it anywhere.
set -euo pipefail
dir="${DESKHAND_KEYS:-$HOME/Library/Application Support/Deskhand/signing}"
[ -e "$dir/key.keychain-db" ] && { echo "There is already a key in $dir"; exit 0; }
mkdir -p "$dir"; chmod 700 "$dir"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
umask 077
pass=$(/usr/bin/openssl rand -hex 24)
cat > "$tmp/c.cnf" <<'C'
[req]
distinguished_name=dn
x509_extensions=ext
prompt=no
[dn]
CN=Deskhand on this Mac
[ext]
basicConstraints=critical,CA:false
keyUsage=critical,digitalSignature
extendedKeyUsage=critical,codeSigning
C
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 7300 -config "$tmp/c.cnf" -keyout "$tmp/k.pem" -out "$tmp/c.pem" 2> /dev/null
/usr/bin/openssl pkcs12 -export -inkey "$tmp/k.pem" -in "$tmp/c.pem" -out "$tmp/k.p12" -passout "pass:$pass" -name Deskhand
k="$tmp/key.keychain-db"
security create-keychain -p "$pass" "$k"
security set-keychain-settings "$k"
security import "$tmp/k.p12" -k "$k" -P "$pass" -T /usr/bin/codesign > /dev/null
security set-key-partition-list -S apple-tool:,apple: -s -k "$pass" "$k" > /dev/null
security lock-keychain "$k"
printf %s "$pass" > "$dir/pass"
/usr/bin/openssl x509 -in "$tmp/c.pem" -outform der | shasum | cut -d' ' -f1 > "$dir/id"
mv "$k" "$dir/key.keychain-db"
echo "Made a signing key in $dir"
