#!/bin/bash
# Checks the Finder location with the real system and a stand-in S3 server. Build first.
# Adds the connections "finder-test" and "finder-test-wrong" to the Keychain to the location in Finder, and removes them at the end.
# Your own buckets are in the same location. The script only touches the bucket named below, which the stand-in server has.
set -uo pipefail
# Shells that some tools start can't download cloud files. This switches it on for the script and all it starts.
[[ ${1:-} == run ]] || exec python3 -I -c 'import ctypes, os, sys; ctypes.CDLL(None).setiopolicy_np(3, 0, 2); os.execv(sys.argv[1], [sys.argv[1], "run"])' "$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
root=$(cd "$(dirname "$0")/.." && pwd)
app="$root/build/DerivedData/Build/Products/Debug/ODF S3.app"
dir=$(mktemp -d /tmp/odf-s3-finder.XXXXXX)
bucket=odf-s3-finder-check
port=$((20000 + RANDOM % 20000)) failed=0
place="$HOME/Library/CloudStorage/ODFS3-Buckets/Other/$bucket"
connect() { rm -f "$dir/out"; open -n -W --env ODF_S3_FINDER_TEST="$1" --stdout "$dir/out" --stderr "$dir/err" "$app" --args -ApplePersistenceIgnoreState YES; cat "$dir/out"; }
trap 'connect remove; kill $(jobs -p) 2>/dev/null; rm -rf "$dir"' EXIT
python3 -I "$root/Core/Scripts/fake_s3.py" $port >/dev/null 2>&1 &
for _ in $(seq 100); do nc -z 127.0.0.1 $port 2>/dev/null && break; sleep 0.1; done

s3() { curl -s -m 5 -H "Authorization: Credential=demo/x" "$@"; }
get() { s3 -f "http://localhost:$port/$bucket/$1"; }
put() { s3 -o /dev/null -X PUT --data-binary "$2" "http://localhost:$port/$bucket/$1"; }
drop() { s3 -o /dev/null -X DELETE "http://localhost:$port/$bucket/$1"; }
check() { # name, seconds, condition
  local end=$((SECONDS + $2))
  until eval "$3" >/dev/null 2>&1; do
    if ((SECONDS >= end)); then echo "FAIL  $1"; failed=1; return; fi
    sleep 0.3
  done
  echo "PASS  $1"
}

put a.txt one; put folder/b.txt two; put folder/c.txt three
connect "$port|$bucket"
check "Shows the bucket" 20 '[[ $(ls "$place") == *a.txt*folder* ]]'
check "Downloads a file when it is opened" 10 '[[ $(cat "$place/folder/b.txt") == two ]]'
check "Nothing goes beside the buckets" 1 '! (echo x > "$(dirname "$place")/odf-s3-finder-check.txt")'
# macOS lets a program write beside the clusters. Finder itself refuses it, which a script can't see.
stray="$HOME/Library/CloudStorage/ODFS3-Buckets/odf-s3-finder-check.txt"
echo x > "$stray"; sleep 2
check "A file beside the clusters does not reach S3" 1 '[[ -e "$stray" ]] && ! get odf-s3-finder-check.txt'
rm -f "$stray"
check "Uploads a new file" 20 'echo -n new > "$place/new.txt"'
check "The new file is in S3" 15 '[[ $(get new.txt) == new ]]'
check "Uploads a changed file" 5 'echo -n changed > "$place/a.txt"'
check "The change is in S3" 15 '[[ $(get a.txt) == changed ]]'
mv "$place/new.txt" "$place/folder/moved.txt"
check "Moves a file" 15 '[[ $(get folder/moved.txt) == new ]] && ! get new.txt'
mv "$place/folder" "$place/renamed"
check "Renames a folder" 15 '[[ $(get renamed/b.txt) == two && $(get renamed/moved.txt) == new ]] && ! get folder/b.txt'
mkdir "$place/made"
check "Creates a folder" 15 'get made/'
rm "$place/renamed/c.txt"
check "Deletes a file" 15 '! get renamed/c.txt && get renamed/b.txt'
rm -r "$place/renamed"
check "Deletes a folder" 15 '! get renamed/b.txt && ! get renamed/moved.txt && get a.txt'
put server.txt fresh; put a.txt "from the server"; drop made/
open -g "$place"  # An open folder is read again.
check "Finds changes from the server" 60 '[[ -e "$place/server.txt" && ! -e "$place/made" && $(cat "$place/a.txt") == "from the server" ]]'

# One bucket with rejected keys puts a button on the location, and must not stop the others.
connect "$port|$bucket-wrong|wrong"
ls "$place-wrong" >/dev/null 2>&1 &
check "Asks for a decision when keys are rejected" 20 'fileproviderctl dump net.jovanovich.odf-s3.finder | grep -q "needs-auth: *yes"'
put late.txt late
check "The other bucket still uploads" 20 '(echo -n still > "$place/still.txt") && sleep 1 && [[ $(get still.txt) == still ]]'
check "The other bucket still shows changes" 60 '[[ $(cat "$place/late.txt") == late ]]'
exit $failed
