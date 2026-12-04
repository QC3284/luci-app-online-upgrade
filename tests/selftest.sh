#!/usr/bin/env bash
# Contract tests for the three-step online-upgrade flow.
# Run: bash tests/selftest.sh
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/root/usr/bin/online-upgrade.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/run"

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "ok - $1"; }
fail() { FAIL=$((FAIL + 1)); echo "not ok - $1"; }
eq() {
  if [ "$1" = "$2" ]; then pass "$3"; else fail "$3 (got [$1] want [$2])"; fi
}
json_get() {
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
    for key in sys.argv[2].split("."):
        d = d[key]
    if isinstance(d, bool):
        print("true" if d else "false")
    else:
        print(d)
except Exception:
    print("__ERR__")
PY
}

cat > "$TMP/bin/curl" <<'EOF'
#!/bin/sh
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$out" ] || exit 2
cp "$CURL_SOURCE" "$out"
EOF
chmod +x "$TMP/bin/curl"

cat > "$TMP/bin/sysupgrade" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$SYSUPGRADE_LOG"
exit 0
EOF
chmod +x "$TMP/bin/sysupgrade"

cat > "$TMP/bin/jsonfilter" <<'EOF'
#!/usr/bin/env python3
import json, sys

path = None
expr = None
args = sys.argv[1:]
while args:
    arg = args.pop(0)
    if arg == "-i":
        path = args.pop(0)
    elif arg == "-e":
        expr = args.pop(0)

data = json.load(open(path)) if path else json.load(sys.stdin)
key = (expr or "").strip()
if key.startswith("@."):
    key = key[2:]
value = data
for part in key.split("."):
    if not isinstance(value, dict) or part not in value:
        print("")
        sys.exit(0)
    value = value[part]
if isinstance(value, bool):
    print("true" if value else "false")
elif value is None:
    print("")
else:
    print(value)
EOF
chmod +x "$TMP/bin/jsonfilter"

printf 'firmware-content\n' > "$TMP/fw.bin"
FW_SHA=$(sha256sum "$TMP/fw.bin" | cut -d' ' -f1)
FW_SIZE=$(stat -c%s "$TMP/fw.bin")
DEVICE=test-device
RUN_ID=200
TAG="$DEVICE-202601020304-$RUN_ID"
URL="https://github.com/o/r/releases/download/$TAG/fw.bin"

write_manifest() {
  python3 - "$TMP/manifest.json" "$1" "$2" "$3" "$4" "$5" "$6" <<'PY'
import json, sys
path, device, tag, run_id, sha, size, url = sys.argv[1:]
json.dump({"schema": 1, "device": device, "tag": tag, "run_id": int(run_id),
           "build_ts": tag.split("-")[-2], "image": "fw.bin", "url": url,
           "sha256": sha, "size": int(size)}, open(path, "w"))
PY
}
write_manifest "$DEVICE" "$TAG" "$RUN_ID" "$FW_SHA" "$FW_SIZE" "$URL"

BUILD_INFO="$TMP/build-info"
run() {
  OUT=$(env \
    ONLINE_UPGRADE_DEVICE="$DEVICE" \
    ONLINE_UPGRADE_BUILD_INFO="$BUILD_INFO" \
    ONLINE_UPGRADE_TMP="$TMP/run" \
    ONLINE_UPGRADE_MANIFEST="$TMP/manifest.json" \
    ONLINE_UPGRADE_CURL="$TMP/bin/curl" \
    ONLINE_UPGRADE_SYSUPGRADE="$TMP/bin/sysupgrade" \
    ONLINE_UPGRADE_FLASH_DELAY=0 \
    ONLINE_UPGRADE_REPO=o/r \
    PATH="$TMP/bin:$PATH" \
    CURL_SOURCE="$TMP/fw.bin" \
    SYSUPGRADE_LOG="$TMP/sysupgrade.log" \
    sh "$SCRIPT" "$@" 2>"$TMP/stderr")
  RC=$?
}

# check: newer run_id
printf '%s %s %s\n' "$DEVICE" 20260101000000 100 > "$BUILD_INFO"
run check
eq "$RC" 0 'check exits 0'
eq "$(json_get "$OUT" ok)" true 'check returns ok=true'
eq "$(json_get "$OUT" update)" true 'check detects newer run_id'
eq "$(json_get "$OUT" latest.tag)" "$TAG" 'check exposes latest tag'

# check: same run_id is latest even when tag time is later
printf '%s %s %s\n' "$DEVICE" 202601020304 200 > "$BUILD_INFO"
run check
eq "$(json_get "$OUT" update)" false 'same run_id is not an update'

# check: older run_id is latest
printf '%s %s %s\n' "$DEVICE" 202601030000 300 > "$BUILD_INFO"
run check
eq "$(json_get "$OUT" update)" false 'older manifest is not an update'

# check: fallback compares 14-digit build-info timestamp at minute precision
printf '%s %s initial\n' "$DEVICE" 20260101000000 > "$BUILD_INFO"
run check
eq "$(json_get "$OUT" update)" true 'timestamp fallback detects newer build'
printf '%s %s initial\n' "$DEVICE" 20260103000000 > "$BUILD_INFO"
run check
eq "$(json_get "$OUT" update)" false 'timestamp fallback handles 14-digit local time'

# check: malformed build timestamp fails closed
printf '%s %s 100\n' "$DEVICE" 20260101 > "$BUILD_INFO"
run check
eq "$(json_get "$OUT" code)" 3 'short build timestamp is rejected'

# check: missing build-info fails closed
rm -f "$BUILD_INFO"
run check
eq "$RC" 0 'missing build-info still returns JSON'
eq "$(json_get "$OUT" code)" 3 'missing build-info uses code 3'
eq "$(json_get "$OUT" update)" false 'missing build-info does not claim update'
printf '%s %s %s\n' "$DEVICE" 20260101000000 100 > "$BUILD_INFO"

# check: wrong device is rejected
python3 - "$TMP/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["device"] = "other-device"
json.dump(d, open(p, "w"))
PY
run check
eq "$(json_get "$OUT" code)" 2 'wrong device is rejected'

# check: tag injection is rejected and not executed
TAG='test-device-202601020304-200$(touch '"$TMP"'/pwned)'
URL="https://github.com/o/r/releases/download/$TAG/fw.bin"
write_manifest "$DEVICE" "$TAG" "$RUN_ID" "$FW_SHA" "$FW_SIZE" "$URL"
run check
eq "$(json_get "$OUT" code)" 2 'unsafe tag is rejected'
if [ -e "$TMP/pwned" ]; then fail 'unsafe tag was executed'; else pass 'unsafe tag was not executed'; fi

# check: malformed sha256 and URL are rejected
write_manifest "$DEVICE" "$TAG" "$RUN_ID" zz "$FW_SIZE" "$URL"
run check
eq "$(json_get "$OUT" code)" 2 'malformed sha256 is rejected'
URL='https://example.com/fw.bin'
write_manifest "$DEVICE" "$TAG" "$RUN_ID" "$FW_SHA" "$FW_SIZE" "$URL"
run check
eq "$(json_get "$OUT" code)" 2 'non-GitHub URL is rejected'

# restore a valid manifest
TAG="$DEVICE-202601020304-$RUN_ID"
URL="https://github.com/o/r/releases/download/$TAG/fw.bin"
write_manifest "$DEVICE" "$TAG" "$RUN_ID" "$FW_SHA" "$FW_SIZE" "$URL"
printf '%s %s %s\n' "$DEVICE" 20260101000000 100 > "$BUILD_INFO"

# progress before download
run progress
eq "$RC" 0 'progress returns JSON'
eq "$(json_get "$OUT" state)" idle 'initial state is idle'

# download: mock curl copies fixture, sysupgrade -T is mocked
rm -rf "$TMP/run"; mkdir -p "$TMP/run"
: > "$TMP/sysupgrade.log"
run download
eq "$RC" 0 'download exits 0'
if [ -f "$TMP/run/firmware.bin" ]; then pass 'download wrote firmware.bin'; else fail 'download did not write firmware.bin'; fi
run progress
eq "$(json_get "$OUT" state)" done 'download leaves state done'
eq "$(json_get "$OUT" percent)" 100 'done progress is 100 percent'
grep -q -- '-T' "$TMP/sysupgrade.log" || fail 'download should run sysupgrade -T'

# download lock is exclusive
mkdir -p "$TMP/run/online-upgrade.download.lock"
run download
if [ "$RC" -ne 0 ]; then pass 'second download is rejected'; else fail 'second download should fail'; fi
rmdir "$TMP/run/online-upgrade.download.lock"

# flash: keep config (no -n) and fork sysupgrade
: > "$TMP/sysupgrade.log"
run flash --keep
eq "$RC" 0 'flash --keep exits 0'
sleep 1
grep -q "$TMP/run/firmware.bin" "$TMP/sysupgrade.log" || fail 'flash did not pass firmware path'
if grep -q -- '-n' "$TMP/sysupgrade.log"; then fail 'flash --keep passed -n'; else pass 'flash --keep did not pass -n'; fi

# flash: no-keep passes -n
: > "$TMP/sysupgrade.log"
run flash --no-keep
eq "$RC" 0 'flash --no-keep exits 0'
sleep 1
grep -q -- '-n' "$TMP/sysupgrade.log" || fail 'flash --no-keep did not pass -n'

# flash: missing firmware is rejected
rm -f "$TMP/run/firmware.bin"
run flash --keep
if [ "$RC" -ne 0 ]; then pass 'flash without firmware is rejected'; else fail 'flash without firmware should fail'; fi

# ACL: the UI only needs our script; do not grant a general-purpose shell.
if grep -q '"/bin/sh"' "$ROOT/root/usr/share/rpcd/acl.d/luci-app-online-upgrade.json"; then
  fail 'ACL must not grant /bin/sh exec'
else
  pass 'ACL does not grant /bin/sh exec'
fi

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
