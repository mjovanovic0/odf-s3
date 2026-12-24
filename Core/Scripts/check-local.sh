#!/bin/bash
# Certificate, token and client certificate checks against throwaway servers on this Mac.
set -euo pipefail
core=$(cd "$(dirname "$0")/.." && pwd)
checks=${1:-$core/.build/debug/Checks}
dir=$(mktemp -d /tmp/odf-s3-local.XXXXXX)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$dir"' EXIT
cd "$dir"
{
  openssl req -x509 -newkey rsa:2048 -nodes -keyout self.key -out self.crt -days 30 -subj /CN=localhost \
    -addext subjectAltName=DNS:localhost
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 30 -subj "/CN=Local test CA" \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign
  issue() { # name, extensions; expects $1.key
    openssl req -new -key "$1.key" -out "$1.csr" -subj "/CN=$1"
    openssl x509 -req -in "$1.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -out "$1.crt" -days 30 -extfile <(echo "$2")
  }
  openssl genrsa -out server.key 2048
  issue server $'subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth'
  openssl genrsa -out rsa8.key 2048
  openssl rsa -in rsa8.key -traditional -out rsa1.key
  openssl ecparam -name prime256v1 -genkey -noout -out ec1.key
  openssl pkcs8 -topk8 -nocrypt -in ec1.key -out ec8.key
  for name in rsa8 rsa1 ec1 ec8; do issue $name extendedKeyUsage=clientAuth; done
} >/dev/null 2>&1
port=$((20000 + RANDOM % 20000))
python3 -I "$core/Scripts/local_server.py" $port self.crt self.key self.count &
python3 -I "$core/Scripts/local_server.py" $((port + 1)) server.crt server.key mtls.count ca.crt &
python3 -I "$core/Scripts/local_server.py" $((port + 2)) server.crt server.key token.count &
for p in $port $((port + 1)) $((port + 2)); do
  for _ in $(seq 50); do nc -z 127.0.0.1 $p 2>/dev/null && break; sleep 0.1; done
done
"$checks" local "$dir" $port
