# Setup tektite

A composite GitHub Action that installs a SHA-256-verified static `tektite` binary for fast CI checks (`tektite fmt --check`, `tektite check`, `tektite lint`, `tektite test`, and `tektite build --standalone`) without requiring a Nix daemon, and optionally wires GitHub Actions caching for `TEKTITE_CACHE_DIR`.

Prebuilt binaries support `x86_64-linux`, `aarch64-linux`, and `aarch64-darwin`. By default the action downloads the bundled, checksum-pinned `tektite` 0.4.10 release from `static.g7c.us` (falling back to GitHub Releases if unavailable) and verifies its SHA-256 before placing it on `PATH`.

For full reproducible C11 static musl builds or multi-target Nix packaging with `buildTektite`, use [`jix/setup`](../../jix/setup/) instead.

## Usage

### Fast PR checks (no Nix install)

```yaml
- uses: jpetrucciani/actions/tektite/setup@<commit-sha>
  with:
    cache: true
- run: |
    tektite fmt --check .
    tektite check .
    tektite lint --deny-warnings .
    tektite test .
```

### Pinning from an in-repo manifest

Repositories that track a `tektite-static.json` manifest (with `version` and per-system `hashes`) can stay in lockstep with their own pin:

```yaml
- uses: jpetrucciani/actions/tektite/setup@<commit-sha>
  with:
    manifest-file: pkgs/cli/tektite-static.json
    cache: true
```

## Caching behavior

When `cache: true` is enabled, the action sets `TEKTITE_CACHE_DIR` (defaulting to `${{ runner.temp }}/tektite-cache`) and caches the BLAKE3 incremental compiler/test cache salted with `github.sha` so new commits continue saving updated entries:

- With `tektite.lock`: primary key `<runner.os>-<prefix>-<system>-<tektite-version>-<sha256(tektite.lock)>-<github.sha>`, with `restore-keys` falling back first to `<runner.os>-<prefix>-<system>-<tektite-version>-<sha256(tektite.lock)>-` and then to `<runner.os>-<prefix>-<system>-<tektite-version>-`.
- Without `tektite.lock`: primary key `<runner.os>-<prefix>-<system>-<tektite-version>-<github.sha>`, with `restore-keys` falling back to `<runner.os>-<prefix>-<system>-<tektite-version>-`.

## Inputs and outputs

- `version` and `sha256`: override the bundled `tektite` version (accepts 64-char hex or `sha256-...` SRI). Non-bundled versions require `sha256`.
- `manifest-file`: read `version` and `hashes.<system>` from a JSON file instead of `version`/`sha256`.
- `base-url`: HTTPS release mirror (defaults to `https://static.g7c.us/tektite`).
- `cache`, `cache-dir`, `lock-file`, `cache-key-prefix`: BLAKE3 incremental cache controls.
- Outputs: `version`, `reused`, `bin`, `cache-dir`.

## Local tests

From the repository root, run `nix run .#test` (or `bash tektite/setup/tests/setup.sh`). Tests run offline against a local `file://` mirror using disposable temp directories.
