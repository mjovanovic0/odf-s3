#!/bin/bash
# Runs the debug build against a stand-in S3 server with made-up data. Your saved connections aren't used.
# usage: demo.sh [--show CONNECTION [BUCKET [PREFIX]]] [--select KEY] [--filter TEXT] [--preview] [--panels] [--sheet NAME]
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d /tmp/odf-s3-demo.XXXXXX)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$dir"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$dir/key" -out "$dir/crt" -days 300 -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost 2>/dev/null
port=$((20000 + RANDOM % 20000))
python3 -I "$root/Core/Scripts/fake_s3.py" $port &
python3 -I "$root/Core/Scripts/fake_s3.py" $((port + 1)) "$dir/crt" "$dir/key" &
for _ in $(seq 100); do nc -z 127.0.0.1 $port 2>/dev/null && break; sleep 0.1; done
open -n -W --env ODF_S3_DEMO="$(IFS='|'; echo "--demo|$port${*:+|$*}")" "$root/build/DerivedData/Build/Products/Debug/ODF S3.app"
