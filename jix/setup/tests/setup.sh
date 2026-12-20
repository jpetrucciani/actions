#!/usr/bin/env bash
set -euo pipefail

action_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
repo_root=$(cd -- "$action_dir/../.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/setup-jix-test.XXXXXXXX")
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

cat >"$mirror/9.9.9/bin/$system/jix" <<FAKE
#!$bash_bin
if [[ \${1:-} == --version ]]; then
  echo 'jix 9.9.9'
  exit 0
fi
echo "fake-jix-9.9.9 \$*"
FAKE
chmod 0755 "$mirror/9.9.9/bin/$system/jix"

cat >"$mirror/9.9.8/bin/$system/jix" <<FAKE
#!$bash_bin
if [[ \${1:-} == --version ]]; then
  echo 'jix 9.9.8'
  exit 0
fi
echo "fake-jix-9.9.8 \$*"
FAKE
chmod 0755 "$mirror/9.9.8/bin/$system/jix"

hex_999=$(sha256_hex "$mirror/9.9.9/bin/$system/jix")
sri_999=$(sha256_sri "$mirror/9.9.9/bin/$system/jix")
sri_998=$(sha256_sri "$mirror/9.9.8/bin/$system/jix")

cat >"$scratch/jix-static.json" <<EOF
{
  "version": "9.9.8",
  "hashes": {
    "$system": "$sri_998"
  }
}
EOF

printf '{"version": 7, "nodes": {}}\n' >"$scratch/flake.lock"
lock_hash=$(sha256_hex "$scratch/flake.lock")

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
  unset SETUP_JIX_VERSION SETUP_JIX_SHA256 SETUP_JIX_MANIFEST_FILE SETUP_JIX_BASE_URL \
    SETUP_JIX_INSTALL_NIX SETUP_JIX_NO_NIX SETUP_JIX_GITHUB_TOKEN \
    SETUP_JIX_CACHE SETUP_JIX_CACHE_SOURCES SETUP_JIX_CACHE_EVAL \
    SETUP_JIX_CACHE_DIR SETUP_JIX_FLAKE_LOCK SETUP_JIX_CACHE_KEY_PREFIX \
    SETUP_JIX_L15_CACHE_URL SETUP_JIX_RUNNER_OS SETUP_JIX_ALLOW_FILE_URL NIX_CONFIG
}

read_output() {
  local key=$1
  sed -n "s/^${key}=//p" "$GITHUB_OUTPUT" | tail -n 1
}

expect_failure() {
  if bash "$action_dir/setup-jix.sh" >/dev/null 2>&1; then
    echo "Expected setup-jix.sh to fail for: $*" >&2
    exit 1
  fi
}

# 1. Explicit version + uppercase hex sha256 download, symlinks, cache keys, JIX_NO_NIX, L1.5 URL, GitHub token
reset_case download-and-cache
export SETUP_JIX_ALLOW_FILE_URL=true
export SETUP_JIX_BASE_URL="file://$mirror/"
export SETUP_JIX_VERSION=9.9.9
SETUP_JIX_SHA256=$(printf '%s' "$hex_999" | tr '[:lower:]' '[:upper:]')
export SETUP_JIX_SHA256
export SETUP_JIX_INSTALL_NIX=false
export SETUP_JIX_NO_NIX=true
export SETUP_JIX_GITHUB_TOKEN=ghs_test_token_123
export SETUP_JIX_CACHE=true
export SETUP_JIX_FLAKE_LOCK="$scratch/flake.lock"
export SETUP_JIX_CACHE_KEY_PREFIX=custom
export SETUP_JIX_L15_CACHE_URL=https://static.g7c.us/jix/nixpkgs-l15.jixl15.gz
export SETUP_JIX_RUNNER_OS=Linux

bash "$action_dir/setup-jix.sh"

test "$(read_output version)" = '9.9.9'
test "$(read_output reused)" = 'false'
bin_path=$(read_output bin)
test -x "$bin_path"
test -L "$(dirname "$bin_path")/jix-lsp"
test -L "$(dirname "$bin_path")/jix-comma"
test "$(read_output cache-dir)" = "$RUNNER_TEMP/jix-cache"
test -d "$RUNNER_TEMP/jix-cache"
test "$(read_output cache-sources-key)" = "Linux-custom-sources-$lock_hash"
test "$(read_output cache-eval-key)" = "Linux-custom-eval-$system-9.9.9-$lock_hash"
grep -Fxq "$(dirname "$bin_path")" "$GITHUB_PATH"
grep -Fxq "JIX_CACHE_DIR=$RUNNER_TEMP/jix-cache" "$GITHUB_ENV"
grep -Fxq 'JIX_NO_NIX=1' "$GITHUB_ENV"
grep -Fxq 'JIX_L15_CACHE_URL=https://static.g7c.us/jix/nixpkgs-l15.jixl15.gz' "$GITHUB_ENV"
grep -Fq 'access-tokens = github.com=ghs_test_token_123' "$GITHUB_ENV"

# 2. Reuse verified binary from RUNNER_TEMP on second invocation (even with SRI hash) and self-heal symlinks
: >"$GITHUB_ENV"
: >"$GITHUB_PATH"
: >"$GITHUB_OUTPUT"
rm -f "$(dirname "$bin_path")/jix-lsp" "$(dirname "$bin_path")/jix-comma"
export SETUP_JIX_SHA256=$sri_999
bash "$action_dir/setup-jix.sh"
test "$(read_output version)" = '9.9.9'
test "$(read_output reused)" = 'true'
test -L "$(dirname "$bin_path")/jix-lsp"
test -L "$(dirname "$bin_path")/jix-comma"

# 3. Manifest-file pinning (jix-static.json SRI format) + missing flake.lock skips cache keys cleanly
reset_case manifest
export SETUP_JIX_ALLOW_FILE_URL=true
export SETUP_JIX_BASE_URL="file://$mirror"
export SETUP_JIX_MANIFEST_FILE="$scratch/jix-static.json"
export SETUP_JIX_INSTALL_NIX=false
export SETUP_JIX_CACHE=true
export SETUP_JIX_FLAKE_LOCK="$scratch/does-not-exist.lock"
bash "$action_dir/setup-jix.sh"
test "$(read_output version)" = '9.9.8'
test "$(read_output reused)" = 'false'
test -z "$(read_output cache-sources-key)"
test -z "$(read_output cache-eval-key)"

# 4. Preinstalled jix on PATH reused when no explicit pin is set
reset_case path-reuse
fake_path="$scratch/preinstalled"
mkdir -p "$fake_path"
cp "$mirror/9.9.9/bin/$system/jix" "$fake_path/jix"
PATH="$fake_path:$PATH" SETUP_JIX_INSTALL_NIX=false bash "$action_dir/setup-jix.sh"
test "$(read_output version)" = '9.9.9'
test "$(read_output reused)" = 'true'
test "$(read_output bin)" = "$fake_path/jix"

# 5. Cache split toggles (cache-sources=false leaves only cache-eval-key, and vice versa)
reset_case split-toggles
export SETUP_JIX_ALLOW_FILE_URL=true
export SETUP_JIX_BASE_URL="file://$mirror"
export SETUP_JIX_VERSION=9.9.9
export SETUP_JIX_SHA256=$hex_999
export SETUP_JIX_INSTALL_NIX=false
export SETUP_JIX_CACHE=true
export SETUP_JIX_CACHE_SOURCES=false
export SETUP_JIX_CACHE_EVAL=true
export SETUP_JIX_FLAKE_LOCK="$scratch/flake.lock"
export SETUP_JIX_RUNNER_OS=macOS
bash "$action_dir/setup-jix.sh"
test -z "$(read_output cache-sources-key)"
test "$(read_output cache-eval-key)" = "macOS-jix-eval-$system-9.9.9-$lock_hash"

# 6. Checksum mismatch fails loud and leaves no executable behind
reset_case bad-checksum
export SETUP_JIX_ALLOW_FILE_URL=true
export SETUP_JIX_BASE_URL="file://$mirror"
export SETUP_JIX_VERSION=9.9.9
export SETUP_JIX_SHA256='0000000000000000000000000000000000000000000000000000000000000000'
export SETUP_JIX_INSTALL_NIX=false
expect_failure 'checksum mismatch'
test ! -e "$RUNNER_TEMP/jix-9.9.9-$system/jix"

# 7. Validation errors fail cleanly
reset_case invalid-inputs
export SETUP_JIX_ALLOW_FILE_URL=true
export SETUP_JIX_BASE_URL="file://$mirror"
SETUP_JIX_INSTALL_NIX=maybe expect_failure 'invalid install-nix'
SETUP_JIX_NO_NIX=maybe expect_failure 'invalid no-nix'
SETUP_JIX_CACHE=maybe expect_failure 'invalid cache'
SETUP_JIX_CACHE_SOURCES=maybe expect_failure 'invalid cache-sources'
SETUP_JIX_CACHE_EVAL=maybe expect_failure 'invalid cache-eval'
SETUP_JIX_VERSION=9.9.9 expect_failure 'non-bundled version without sha256'
SETUP_JIX_SHA256=$hex_999 expect_failure 'sha256 without version'
SETUP_JIX_MANIFEST_FILE="$scratch/jix-static.json" SETUP_JIX_VERSION=9.9.8 expect_failure 'manifest-file with version'
SETUP_JIX_VERSION=../evil SETUP_JIX_SHA256=$hex_999 expect_failure 'path traversal version'
SETUP_JIX_L15_CACHE_URL='http://insecure.example/l15.gz' expect_failure 'non-https l15-cache-url'
SETUP_JIX_L15_CACHE_URL=$'https://static.g7c.us/a\nINJECT=1' expect_failure 'multiline l15-cache-url'
SETUP_JIX_CACHE_DIR=$'line1\nline2' expect_failure 'multiline cache-dir'
SETUP_JIX_CACHE_KEY_PREFIX='bad prefix!' expect_failure 'invalid cache-key-prefix'
SETUP_JIX_ALLOW_FILE_URL=false SETUP_JIX_BASE_URL="file://$mirror" expect_failure 'file url disallowed by default'

# 8. Composite Nix + jix handoff check (verifies relative path to nix/setup/setup-nix.sh)
reset_case nix-plus-jix
export NIX_CONF_DIR="$case_dir/nix-config"
export NIX_REMOTE="$case_dir/store"
export XDG_CACHE_HOME="$case_dir/xdg-cache"
export NIX_USER_CONF_FILES="$case_dir/nix-config/nix.conf"
export NIX_CONFIG=$'build-users-group =\nsubstituters = https://cache.nixos.org/'
mkdir -p "$NIX_CONF_DIR"
SETUP_NIX_USE_G7C_CACHE=true bash "$repo_root/nix/setup/setup-nix.sh"
test -n "$(read_output version)"
: >"$GITHUB_OUTPUT"
export SETUP_JIX_ALLOW_FILE_URL=true
export SETUP_JIX_BASE_URL="file://$mirror"
export SETUP_JIX_VERSION=9.9.9
export SETUP_JIX_SHA256=$hex_999
export SETUP_JIX_INSTALL_NIX=true
bash "$action_dir/setup-jix.sh"
test "$(read_output version)" = '9.9.9'

echo 'All jix/setup tests passed.'
