#!/usr/bin/env bash
set -euo pipefail

: "${GITHUB_ENV:?Set GITHUB_ENV to the runner environment file}"
: "${GITHUB_PATH:?Set GITHUB_PATH to the runner PATH file}"
: "${GITHUB_OUTPUT:?Set GITHUB_OUTPUT to the runner output file}"

DEFAULT_VERSION=0.4.10
DEFAULT_BASE_URL='https://static.g7c.us/tektite'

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

enable_cache=${SETUP_TEKTITE_CACHE:-false}
base_url=${SETUP_TEKTITE_BASE_URL:-$DEFAULT_BASE_URL}
base_url=${base_url%/}
lock_file=${SETUP_TEKTITE_LOCK_FILE:-tektite.lock}
cache_key_prefix=${SETUP_TEKTITE_CACHE_KEY_PREFIX:-tektite}
cache_salt=${SETUP_TEKTITE_CACHE_SALT:-${GITHUB_SHA:-default}}
allow_file_url=${SETUP_TEKTITE_ALLOW_FILE_URL:-false}

validate_bool cache "$enable_cache"
validate_single_line cache-dir "${SETUP_TEKTITE_CACHE_DIR:-}"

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

if [[ ! $cache_key_prefix =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo 'cache-key-prefix may only contain letters, digits, dots, underscores, and hyphens' >&2
  exit 2
fi

if [[ ! $cache_salt =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo 'cache salt may only contain letters, digits, dots, underscores, and hyphens' >&2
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
    echo "Unsupported platform for tektite static binaries: $os on $arch" >&2
    exit 2
    ;;
  esac
}

bundled_checksum() {
  case "$1:$2" in
  "$DEFAULT_VERSION:x86_64-linux")
    printf 'eecf8f2438873eff80f3fdd3e596d98ccd84917893dd487db878a7af3dde88da\n'
    ;;
  "$DEFAULT_VERSION:aarch64-linux")
    printf '1797afc5af40e0f9444fa04978d91d492906520555fc3e023f70b66795ca9449\n'
    ;;
  "$DEFAULT_VERSION:aarch64-darwin")
    printf '0e9dbfb97938d07ddd61d9a7798d95a343b5b5c880805e5302e683a53d06dccc\n'
    ;;
  *) return 1 ;;
  esac
}

system=$(detect_system)
runner_os=${SETUP_TEKTITE_RUNNER_OS:-${RUNNER_OS:-$(uname -s)}}

manifest_file=${SETUP_TEKTITE_MANIFEST_FILE:-}
req_version=${SETUP_TEKTITE_VERSION:-}
req_sha256=${SETUP_TEKTITE_SHA256:-}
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
    echo "Invalid tektite version: $req_version" >&2
    exit 2
  fi
  explicit_pin=true
  target_version=$req_version
  if [[ -n $req_sha256 ]]; then
    expected_sha256=$(normalize_sha256_hex "$req_sha256")
  elif bundled_hash=$(bundled_checksum "$target_version" "$system"); then
    expected_sha256=$bundled_hash
  else
    echo "sha256 is required when requesting non-bundled tektite version $target_version" >&2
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

work_dir=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/setup-tektite.XXXXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT

install_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/tektite-$target_version-$system"
tektite_bin="$install_dir/tektite"
reused=false
add_to_path=false

if [[ -x $tektite_bin ]] && [[ $(sha256_file "$tektite_bin") == "$expected_sha256" ]]; then
  reused=true
  add_to_path=true
elif [[ $explicit_pin == false ]] && existing_bin=$(command -v tektite 2>/dev/null); then
  reused=true
  tektite_bin=$existing_bin
else
  mkdir -p "$install_dir"
  tmp_bin="$work_dir/tektite"
  primary_url="${base_url%/}/$target_version/bin/$system/tektite"
  curl_proto_args=(--proto '=https' --proto-redir '=https')
  if [[ $allow_file_url == true && $base_url == file://* ]]; then
    curl_proto_args=(--proto '=file')
  fi

  echo "Downloading tektite $target_version for $system"
  if ! curl --fail --silent --show-error --location "${curl_proto_args[@]}" \
    --connect-timeout 10 --max-time 60 --retry 3 --retry-max-time 90 \
    --output "$tmp_bin" "$primary_url"; then
    if [[ $base_url == "$DEFAULT_BASE_URL" ]]; then
      fallback_url="https://github.com/jpetrucciani/tektite/releases/download/v$target_version/tektite-$system"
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
    echo "SHA-256 mismatch for tektite $target_version ($system): expected $expected_sha256, got $actual_sha256" >&2
    exit 1
  fi

  chmod 0755 "$tmp_bin"
  mv -f -- "$tmp_bin" "$tektite_bin"
  add_to_path=true
fi

if [[ $add_to_path == true ]]; then
  export PATH="$install_dir:$PATH"
  printf '%s\n' "$install_dir" >>"$GITHUB_PATH"
fi

version_line=$("$tektite_bin" --version)
version_line=${version_line%%$'\n'*}
resolved_version=${version_line#tektite }
resolved_version=${resolved_version%% *}
if [[ -z $resolved_version ]]; then
  echo "Unable to determine tektite version from: $version_line" >&2
  exit 1
fi

cache_dir=${SETUP_TEKTITE_CACHE_DIR:-}
if [[ -z $cache_dir && $enable_cache == true ]]; then
  cache_dir="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/tektite-cache"
fi

if [[ -n $cache_dir ]]; then
  mkdir -p "$cache_dir"
  printf 'TEKTITE_CACHE_DIR=%s\n' "$cache_dir" >>"$GITHUB_ENV"
fi

cache_key=
cache_restore_key=
cache_fallback_key=
if [[ $enable_cache == true ]]; then
  base_restore_key="${runner_os}-${cache_key_prefix}-${system}-${resolved_version}-"
  if [[ -f $lock_file && -r $lock_file ]]; then
    lock_hash=$(sha256_file "$lock_file")
    cache_restore_key="${base_restore_key}${lock_hash}-"
    cache_fallback_key=$base_restore_key
    cache_key="${cache_restore_key}${cache_salt}"
  else
    cache_restore_key=$base_restore_key
    cache_key="${cache_restore_key}${cache_salt}"
  fi
fi

{
  printf 'version=%s\n' "$resolved_version"
  printf 'reused=%s\n' "$reused"
  printf 'bin=%s\n' "$tektite_bin"
  printf 'cache-dir=%s\n' "$cache_dir"
  printf 'cache-key=%s\n' "$cache_key"
  printf 'cache-restore-key=%s\n' "$cache_restore_key"
  printf 'cache-fallback-key=%s\n' "$cache_fallback_key"
} >>"$GITHUB_OUTPUT"

echo "tektite $resolved_version is ready (reused: $reused)"
