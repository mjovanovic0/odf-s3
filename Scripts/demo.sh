#!/bin/bash
# Runs the debug build against a stand-in S3 server and OpenShift API with made-up data. Your saved connections aren't used.
# With ODF_S3_APP="ODF S3 Lab", it runs the Lab.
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
python3 -I "$root/Core/Scripts/fake_kube.py" $((port + 2)) $port >/dev/null &
python3 -I "$root/Core/Scripts/fake_kube.py" $((port + 3)) $port "$dir/crt" "$dir/key" >/dev/null &
"$root/Core/Scripts/demo_kubeconfig.sh" $((port + 2)) >"$dir/kubeconfig"
for p in $port $((port + 2)); do
  for _ in $(seq 100); do nc -z 127.0.0.1 $p 2>/dev/null && break; sleep 0.1; done
done
open -n -W --env ODF_S3_DEMO="$(IFS='|'; echo "--demo|$port|--kubeconfig|$dir/kubeconfig${*:+|$*}")" "$root/build/DerivedData/Build/Products/Debug/${ODF_S3_APP:-ODF S3}.app" --args -ApplePersistenceIgnoreState YES
