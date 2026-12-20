#!/usr/bin/env bash
set -euo pipefail

: "${GITHUB_ENV:?Set GITHUB_ENV to the runner environment file}"
: "${GITHUB_PATH:?Set GITHUB_PATH to the runner PATH file}"
: "${GITHUB_OUTPUT:?Set GITHUB_OUTPUT to the runner output file}"

DEFAULT_VERSION=0.5.1
DEFAULT_BASE_URL='https://static.g7c.us/jix'

validate_bool() {
  local name=$1 value=$2
  case "$value" in
  true | false) ;;
  *)
    echo "$name must be true or false" >&2
    exit 2
    ;;
  esac
}

validate_single_line() {
  local name=$1 value=$2
  if [[ $value == *$'\n'* || $value == *$'\r'* ]]; then
    echo "$name must not contain newlines" >&2
    exit 2
  fi
}

install_nix=${SETUP_JIX_INSTALL_NIX:-true}
no_nix=${SETUP_JIX_NO_NIX:-false}
enable_cache=${SETUP_JIX_CACHE:-false}
cache_sources=${SETUP_JIX_CACHE_SOURCES:-true}
cache_eval=${SETUP_JIX_CACHE_EVAL:-true}
base_url=${SETUP_JIX_BASE_URL:-$DEFAULT_BASE_URL}
base_url=${base_url%/}
flake_lock=${SETUP_JIX_FLAKE_LOCK:-flake.lock}
cache_key_prefix=${SETUP_JIX_CACHE_KEY_PREFIX:-jix}
l15_cache_url=${SETUP_JIX_L15_CACHE_URL:-}
allow_file_url=${SETUP_JIX_ALLOW_FILE_URL:-false}

validate_bool install-nix "$install_nix"
validate_bool no-nix "$no_nix"
validate_bool cache "$enable_cache"
validate_bool cache-sources "$cache_sources"
validate_bool cache-eval "$cache_eval"
validate_single_line cache-dir "${SETUP_JIX_CACHE_DIR:-}"
validate_single_line l15-cache-url "$l15_cache_url"

if [[ $allow_file_url == true ]]; then
  case "$base_url" in
  https://?* | file:///*) ;;
  *)
    echo 'base-url must be an https:// URL' >&2
    exit 2
    ;;
  esac
else
  case "$base_url" in
  https://?*) ;;
  *)
    echo 'base-url must be an https:// URL' >&2
    exit 2
    ;;
  esac
fi

if [[ -n $l15_cache_url ]]; then
  case "$l15_cache_url" in
  https://?*) ;;
  *)
    echo 'l15-cache-url must be an https:// URL' >&2
    exit 2
    ;;
  esac
fi

if [[ ! $cache_key_prefix =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo 'cache-key-prefix may only contain letters, digits, dots, underscores, and hyphens' >&2
  exit 2
fi

sha256_file() {
  local file=$1 out
  if command -v sha256sum >/dev/null; then
    out=$(sha256sum <"$file")
  else
    out=$(shasum -a 256 <"$file")
  fi
  printf '%s\n' "${out%% *}"
}

normalize_sha256_hex() {
  local raw=$1 b64 hex
  if [[ $raw =~ ^[0-9a-fA-F]{64}$ ]]; then
    printf '%s\n' "$raw" | tr '[:upper:]' '[:lower:]'
    return 0
  fi
  if [[ $raw =~ ^sha256-([A-Za-z0-9+/]{43}=)$ ]]; then
    b64=${BASH_REMATCH[1]}
    if command -v openssl >/dev/null; then
      hex=$(printf '%s' "$b64" | openssl base64 -d -A | od -An -tx1 | tr -d ' \n')
    elif command -v python3 >/dev/null; then
      hex=$(python3 -c 'import base64, sys; print(base64.b64decode(sys.argv[1]).hex())' "$b64")
    else
      echo 'openssl or python3 is required to decode SRI sha256 hashes' >&2
      return 1
    fi
    if [[ $hex =~ ^[0-9a-f]{64}$ ]]; then
      printf '%s\n' "$hex"
      return 0
    fi
  fi
  echo "Invalid SHA-256 checksum (expected 64-char hex or sha256-... SRI): $raw" >&2
  return 2
}

detect_system() {
  local os arch
  os=$(uname -s)
  arch=$(uname -m)
  case "$os:$arch" in
  Linux:x86_64) printf 'x86_64-linux\n' ;;
  Linux:aarch64 | Linux:arm64) printf 'aarch64-linux\n' ;;
  Darwin:arm64 | Darwin:aarch64) printf 'aarch64-darwin\n' ;;
  *)
    echo "Unsupported platform for jix static binaries: $os on $arch" >&2
    exit 2
    ;;
  esac
}

bundled_checksum() {
  case "$1:$2" in
  "$DEFAULT_VERSION:x86_64-linux")
    printf 'd5a9ab75e656d58c3c0891ef95b673bd86cdb3edde166c05c843e510cd9fe83a\n'
    ;;
  "$DEFAULT_VERSION:aarch64-linux")
    printf '1ef6d386749f7a9f9d0b6f7acff148afe277e05db08b60be038cf8e9eb03553e\n'
    ;;
  "$DEFAULT_VERSION:aarch64-darwin")
    printf '0af22c43b0a754320cfab1b7523baf874f18004a2c15dbd5c37f0dea00c35cba\n'
    ;;
  *) return 1 ;;
  esac
}

system=$(detect_system)
runner_os=${SETUP_JIX_RUNNER_OS:-${RUNNER_OS:-$(uname -s)}}

manifest_file=${SETUP_JIX_MANIFEST_FILE:-}
req_version=${SETUP_JIX_VERSION:-}
req_sha256=${SETUP_JIX_SHA256:-}
explicit_pin=false

if [[ -n $manifest_file ]]; then
  if [[ -n $req_version || -n $req_sha256 ]]; then
    echo 'manifest-file cannot be combined with version or sha256' >&2
    exit 2
  fi
  if [[ ! -r $manifest_file ]]; then
    echo "manifest-file is not readable: $manifest_file" >&2
    exit 2
  fi
  explicit_pin=true
  target_version=$(jq -er '.version | strings | select(test("^[0-9][0-9A-Za-z._-]*$"))' "$manifest_file") || {
    echo "Invalid or missing .version in $manifest_file" >&2
    exit 2
  }
  raw_hash=$(jq -er --arg sys "$system" '.hashes[$sys] | strings' "$manifest_file") || {
    echo "Missing hash for $system in $manifest_file" >&2
    exit 2
  }
  expected_sha256=$(normalize_sha256_hex "$raw_hash")
elif [[ -n $req_version ]]; then
  if [[ ! $req_version =~ ^[0-9][0-9A-Za-z._-]*$ ]]; then
    echo "Invalid jix version: $req_version" >&2
    exit 2
  fi
  explicit_pin=true
  target_version=$req_version
  if [[ -n $req_sha256 ]]; then
    expected_sha256=$(normalize_sha256_hex "$req_sha256")
  elif bundled_hash=$(bundled_checksum "$target_version" "$system"); then
    expected_sha256=$bundled_hash
  else
    echo "sha256 is required when requesting non-bundled jix version $target_version" >&2
    exit 2
  fi
else
  if [[ -n $req_sha256 ]]; then
    echo 'sha256 requires version to be set' >&2
    exit 2
  fi
  target_version=$DEFAULT_VERSION
  expected_sha256=$(bundled_checksum "$target_version" "$system")
fi

work_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/setup-jix.XXXXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT

install_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/jix-$target_version-$system"
jix_bin="$install_dir/jix"
reused=false
add_to_path=false

if [[ -x $jix_bin ]] && [[ $(sha256_file "$jix_bin") == "$expected_sha256" ]]; then
  ln -sf jix "$install_dir/jix-lsp"
  ln -sf jix "$install_dir/jix-comma"
  reused=true
  add_to_path=true
elif [[ $explicit_pin == false ]] && existing_bin=$(command -v jix 2>/dev/null); then
  reused=true
  jix_bin=$existing_bin
else
  mkdir -p "$install_dir"
  tmp_bin="$work_dir/jix"
  primary_url="${base_url%/}/$target_version/bin/$system/jix"
  curl_proto_args=(--proto '=https' --proto-redir '=https')
  if [[ $allow_file_url == true && $base_url == file://* ]]; then
    curl_proto_args=(--proto '=file')
  fi

  echo "Downloading jix $target_version for $system"
  if ! curl --fail --silent --show-error --location "${curl_proto_args[@]}" \
    --connect-timeout 10 --max-time 60 --retry 3 --retry-max-time 90 \
    --output "$tmp_bin" "$primary_url"; then
    if [[ $base_url == "$DEFAULT_BASE_URL" ]]; then
      fallback_url="https://github.com/jpetrucciani/jix/releases/download/v$target_version/jix-$system"
      echo "Primary download failed; trying GitHub Releases ($fallback_url)" >&2
      curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 --max-time 60 --retry 2 --retry-max-time 90 \
        --output "$tmp_bin" "$fallback_url"
    else
      exit 1
    fi
  fi

  actual_sha256=$(sha256_file "$tmp_bin")
  if [[ $actual_sha256 != "$expected_sha256" ]]; then
    echo "SHA-256 mismatch for jix $target_version ($system): expected $expected_sha256, got $actual_sha256" >&2
    exit 1
  fi

  chmod 0755 "$tmp_bin"
  mv -f -- "$tmp_bin" "$jix_bin"
  ln -sf jix "$install_dir/jix-lsp"
  ln -sf jix "$install_dir/jix-comma"
  add_to_path=true
fi

if [[ $add_to_path == true ]]; then
  export PATH="$install_dir:$PATH"
  printf '%s\n' "$install_dir" >>"$GITHUB_PATH"
fi

version_line=$("$jix_bin" --version)
version_line=${version_line%%$'\n'*}
resolved_version=${version_line#jix }
resolved_version=${resolved_version%% *}
if [[ -z $resolved_version ]]; then
  echo "Unable to determine jix version from: $version_line" >&2
  exit 1
fi

cache_dir=${SETUP_JIX_CACHE_DIR:-}
if [[ -z $cache_dir && $enable_cache == true ]]; then
  cache_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/jix-cache"
fi

if [[ -n $cache_dir ]]; then
  mkdir -p "$cache_dir"
  printf 'JIX_CACHE_DIR=%s\n' "$cache_dir" >>"$GITHUB_ENV"
fi

if [[ $no_nix == true ]]; then
  printf 'JIX_NO_NIX=1\n' >>"$GITHUB_ENV"
fi

if [[ -n $l15_cache_url ]]; then
  printf 'JIX_L15_CACHE_URL=%s\n' "$l15_cache_url" >>"$GITHUB_ENV"
fi

if [[ $install_nix == false && -n ${SETUP_JIX_GITHUB_TOKEN:-} ]]; then
  nix_config=${NIX_CONFIG:-}
  if [[ $nix_config != *'github.com='* ]]; then
    if [[ -n $nix_config ]]; then
      nix_config+=$'\n'
    fi
    nix_config+="access-tokens = github.com=$SETUP_JIX_GITHUB_TOKEN"
    delimiter="NIX_CONFIG_${work_dir##*.}"
    printf 'NIX_CONFIG<<%s\n%s\n%s\n' "$delimiter" "$nix_config" "$delimiter" >>"$GITHUB_ENV"
  fi
fi

cache_sources_key=
cache_eval_key=
if [[ $enable_cache == true ]]; then
  if [[ -f $flake_lock && -r $flake_lock ]]; then
    flake_lock_hash=$(sha256_file "$flake_lock")
    if [[ $cache_sources == true ]]; then
      cache_sources_key="${runner_os}-${cache_key_prefix}-sources-${flake_lock_hash}"
    fi
    if [[ $cache_eval == true ]]; then
      cache_eval_key="${runner_os}-${cache_key_prefix}-eval-${system}-${resolved_version}-${flake_lock_hash}"
    fi
  else
    echo "Skipping jix cache keys: flake lock file '$flake_lock' not found" >&2
  fi
fi

{
  printf 'version=%s\n' "$resolved_version"
  printf 'reused=%s\n' "$reused"
  printf 'bin=%s\n' "$jix_bin"
  printf 'cache-dir=%s\n' "$cache_dir"
  printf 'cache-sources-key=%s\n' "$cache_sources_key"
  printf 'cache-eval-key=%s\n' "$cache_eval_key"
} >>"$GITHUB_OUTPUT"

echo "jix $resolved_version is ready (reused: $reused)"
