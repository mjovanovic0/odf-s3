#!/bin/bash
# Browsing checks against a stand-in S3 server on this Mac, with and without TLS.
set -euo pipefail
core=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d /tmp/odf-s3-browse.XXXXXX)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$dir"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$dir/key" -out "$dir/crt" -days 30 -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost 2>/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$dir/oldkey" -out "$dir/old" -not_before 20250101000000Z -not_after 20260101000000Z \
  -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>/dev/null
port=$((20000 + RANDOM % 20000))
python3 -I "$core/Scripts/fake_s3.py" $port &
python3 -I "$core/Scripts/fake_s3.py" $((port + 1)) "$dir/crt" "$dir/key" &
python3 -I "$core/Scripts/fake_s3.py" $((port + 2)) "$dir/old" "$dir/oldkey" &
for p in $port $((port + 1)) $((port + 2)); do
  for _ in $(seq 100); do nc -z 127.0.0.1 $p 2>/dev/null && break; sleep 0.1; done
done
"${1:-$core/.build/debug/Checks}" browse $port
