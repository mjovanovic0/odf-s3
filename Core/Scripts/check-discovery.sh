#!/bin/bash
# Discovery checks against a stand-in OpenShift API on this Mac.
set -euo pipefail
core=$(cd "$(dirname "$0")/.." && pwd)
dir=$(mktemp -d /tmp/odf-s3-discovery.XXXXXX)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$dir"' EXIT
port=$((20000 + RANDOM % 20000))
python3 -I "$core/Scripts/fake_kube.py" $port $((port + 1)) >"$dir/requests" &
for _ in $(seq 100); do nc -z 127.0.0.1 $port 2>/dev/null && break; sleep 0.1; done
"$core/.build/debug/Checks" discover-local $port "$dir/requests"
