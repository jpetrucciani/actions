# Setup jix

A composite GitHub Action that installs a SHA-256-verified static `jix` binary (`jix`, `jix-lsp`, and `jix-comma`), optionally sets up Nix through [`nix/setup`](../../nix/setup/) for builds that need `nix-daemon`, and wires split GitHub Actions caches for `jix`.

Prebuilt binaries support `x86_64-linux`, `aarch64-linux`, and `aarch64-darwin`. By default the action downloads the bundled, checksum-pinned `jix` 0.5.1 release from `static.g7c.us` (falling back to GitHub Releases on network failure) and verifies its SHA-256 before placing it on `PATH`.

## Usage

### Nix + `jix` (for builds and checks that need `nix-daemon`)

```yaml
- uses: jpetrucciani/actions/jix/setup@<commit-sha>
  with:
    cache: true
- run: jix flake check --no-build --no-write-lock-file
- run: jix build --no-link --no-write-lock-file --cache .#default
```

### Nix-less mode (fast pure evaluation or `flake update`, no Nix install)

```yaml
- uses: jpetrucciani/actions/jix/setup@<commit-sha>
  with:
    install-nix: false
    no-nix: true
    cache: true
- run: jix eval --json --no-write-lock-file --cache .#lib.customPackageDrvPaths.x86_64-linux
```

### Pinning from an in-repo manifest

Repositories that already track `jix-static.json` (with `version` and per-system `hashes`) can stay in lockstep with their own pin:

```yaml
- uses: jpetrucciani/actions/jix/setup@<commit-sha>
  with:
    manifest-file: pkgs/cli/jix-static.json
    cache: true
```

## Caching behavior

When `cache: true` is enabled, the action sets `JIX_CACHE_DIR` (defaulting to `${{ runner.temp }}/jix-cache`) and caches two distinct layers under that directory with exact keys (no prefix `restore-keys`):

1. **`flake-sources/` (`cache-sources: true`)** — keyed on `<runner.os>-<prefix>-sources-<sha256(flake.lock)>`. Caching unpacked locked inputs avoids redownloading and re-hashing `nixpkgs` across shards and keeps L2 virtual-store validation intact on fresh runners, while omitting `restore-keys` prevents stale `nixpkgs` trees from accumulating across `flake.lock` bumps.
2. **`eval.redb` (L1.5) and `l2/` (`cache-eval: true`)** — keyed on `<runner.os>-<prefix>-eval-<system>-<jix-version>-<sha256(flake.lock)>`, isolating bytecode codec and L2 schema changes across `jix` upgrades.

For cold-start L1.5 warmup immediately after a `flake.lock` bump, pass `l15-cache-url` to export `JIX_L15_CACHE_URL` for `jix`'s one-time `.jixl15.gz` bootstrap.

## Inputs and outputs

- `version` and `sha256`: override the bundled `jix` version (accepts 64-char hex or `sha256-...` SRI). Non-bundled versions require `sha256`.
- `manifest-file`: read `version` and `hashes.<system>` from a JSON file instead of `version`/`sha256`.
- `base-url`: HTTPS release mirror (defaults to `https://static.g7c.us/jix`).
- `install-nix`: defaults to `true`. Set to `false` to skip [`nix/setup`](../../nix/setup/).
- `no-nix`: defaults to `false`. Set to `true` to export `JIX_NO_NIX=1`.
- `use-g7c-cache`, `extra-nix-config`, `github-token`, `trust-runner`: forwarded to [`nix/setup`](../../nix/setup/) when `install-nix: true`. When `install-nix: false`, `github-token` is written to `NIX_CONFIG` `access-tokens` so `jix` authenticates GitHub fetches.
- `cache`, `cache-sources`, `cache-eval`, `cache-dir`, `flake-lock`, `cache-key-prefix`, `l15-cache-url`: cache controls.
- Outputs: `version`, `reused`, `bin`, `cache-dir`, `nix-version`, `nix-reused`.

## Local tests

From the repository root, run `nix run .#test` (or `bash jix/setup/tests/setup.sh`). Tests run offline against a local `file://` mirror using disposable temp directories.
