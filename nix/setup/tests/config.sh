#!/usr/bin/env bash
set -euo pipefail

action_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/setup-nix-test.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT

export NIX_CONF_DIR="$scratch/config" NIX_REMOTE="$scratch/store" XDG_CACHE_HOME="$scratch/xdg-cache"
export NIX_USER_CONF_FILES="$scratch/config/nix.conf"
export GITHUB_ENV="$scratch/env" GITHUB_PATH="$scratch/path" GITHUB_OUTPUT="$scratch/output"
export NIX_CONFIG=$'build-users-group =\nsubstituters = https://cache.nixos.org/'
export SETUP_NIX_EXTRA_CONFIG='max-jobs = 2'
mkdir -p "$NIX_CONF_DIR"
unset SETUP_NIX_USE_G7C_CACHE SETUP_NIX_GITHUB_TOKEN

read_config() {
  NIX_CONFIG="$(sed '1d;$d' "$GITHUB_ENV")" nix config show --json
}

bash "$action_dir/setup-nix.sh"
read_config |
  jq -e '
    (.substituters.value | index("https://cache.g7c.us") != null and index("https://cache.nixos.org/") != null)
    and (.["trusted-public-keys"].value | any(startswith("cache.g7c.us:")))
    and (.["max-jobs"].value | tonumber == 2)
  ' >/dev/null

: >"$GITHUB_ENV"
SETUP_NIX_USE_G7C_CACHE=false bash "$action_dir/setup-nix.sh"
read_config |
  jq -e '
    (.substituters.value | index("https://cache.g7c.us") == null)
    and (.["trusted-public-keys"].value | all(startswith("cache.g7c.us:") | not))
  ' >/dev/null

: >"$GITHUB_ENV"
SETUP_NIX_USE_G7C_CACHE=false SETUP_NIX_GITHUB_TOKEN=ghs_test_token bash "$action_dir/setup-nix.sh"
grep -Fq 'access-tokens = github.com=ghs_test_token' "$GITHUB_ENV"

expect_failure() {
  if bash "$action_dir/setup-nix.sh" >/dev/null 2>&1; then
    echo "Expected setup-nix.sh to fail for: $*" >&2
    exit 1
  fi
}

SETUP_NIX_USE_G7C_CACHE=maybe expect_failure 'invalid use-g7c-cache'
SETUP_NIX_TRUST_RUNNER=maybe expect_failure 'invalid trust-runner'
