#!/bin/zsh
# S-070: makes a self-signed code-signing identity, "BudgieMac Local Signing",
# so build.sh signs every build with the same identity when you have no Apple
# Development certificate. The Keychain lets an app read its sync token only
# while its signature matches; an ad-hoc signature changes with every build.
# The identity is for this Mac only: other Macs don't trust it, which doesn't
# matter for your own builds.
# Usage: tools/make-signing-identity.sh            (adds it to your login keychain)
#        KEYCHAIN=/path/x.keychain-db tools/make-signing-identity.sh   (another keychain, for testing)
set -eu
name="BudgieMac Local Signing"
keychain=${KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}
if security find-identity -p codesigning "$keychain" 2>/dev/null | grep -q "\"$name\""; then
  echo "\"$name\" is already in $keychain"
  exit 0
fi
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat > "$dir/cert.cnf" <<CNF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = $name
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$dir/key.pem" -out "$dir/cert.pem" -config "$dir/cert.cnf" 2>/dev/null
/usr/bin/openssl pkcs12 -export -inkey "$dir/key.pem" -in "$dir/cert.pem" -out "$dir/identity.p12" -passout pass:budgie -name "$name"
security import "$dir/identity.p12" -k "$keychain" -P budgie -T /usr/bin/codesign >/dev/null
echo "Added \"$name\" to $keychain. build.sh now signs with it."
