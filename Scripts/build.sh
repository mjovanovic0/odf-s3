#!/bin/bash
# usage: build.sh [lab]. "lab" builds ODF S3 Lab, the experiment with another look.
# Builds the app into build/DerivedData and prints only errors and warnings from this repository.
set -euo pipefail
cd "$(dirname "$0")/.."
xcodegen generate >/dev/null
scheme="ODF S3"; [[ ${1:-} == lab ]] && scheme="ODF S3 Lab"
log=build/build.log
mkdir -p build
status=0
xcodebuild -project "ODF S3.xcodeproj" -scheme "$scheme" -configuration Debug -derivedDataPath build/DerivedData \
  -destination 'platform=macOS,arch=arm64' -allowProvisioningUpdates -skipPackagePluginValidation build >"$log" 2>&1 || status=$?
grep -E "^($PWD/[^:]+:[0-9]+:[0-9]+: )?(error|warning)|^\*\* BUILD" "$log" | grep -v "/build/" | sort -u || true
exit $status
