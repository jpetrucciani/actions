#!/usr/bin/env bash
set -euo pipefail

action_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/setup-tektite-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

case "$(uname -s):$(uname -m)" in
Linux:x86_64) system=x86_64-linux ;;
Linux:aarch64 | Linux:arm64) system=aarch64-linux ;;
Darwin:arm64 | Darwin:aarch64) system=aarch64-darwin ;;
*)
  echo "Unsupported test platform: $(uname -s) $(uname -m)" >&2
  exit 2
  ;;
esac

sha256_hex() {
  local out
  if command -v sha256sum >/dev/null; then
    out=$(sha256sum <"$1")
  else
    out=$(shasum -a 256 <"$1")
  fi
  printf '%s\n' "${out%% *}"
}

sha256_sri() {
  local b64
  b64=$(openssl dgst -sha256 -binary "$1" | openssl base64 -A)
  printf 'sha256-%s\n' "$b64"
}

bash_bin=$(command -v bash)
mirror="$scratch/mirror"
mkdir -p "$mirror/9.9.9/bin/$system" "$mirror/9.9.8/bin/$system"

cat >"$mirror/9.9.9/bin/$system/tektite" <<FAKE
#!$bash_bin
if [[ \${1:-} == --version ]]; then
  echo 'tektite 9.9.9'
  exit 0
fi
echo "fake-tektite-9.9.9 \$*"
FAKE
chmod 0755 "$mirror/9.9.9/bin/$system/tektite"

cat >"$mirror/9.9.8/bin/$system/tektite" <<FAKE
#!$bash_bin
if [[ \${1:-} == --version ]]; then
  echo 'tektite 9.9.8'
  exit 0
fi
echo "fake-tektite-9.9.8 \$*"
FAKE
chmod 0755 "$mirror/9.9.8/bin/$system/tektite"

hex_999=$(sha256_hex "$mirror/9.9.9/bin/$system/tektite")
sri_999=$(sha256_sri "$mirror/9.9.9/bin/$system/tektite")
sri_998=$(sha256_sri "$mirror/9.9.8/bin/$system/tektite")

cat >"$scratch/tektite-static.json" <<EOF
{
  "version": "9.9.8",
  "hashes": {
    "$system": "$sri_998"
  }
}
EOF

printf 'version = 1\n' >"$scratch/tektite.lock"
lock_hash=$(sha256_hex "$scratch/tektite.lock")

reset_case() {
  local name=$1
  case_dir="$scratch/case-$name"
  mkdir -p "$case_dir/temp"
  export RUNNER_TEMP="$case_dir/temp"
  export GITHUB_ENV="$case_dir/env"
  export GITHUB_PATH="$case_dir/path"
  export GITHUB_OUTPUT="$case_dir/output"
  : >"$GITHUB_ENV"
  : >"$GITHUB_PATH"
  : >"$GITHUB_OUTPUT"
  unset SETUP_TEKTITE_VERSION SETUP_TEKTITE_SHA256 SETUP_TEKTITE_MANIFEST_FILE SETUP_TEKTITE_BASE_URL \
    SETUP_TEKTITE_CACHE SETUP_TEKTITE_CACHE_DIR SETUP_TEKTITE_LOCK_FILE \
    SETUP_TEKTITE_CACHE_KEY_PREFIX SETUP_TEKTITE_CACHE_SALT SETUP_TEKTITE_RUNNER_OS \
    SETUP_TEKTITE_ALLOW_FILE_URL GITHUB_SHA
}

read_output() {
  local key=$1
  sed -n "s/^${key}=//p" "$GITHUB_OUTPUT" | tail -n 1
}

expect_failure() {
  if bash "$action_dir/setup-tektite.sh" >/dev/null 2>&1; then
    echo "Expected setup-tektite.sh to fail for: $*" >&2
    exit 1
  fi
}

# 1. Explicit version + uppercase hex sha256 download + lock-salted & commit-salted cache key
reset_case download-and-cache
export SETUP_TEKTITE_ALLOW_FILE_URL=true
export SETUP_TEKTITE_BASE_URL="file://$mirror/"
export SETUP_TEKTITE_VERSION=9.9.9
SETUP_TEKTITE_SHA256=$(printf '%s' "$hex_999" | tr '[:lower:]' '[:upper:]')
export SETUP_TEKTITE_SHA256
export SETUP_TEKTITE_CACHE=true
export SETUP_TEKTITE_LOCK_FILE="$scratch/tektite.lock"
export SETUP_TEKTITE_CACHE_KEY_PREFIX=custom
export SETUP_TEKTITE_CACHE_SALT=deadbeef1234
export SETUP_TEKTITE_RUNNER_OS=Linux

bash "$action_dir/setup-tektite.sh"

test "$(read_output version)" = '9.9.9'
test "$(read_output reused)" = 'false'
bin_path=$(read_output bin)
test -x "$bin_path"
test "$(read_output cache-dir)" = "$RUNNER_TEMP/tektite-cache"
test -d "$RUNNER_TEMP/tektite-cache"
test "$(read_output cache-key)" = "Linux-custom-$system-9.9.9-$lock_hash-deadbeef1234"
test "$(read_output cache-restore-key)" = "Linux-custom-$system-9.9.9-$lock_hash-"
test "$(read_output cache-fallback-key)" = "Linux-custom-$system-9.9.9-"
grep -Fxq "$(dirname "$bin_path")" "$GITHUB_PATH"
grep -Fxq "TEKTITE_CACHE_DIR=$RUNNER_TEMP/tektite-cache" "$GITHUB_ENV"

# 2. Reuse verified binary from RUNNER_TEMP on second invocation (even with SRI hash)
: >"$GITHUB_ENV"
: >"$GITHUB_PATH"
: >"$GITHUB_OUTPUT"
export SETUP_TEKTITE_SHA256=$sri_999
bash "$action_dir/setup-tektite.sh"
test "$(read_output version)" = '9.9.9'
test "$(read_output reused)" = 'true'

# 3. Manifest-file pinning (SRI format) + missing tektite.lock uses commit-salted key with single restore prefix
reset_case manifest
export SETUP_TEKTITE_ALLOW_FILE_URL=true
export SETUP_TEKTITE_BASE_URL="file://$mirror"
export SETUP_TEKTITE_MANIFEST_FILE="$scratch/tektite-static.json"
export SETUP_TEKTITE_CACHE=true
export SETUP_TEKTITE_LOCK_FILE="$scratch/does-not-exist.lock"
export SETUP_TEKTITE_CACHE_SALT=cafebabe5678
export SETUP_TEKTITE_RUNNER_OS=macOS
bash "$action_dir/setup-tektite.sh"
test "$(read_output version)" = '9.9.8'
test "$(read_output reused)" = 'false'
test "$(read_output cache-key)" = "macOS-tektite-$system-9.9.8-cafebabe5678"
test "$(read_output cache-restore-key)" = "macOS-tektite-$system-9.9.8-"
test -z "$(read_output cache-fallback-key)"

# 4. Preinstalled tektite on PATH reused when no explicit pin is set
reset_case path-reuse
fake_path="$scratch/preinstalled"
mkdir -p "$fake_path"
cp "$mirror/9.9.9/bin/$system/tektite" "$fake_path/tektite"
PATH="$fake_path:$PATH" bash "$action_dir/setup-tektite.sh"
test "$(read_output version)" = '9.9.9'
test "$(read_output reused)" = 'true'
test "$(read_output bin)" = "$fake_path/tektite"

# 5. Checksum mismatch fails loud and leaves no executable behind
reset_case bad-checksum
export SETUP_TEKTITE_ALLOW_FILE_URL=true
export SETUP_TEKTITE_BASE_URL="file://$mirror"
export SETUP_TEKTITE_VERSION=9.9.9
export SETUP_TEKTITE_SHA256='0000000000000000000000000000000000000000000000000000000000000000'
expect_failure 'checksum mismatch'
test ! -e "$RUNNER_TEMP/tektite-9.9.9-$system/tektite"

# 6. Validation errors fail cleanly
reset_case invalid-inputs
export SETUP_TEKTITE_ALLOW_FILE_URL=true
export SETUP_TEKTITE_BASE_URL="file://$mirror"
SETUP_TEKTITE_CACHE=maybe expect_failure 'invalid cache'
SETUP_TEKTITE_VERSION=9.9.9 expect_failure 'non-bundled version without sha256'
SETUP_TEKTITE_SHA256=$hex_999 expect_failure 'sha256 without version'
SETUP_TEKTITE_MANIFEST_FILE="$scratch/tektite-static.json" SETUP_TEKTITE_VERSION=9.9.8 expect_failure 'manifest-file with version'
SETUP_TEKTITE_VERSION=../evil SETUP_TEKTITE_SHA256=$hex_999 expect_failure 'path traversal version'
SETUP_TEKTITE_CACHE_KEY_PREFIX='bad prefix!' expect_failure 'invalid cache-key-prefix'
SETUP_TEKTITE_CACHE_SALT='bad salt!' expect_failure 'invalid cache salt'
SETUP_TEKTITE_CACHE_DIR=$'line1\nline2' expect_failure 'multiline cache-dir'
SETUP_TEKTITE_ALLOW_FILE_URL=false SETUP_TEKTITE_BASE_URL="file://$mirror" expect_failure 'file url disallowed by default'

echo 'All tektite/setup tests passed.'
