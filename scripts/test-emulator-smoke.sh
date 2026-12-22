#!/usr/bin/env bash
set -euo pipefail

# Exercise the real smoke script and cache in a throwaway repo with no device.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temporary_root="$(mktemp -d /tmp/codex-smoke-test.XXXXXX)"
trap 'find "$temporary_root" -depth -delete' EXIT
cd "$temporary_root"
git init --quiet
apk_dir=flutter_app/build/app/outputs/flutter-apk
mkdir -p scripts sdk/platform-tools "$apk_dir"
cp "$ROOT_DIR"/scripts/{emulator-smoke,android-sdk,workflow-lib}.sh scripts/
touch "$apk_dir"/app-{debug,release}.apk
export ANDROID_HOME="$PWD/sdk" ANDROID_SDK_ROOT="$PWD/sdk"
export PATH="$ANDROID_HOME/platform-tools:$PATH"
export CODEX_WORKFLOW_CACHE_DIR="$PWD/cache" CODEX_EMULATOR_SETTLE_SECONDS=0
unset CODEX_KEEP_EMULATOR CODEX_WORKFLOW_NO_CACHE CODEX_SMOKE_PACKAGE
unset CODEX_EMULATOR_MIN_SHORT_EDGE CODEX_EMULATOR_MIN_LONG_EDGE
unset SERIAL_RESULT LAUNCH_RESULT STOP_RESULT

cat > scripts/android-emulator.sh <<'EOF'
#!/usr/bin/env bash
echo "$1" >> calls
case "$1" in
    serial) echo emulator-test; exit "${SERIAL_RESULT:-0}" ;;
    stop) exit "${STOP_RESULT:-0}" ;;
    *) exit 2 ;;
esac
EOF
cat > sdk/platform-tools/adb <<'EOF'
#!/usr/bin/env bash
[[ "$1 $2" == "-s emulator-test" ]] || exit 2
shift 2
case "$*" in
    "shell cat /data/local/tmp/agent-apk.sha256") sha256sum < /dev/null | awk '{print $1}' ;;
    "shell pm path "*) echo package:base.apk ;;
    "shell pidof "*) echo 4321 ;;
    "shell dumpsys activity activities") echo topResumedActivity=top.asdb.agent/.MainActivity ;;
    "pull "*) echo '<node package="top.asdb.agent"/>' > "$3" ;;
    "shell am start "*)
        echo launch >> calls
        echo 'Status: ok'
        exit "${LAUNCH_RESULT:-0}"
        ;;
esac
EOF
printf '#!/bin/sh\necho 1234\n' > sdk/platform-tools/systemctl
printf '#!/bin/sh\necho "PNG image data, 1220 x 2712,"\n' > sdk/platform-tools/file
chmod +x scripts/android-emulator.sh sdk/platform-tools/*

assert_smoke() {
    local expected="$1" expected_calls="$2" status=0
    shift 2
    : > calls
    bash scripts/emulator-smoke.sh "$@" > smoke.log 2>&1 || status=$?
    if [[ "$(cat calls)" != "$expected_calls" || "$status" != "$expected" ]]; then
        printf 'Smoke %s expected %s (%s), got %s (%s)\n' "$*" "$expected" "$expected_calls" "$status" "$(cat calls)" >&2
        cat smoke.log >&2
        exit 1
    fi
}

automatic=$'serial\nlaunch\nstop'
CODEX_KEEP_EMULATOR=1 assert_smoke 0 $'serial\nlaunch' debug
assert_smoke 0 $'serial\nstop' debug --reuse
rg -q 'cache hit' smoke.log
assert_smoke 0 "$automatic" release
SERIAL_RESULT=21 assert_smoke 21 $'serial\nstop' debug
LAUNCH_RESULT=42 assert_smoke 42 "$automatic" release
LAUNCH_RESULT=42 STOP_RESULT=17 assert_smoke 42 "$automatic" debug
STOP_RESULT=17 assert_smoke 1 "$automatic" release
rg -q 'Failed to shut down' smoke.log
echo "Emulator smoke lifecycle tests passed"
