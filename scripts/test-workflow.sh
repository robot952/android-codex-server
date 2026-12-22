#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT_DIR/scripts/workflow-lib.sh"
source "$ROOT_DIR/scripts/apk-lib.sh"

temporary_root="$(mktemp -d /tmp/codex-workflow-test.XXXXXX)"
cleanup() {
    find "$temporary_root" -depth -delete 2>/dev/null || true
}
trap cleanup EXIT

# Some Ubuntu hosts ship uutils timeout, which can leave the stalled Gradle
# fixture running. Use the installed GNU supervisor for this test run only.
mkdir -p "$temporary_root/bin"
if command -v gnutimeout >/dev/null && [[ "$(timeout --version 2>/dev/null)" != *"GNU coreutils"* ]]; then
    ln -s "$(command -v gnutimeout)" "$temporary_root/bin/timeout"
fi
if ! command -v unzip >/dev/null && command -v busybox >/dev/null; then
    ln -s "$(command -v busybox)" "$temporary_root/bin/unzip"
fi
export PATH="$temporary_root/bin:$PATH"

(
    cd "$temporary_root"
    git init --quiet
    printf 'one\n' > tracked.txt
    git add tracked.txt
    printf 'alpha\n' > extra.txt
)

first_hash="$(workflow_repo_hash "$temporary_root" .)"
printf 'two\n' > "$temporary_root/tracked.txt"
second_hash="$(workflow_repo_hash "$temporary_root" .)"
[[ "$first_hash" != "$second_hash" ]] || {
    echo "Repository hash did not change with tracked contents" >&2
    exit 1
}
chmod 0755 "$temporary_root/tracked.txt"
mode_hash="$(workflow_repo_hash "$temporary_root" .)"
[[ "$second_hash" != "$mode_hash" ]] || {
    echo "Repository hash did not change with file permissions" >&2
    exit 1
}

identity_file="$temporary_root/runtime.bin"
printf 'runtime-one\n' > "$identity_file"
identity_sha_one="$(workflow_file_sha256_cached "$temporary_root" "$identity_file")"
identity_sha_cached="$(workflow_file_sha256_cached "$temporary_root" "$identity_file")"
[[ "$identity_sha_one" == "$identity_sha_cached" ]]
printf 'runtime-two\n' > "$identity_file"
identity_sha_two="$(workflow_file_sha256_cached "$temporary_root" "$identity_file")"
[[ "$identity_sha_one" != "$identity_sha_two" ]] || {
    echo "Cached file identity did not change with contents" >&2
    exit 1
}

stamp_path="$temporary_root/cache/test.stamp"
workflow_write_stamp "$stamp_path" "$mode_hash"
workflow_stamp_matches "$stamp_path" "$mode_hash"
if workflow_stamp_matches "$stamp_path" "$first_hash"; then
    echo "Workflow stamp accepted a stale fingerprint" >&2
    exit 1
fi

assert_android_plan() {
    local mode="$1"
    local reuse="$2"
    local fast_valid="$3"
    local debug_valid="$4"
    local release_valid="$5"
    local expected_validate="$6"
    local expected_debug="$7"
    local expected_release="$8"
    local expected_hit="$9"
    workflow_android_gate_plan "$mode" "$reuse" "$fast_valid" "$debug_valid" "$release_valid"
    [[ "$WORKFLOW_ANDROID_PLAN_VALIDATE" == "$expected_validate" ]]
    [[ "$WORKFLOW_ANDROID_PLAN_BUILD_DEBUG" == "$expected_debug" ]]
    [[ "$WORKFLOW_ANDROID_PLAN_BUILD_RELEASE" == "$expected_release" ]]
    [[ "$WORKFLOW_ANDROID_PLAN_CACHE_HIT" == "$expected_hit" ]]
}

# check -> full/publish must reuse validation and Debug APK, then only build Release.
assert_android_plan all 1 1 1 0 0 0 1 0
[[ "$WORKFLOW_ANDROID_PLAN_VALIDATION_SOURCE" == debug ]]
# A valid Release gate provides the same validation proof when Debug is missing.
assert_android_plan debug 1 1 0 1 0 1 0 0
[[ "$WORKFLOW_ANDROID_PLAN_VALIDATION_SOURCE" == release ]]
# A fast/analyze stamp alone cannot replace the full Flutter test suite.
assert_android_plan debug 1 1 0 0 1 1 0 0
# Both APK stamps make the all gate a complete cache hit.
assert_android_plan all 1 1 1 1 0 0 0 1
# --force ignores otherwise valid stamps.
assert_android_plan all 0 1 1 1 1 1 1 0
# Gitee publishes Release only, but --force must retain full validation even
# when a prior artifact or validation stamp is present.
assert_android_plan release 0 0 0 0 1 0 1 0
assert_android_plan release 0 1 1 1 1 0 1 0
[[ "$(workflow_format_duration_ms 292379)" == 4m52.379s ]]

# The timer tests own their state directory; active developer tasks are preserved.
bash "$ROOT_DIR/scripts/test-task-timing.sh"
bash "$ROOT_DIR/scripts/test-emulator-smoke.sh"
node --test "$ROOT_DIR/scripts/test-download-apk-verification.cjs"

[[ "$(apk_version_name "$ROOT_DIR")" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]]
rg -q 'http://192\.168\.8\.107/codex\.apk' "$ROOT_DIR/scripts/publish-local-apk.sh"
rg -q 'http://frp\.asdb\.top:18080/codex\.apk' "$ROOT_DIR/scripts/publish-local-apk.sh"
rg -q '^publish_name agent\.apk$' "$ROOT_DIR/scripts/publish-local-apk.sh"
rg -Fq '"$FLUTTER_BIN" build apk --release --pub' "$ROOT_DIR/scripts/build-android.sh"
flutter_gitee_workflow="$ROOT_DIR/.workflow/流水线-flutter-refactor-编译.yml"
rg -Fq 'bash scripts/run-gitee-release.sh' "$flutter_gitee_workflow"
[[ ! -e "$ROOT_DIR/.workflow/流水线-202608021802.yml" ]]
[[ "$(rg -c '^    - bash scripts/' "$flutter_gitee_workflow")" == 1 ]]
rg -Fq '    tags:' "$flutter_gitee_workflow"
! rg -Fq '    branches:' "$flutter_gitee_workflow"
rg -Fq '      - v' "$flutter_gitee_workflow"
bash "$ROOT_DIR/scripts/test-github-release.sh"
rg -Fq '"$ROOT_DIR/scripts/publish-gitee-release.sh"' "$ROOT_DIR/scripts/build-gitee-release.sh"
rg -q '^[[:space:]]*- CODEX_RELEASE_TOKEN$' "$flutter_gitee_workflow"
rg -Fq 'bash scripts/run-ci-stage.sh gitee-release 5400 bash scripts/publish-tag-release.sh' "$ROOT_DIR/scripts/run-gitee-release.sh"
rg -Fxq '    caches: []' "$flutter_gitee_workflow"
rg -Fq 'prepare_ci_environment "$ROOT_DIR"' "$ROOT_DIR/scripts/publish-tag-release.sh"
bash "$ROOT_DIR/scripts/test-ci-flutter.sh"
bash "$ROOT_DIR/scripts/test-ci-environment.sh"
bash "$ROOT_DIR/scripts/test-ci-gradle.sh"
node "$ROOT_DIR/scripts/test-ci-pub.cjs"
if command -v unshare >/dev/null && unshare --mount --propagation private true 2>/dev/null; then
    unshare --mount --propagation private bash "$ROOT_DIR/scripts/test-ci-android.sh" --read-only-mounts
else
    bash "$ROOT_DIR/scripts/test-ci-android.sh"
    echo "Read-only SDK mount tests skipped: mount namespace unavailable"
fi
runtime_path="$($ROOT_DIR/scripts/ensure-opencode-runtime.sh)"
expected_runtime_version="$(tr -d '[:space:]' < "$ROOT_DIR/protocol/opencode-version.txt")"
[[ "$(workflow_opencode_version "$runtime_path")" == "$expected_runtime_version" ]]
expected_codex_version="$(tr -d '[:space:]' < "$ROOT_DIR/protocol/codex-version.txt")"
expected_node_version="$(tr -d '[:space:]' < "$ROOT_DIR/protocol/node-version.txt")"
rg -Fq "const defaultCodexVersion = '$expected_codex_version';" \
    "$ROOT_DIR/flutter_app/lib/src/domain/models.dart"
rg -Fq 'const pinnedCodexVersion = defaultCodexVersion;' \
    "$ROOT_DIR/flutter_app/lib/src/agent/remote_bootstrap.dart"
rg -Fq "const pinnedNodeVersion = '$expected_node_version';" \
    "$ROOT_DIR/flutter_app/lib/src/agent/remote_bootstrap.dart"

# A multi-line producer followed by `rg -q` can return SIGPIPE under pipefail.
# The workflow intentionally captures command output before matching runtime status.
multi_line_status=$'asdb_api34 is running as emulator-5554\nAndroid 14'
rg -q ' is running as ' <<< "$multi_line_status"

bash -n "$ROOT_DIR"/scripts/*.sh
[[ -x "$ROOT_DIR/scripts/flutter-tool.sh" ]]
"$ROOT_DIR/scripts/flutter-tool.sh" dart --version >/dev/null
"$ROOT_DIR/scripts/test-server.sh" --force
server_cache_output="$("$ROOT_DIR/scripts/test-server.sh" --reuse)"
rg -q 'cache hit' <<< "$server_cache_output"
echo "Local workflow tests passed"
