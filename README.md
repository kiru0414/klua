![](docs/asset/logo-1.svg)
# klua

A package manager built with **C++20** and **Lua 5.4** (sol2) for **Linux and macOS** (POSIX targets).

HTTP requests, archive handling, filesystem operations, and YAML/JSON parsing run in C++20, while package resolution, providers, and lifecycle hooks are scripted in Lua. Packages are extracted into a versioned store (`~/.local/share/klua/store/...`), `~/.local/bin` holds symlinks to selected executables, and `~/.config/klua/init.lua` can customize behavior on top of the embedded baseline.

> **Demo**

![klua demo](docs/asset/demo.svg)
> **attention**

A static binary is roughly **7MB**.
A dynamic binary is roughly **1.12MB**.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/kiru0414/klua/main/install.sh | bash
```

Make sure `~/.local/bin` is on your `PATH`:

```sh
export PATH="$HOME/.local/bin:$PATH"
```

At runtime, `tar` is required for archive extraction (`unzip` is used for `.zip` assets).

## Build from source

Requirements: CMake >= 3.24, a C++20 compiler (GCC 11+ / Clang 14+), `git`, and OpenSSL development headers (`libssl-dev` on Debian/Ubuntu, `brew install openssl@3` on macOS). Additional libraries (Lua 5.4, sol2, CLI11, yaml-cpp, nlohmann/json, cpp-httplib) are fetched by CMake during configuration.

```sh
git clone https://github.com/kiru0414/klua.git
cd klua
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
./build/klua --version
```
Static Linux build:

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_EXE_LINKER_FLAGS=-static -DOPENSSL_USE_STATIC_LIBS=ON
cmake --build build -j
```

On Windows, build inside WSL.

## Basic usage

```sh
klua tap add https://example.com/klua-registry
klua install fd
klua install gh:jqlang/jq@jq-1.7.1
klua run jq --version
klua list
klua sync
klua upgrade
klua remove fd
```

## Key behaviors

- **Isolated store & link guards:** Binaries and libraries live under `~/.local/share/klua/store/...`; shared/static libraries are not symlinked into `~/.local/bin`, and PATH/protected-command checks run before linking (`--force` and `--as NAME` are supported).
- **Checksum & lockfile support:** SHA-256 checksums (`.sha256`, `.sha256sum`, `checksums.txt`) are verified before extraction (`--skip-checksum` to bypass), and `packages.lock.yaml` supports `--lock` / `--locked` workflows.
- **Customizable & recoverable `init.lua`:** Custom providers and command handlers can be added in `~/.config/klua/init.lua`. If `init.lua` errors on startup, klua falls back to the embedded baseline; `klua repair` backs up the existing file (`init.lua.bak.<timestamp>`) before restoring the baseline (`--dry-run` / `--diff` previews changes).

## Documentation

- [Getting started](getting-started.md) — XDG paths, full CLI reference, self-healing, exit codes
- [klua.yaml manifests](klua-yaml.md) — `assets`, `bins`, `configs`, `depends`, `build.steps`, `hooks`, `env`, `services`, `verify`
- [Lua API reference](lua-api.md) — globals, filesystem/HTTP/process helpers, providers, command overrides
- [Taps & registry](taps-and-registry.md) — alias sharding, shard cache, hosting a tap, contributing aliases

## Design philosophy

- **Compact single binary.** Native C++20 is limited to OS and protocol
  primitives, so the stripped Linux x86_64 release is roughly **1.12 MB**(dynamic).
  Resolution, shell integration, bundle verification and OSV payloads run
  from embedded Lua.The static binary is roughly 7MB.
- **Isolated store.** Every version is extracted intact under
  `~/.local/share/klua/store/<provider>/<user>/<repo>/<version>/`;
  `~/.local/bin` holds only symlinks to the chosen binaries.
- **No shared library pollution.** `.so`, `.so.*`, `.dylib`, `.a`, `.la` and
  `.dll` files are never linked globally. `klua run` exposes them only to the
  process it launches via `LD_LIBRARY_PATH` / `DYLD_LIBRARY_PATH`.
- **Automatic PATH conflict protection.** Before linking, klua scans `PATH`,
  warns about existing commands, refuses to shadow protected core commands
  unless `--force` is given, and supports `--as NAME` to avoid collisions.
- **Verified downloads.** Matching `.sha256`, `.sha256sum` and `checksums.txt`
  assets are checked before extraction; a mismatch aborts the install unless
  `--skip-checksum` is explicitly given. Locked installs also verify the exact
  SHA-256 recorded in `packages.lock.yaml` — trust-on-first-use is strict, so a
  changed upstream payload aborts even when the lockfile itself is untouched.
  An optional `verify:` command hook can run `cosign verify-blob`, `gpg
  --verify`, or any host tool before extraction.
- **Explicit remote-command approval.** Shell commands supplied by a remote
  `klua.yaml` (`build.steps` and `verify:`) are never run silently. Pass
  `--yes` / `-y` for automation, or confirm the printed commands interactively;
  EOF/non-interactive stdin is treated as a denial.
- **Reversible previews.** `sync --dry-run` and `upgrade --dry-run` print the
  packages, version changes and system commands they would use without
  downloading, linking or writing the lockfile.
- **Reproducible installs.** `sync --lock` records versions, asset URLs and
  digests; `sync --locked` reproduces them without release discovery and fails
  on any mismatch.
- **Parallel by default.** Registry shard fetches and multi-package archive
  downloads share a bounded C++20 worker pool (at most eight requests at a
  time), with results returned in input order.
- **Self-evolving Lua customization.** The embedded baseline is always the
  fallback; your `init.lua` can override providers, command handlers and
  linking policy at runtime. `klua repair` now backs up custom Lua instead of
  silently destroying it.

## Status

Current release: **v1.0.0 (Milestone 4+)**.

Milestones 1–4 are implemented, alongside the historical v0.4.0–v0.9.1
releases:

**Milestone 1 — core skeleton**

- CMake build that embeds `builtin/default_init.lua` into a generated
  `embedded_assets.hpp` raw string literal.
- CLI11 subcommands: `install` / `i`, `add`, `sync`, `upgrade`, `repair`,
  `tap`, `list`.
- sol2 engine with self-healing startup: the embedded Lua baseline loads
  first, then `~/.config/klua/init.lua` runs in a protected call. If the user
  file has syntax or runtime errors, klua prints a clear English diagnostic
  and falls back to the embedded defaults.
- `klua repair` restores `~/.config/klua/init.lua` from the embedded baseline
  (implemented natively, so it works even when Lua is broken). It backs up
  the existing file to `~/.config/klua/init.lua.bak.<timestamp>` first and
  prints the backup path. `klua repair --dry-run` (`--diff`) previews the
  backup path and a unified diff without changing any files.

**Milestone 2 — fetcher & installer**

- Native HTTPS client (cpp-httplib + OpenSSL): `klua.http_get`,
  `klua.http_head_redirect`, `klua.download` (streaming, redirect-following),
  `klua.sha256` (OpenSSL EVP).
- Archive extraction via system `tar`/`unzip` (`.tar.gz`, `.tar.xz`,
  `.tar.bz2`, `.tar`, `.zip`) with automatic single-top-level-directory
  stripping; POSIX symlinks and `chmod +x` handled natively.
- Alias sharding: bare targets resolve through `v1/<first_char>.yaml`
  fetched from configured registries / taps and parsed in-memory (yaml-cpp).
- `gh:user/repo[@tag]`: latest tag discovered from the
  `releases/latest` HTTP redirect, assets parsed from
  `releases/expanded_assets/<tag>`; the REST API is only a fallback. Asset
  scoring by OS/arch, download into the cache, checksum verification, intact
  extraction into `~/.local/share/klua/store/gh/<user>/<repo>/<version>/`,
  binary discovery (ELF/Mach-O magic or exec bits), symlink into
  `~/.local/bin/`.
- `gl:` (GitLab releases) and `url:` (direct download) providers.
- `klua tap add/remove/list` manages registries in `taps.yaml` (deduplicated).
- `klua list` enumerates installed packages from the store.

**Milestone 3 — manifests, sync & release readiness**

- In-repo `klua.yaml` manifests (checked before release heuristics):
  `assets` (glob patterns), `bins` (explicit binaries to link), `configs`
  (files copied to user locations, `~` supported), `build.steps` (source
  build via `git clone` when no suitable release asset exists).
- `klua add <target...>` records targets in `packages.yaml` (deduplicated).
- `klua sync [path_or_url]` installs the declared set; defaults to
  `~/.config/klua/packages.yaml`, follows `includes:` recursively with
  cycle protection, and deduplicates entries.
- `klua upgrade [target...]` reinstalls latest releases and reports version
  changes; without arguments it upgrades every installed gh/gl package.
- `klua remove <target...>` (`rm`, `uninstall`) deletes `~/.local/bin`
  symlinks, the store directory, and matching `packages.yaml` entries.
- `klua init-manifest [--force]` generates a starter `klua.yaml`.
- Official registry default:
  `https://raw.githubusercontent.com/kiru0414/klua-registry/main`
  (githubusercontent.com). Starter shard content lives in
  `registry-template/v1/` — copy the `v1/` contents to the **root** of the
  `klua-registry` repository (not the `registry-template/` wrapper).
- `.github/workflows/release.yml` builds static Linux binaries (x86_64 +
  arm64) and macOS binaries (x86_64 + arm64) on `v*` tags and attaches
  them to the GitHub release.

**v1.0.0 — Milestone 4+: safe mutations, shell integration & ecosystem tooling**

- Ships as a single stripped binary of roughly **1.12 MB** on Linux x86_64.
  The native layer stays limited to OS primitives (flock, atomic rename,
  chmod, HTTP/TLS, YAML, CLI) while SemVer resolution, completion, hooks,
  bundle verification and OSV payloads live in embedded Lua.
- Native RAII `flock` on `~/.cache/klua/klua.lock` wraps every mutating
  command. Nested dependency installs reuse the same lock, and a blocked
  command prints `Waiting for lock...` instead of racing another klua.
- `klua pin <target>@<version>` / `klua unpin <target>` persist `pin: true`
  in `packages.yaml`; `klua rollback` restores the previous compact snapshot
  from `~/.local/share/klua/history.yaml`.
- HTTP honours `HTTPS_PROXY`, `HTTP_PROXY` and `NO_PROXY`; transient socket
  errors, timeouts, `429` and `5xx` responses retry three times with
  500 ms / 1 s / 2 s backoff. Tokens come from `GITHUB_TOKEN` /
  `GITLAB_TOKEN`, then `gh auth token` / `glab auth token`, then the
  SSH/git credential fallback.
- `klua completion <bash|zsh|fish>` emits dynamic completion including
  installed store packages and flags (`--force`, `--yes`, `--purge`,
  `--dry-run`). `klua hook <shell>` installs the lazy shell hook, and
  `klua env` prints scoped exports for `.klua-version` and the nearest
  parent `klua.yaml`; `eval "$(klua env)"` never touches `~/.local/bin`.
- The Lua dependency resolver understands `^`, `~`, `>=`, `<=`, `=` and
  exact tags, includes transitive `depends:`, detects cycles, selects
  compatible versions greedily and topologically orders installs.
- Lifecycle hooks (`pre_install`, `post_install`, `pre_remove`,
  `post_remove`) receive `KLUA_PKG_DIR` / `KLUA_PKG_VERSION` and require
  interactive approval or `--yes` / `--force` for remote manifests.
- Config destinations are recorded with SHA-256 digests in
  `packages.lock.yaml`; locally modified configs are skipped unless
  `--force` / `--purge`. Resolver-installed packages carry
  `auto_installed: true`, so `klua autoremove` removes only unused
  automatic dependencies after confirmation.
- `klua self-update [tag]` downloads the matching host asset from
  `gh:kiru0414/klua`, verifies its SHA-256, stages it on the same
  filesystem and atomically renames it over the running executable.
- `klua export <bundle.tar.gz>` / `klua import <bundle.tar.gz>` create and
  verify offline tar bundles listing every payload with SHA-256 plus a
  manifest digest; imports restore store files, symlinks, configs and state
  without network access.
- `klua services <start|stop|restart|list|enable|disable> [pkg]` manages
  systemd user units on Linux and LaunchAgents on macOS from manifest
  `services:` declarations.
- `klua audit [target...]` builds an OSV `querybatch` payload in Lua, posts
  it with `klua.http_post` and reports known vulnerabilities for installed
  or requested packages.
- Any target or manifest text that is non-English or has an unexpected
  format is skipped with the exact warning
  `Warning: skipping '<target>' due to non-English or unexpected format. Use --force to override.`
  and never silently executed; `--force` overrides the guard.

**v0.4.0 — conflict safety, isolated execution & management**

- Before linking, klua scans `PATH`, refuses to shadow protected core
  commands (`git`, `curl`, `python`, `python3`, `apt`, `sudo`, `klua`, …) and
  warns about existing binaries. The package still installs into the store;
  `klua install --force` explicitly overrides either guard, and
  `klua install --as NAME` chooses the command name for the primary binary.
- Shared/static libraries (`.so`, `.so.*`, `.dylib`, `.a`, `.la`, `.dll`) are
  never linked into `~/.local/bin/` — they remain isolated inside the store.
- `klua run <target> [args...]` stages a missing package in the store without
  creating links, then executes its binary with store `bin` directories on
  `PATH` and store libraries on `LD_LIBRARY_PATH` / `DYLD_LIBRARY_PATH`.
- `klua search <query>` searches all registry shards (`a`–`z` plus `_`);
  `klua info <target>` reports resolution, installed versions, store path,
  links and release metadata; `klua cleanup` prunes old versions, broken or
  library links and caches; `klua doctor` checks dirs, PATH, registries and
  links.
- Levenshtein typo hints cover subcommands (`install`, `run`, `search`,
  `info`, `cleanup`, `doctor`, `remove`/`rm`/`uninstall`, …), flags
  (`--force`, `--as`, `--no-cache`, `--skip-checksum`, `--dry-run`, …) and
  registry aliases — a mistyped
  `klua serach jq` suggests `search`.
- `klua repair` is non-destructive by default: it backs up custom Lua to
  `init.lua.bak.<timestamp>` and prints the path; `--dry-run` / `--diff`
  shows the backup path and a unified diff without changing any files.

**v0.5.0 — zero-rate-limit resolution, shard cache & checksums**

- GitHub installs no longer call `api.github.com` first: a HEAD redirect on
  `https://github.com/<user>/<repo>/releases/latest` yields the tag, and
  `releases/expanded_assets/<tag>` supplies download links. Pinned tags skip
  the redirect entirely. The REST API remains a fallback and automatically
  sends `Authorization: Bearer` when `GITHUB_TOKEN` or `GH_TOKEN` is set.
- Registry shards are cached under `~/.cache/klua/shards/` for one hour by
  default (`klua.shard_ttl` in `init.lua`). `--no-cache` forces a refetch;
  stale cache entries are reused with a warning if the network fails.
- The selected release asset is hashed with `klua.sha256` and compared with a
  matching `.sha256`, `.sha256sum` or `checksums.txt` asset before extraction.
  Mismatches abort with a clear error; `--skip-checksum` explicitly bypasses
  verification. GitLab releases use the same verification path.
- `--no-cache` and `--skip-checksum` are accepted by `install`, `run`,
  `search`, `info`, `cleanup`, `doctor`, `sync`, `upgrade` and `remove`, and
  are covered by Levenshtein typo hints.

**v0.6.0 — batched system delegation, CI tokens & lockfiles**

- `sys:pkg1,pkg2,...` (and `apt:`, `dnf:`, `yum:`, `pacman:`, `apk:`, `brew:`)
  checks package status first and installs every missing package in **one**
  manager command instead of invoking `sudo` per package. `klua.yaml`
  `depends:` uses the same queue, and already-installed packages are skipped.
  `klua.system.manager`, `.status()` and `.install()` can override detection.
- The native HTTP client sends `Authorization: Bearer` to `api.github.com`
  when `GITHUB_TOKEN`/`GH_TOKEN` is set, and `PRIVATE-TOKEN` plus Bearer to
  GitLab API endpoints when `GITLAB_TOKEN` is set.
  `KLUA_GITHUB_API_HOST` / `KLUA_GITLAB_API_HOST` enable the same behavior for
  trusted self-hosted mirrors; tokens are never sent to raw files or downloads.
- `packages.lock.yaml` records each resolved target's provider, version, asset
  URL and SHA-256. `sync --lock` writes it; `sync --locked` requires it,
  skips web/API release discovery and verifies the recorded digest before
  extraction. `install --lock` / `install --locked` work the same way.
- The starter registry now includes `ripgrep`, `fd`, `bat`, `eza`, `fzf`,
  `zoxide`, `starship`, `neovim`/`nvim`, `gh`, `lazygit` and `glab`.

**v0.7.0 — parallel batching, resilient resolution & signature hooks**

- Native `klua.http_get_batch(urls)` and `klua.download_batch(items)` use a
  bounded C++20 thread pool (max 8 workers, one `httplib::Client` per worker).
  `klua search` fetches missing shards in parallel; `klua sync` and
  `klua upgrade` download all resolved archives concurrently. Results always
  preserve the caller's input order.
- GitHub release resolution is now a fail-safe three-tier chain: the
  `releases/expanded_assets/<tag>` HTML scraper, then `releases.atom`, then the
  REST API. A page that parses to **zero** assets is treated as a failure, so
  it can no longer masquerade as an empty but successful release.
- `packages.lock.yaml` is enforced as a trust-on-first-use pin: `sync --locked`
  re-hashes the downloaded asset and aborts on any mismatch, preventing silent
  upstream tampering. `--locked` cannot be combined with `--skip-checksum`.
- An optional `verify:` command (in `klua.yaml` or `klua.verify.command` in
  `init.lua`) runs after checksum verification and before extraction. Place
  `{payload}`, `{asset}`, `{version}`, `{target}` and `{sha256}` in the command
  template; a Lua `klua.verify.hook(context)` may inspect or reject the payload
  directly. Verification fails closed.

  **v0.8.0 — explicit approval, previews & drift reporting**

- `install`, `remove`, `run`, `sync` and `upgrade` accept `--yes` / `-y`.
  Remote `klua.yaml` `build.steps` and manifest `verify:` commands are printed
  and must be approved interactively or with this flag; a denial fails the
  install before any clone, build step or verification command runs.
- `remove` prunes matching `packages.lock.yaml` entries even without `--lock`,
  so a later `sync --locked` cannot resurrect a package you deliberately
  removed. The baseline also exposes `klua.lockfile.prune(removed)` for custom
  command handlers.
- `run --upgrade` (alias `run --latest`) ignores a pinned `@tag`, stages the
  newest release store-only, and then executes it. Flags after the target are
  still forwarded to the package binary, not consumed by klua.
- `url:` store paths are keyed by a 12-character SHA-256 prefix of the full
  canonical URL: `store/url/<host>/<stem>-<url-hash>/direct`. Different URLs
  with the same host and filename no longer collide in `info`, `remove` or
  `klua run`.
- `klua outdated [targets...]` compares installed `gh:` / `gl:` versions with
  the newest release and lists available upgrades.
- `sync --dry-run` and `upgrade --dry-run` preview actions, version changes and
  generated `sys:` commands without changing the store, links or lockfile.
  `--dry-run` cannot be combined with `--lock`.


**v0.9.0 — version selection & offline switching**

- `klua install --dry-run <target>` now prints a clean preview: the resolved
  package, its version and the planned `sys:` commands. It never modifies the
  store, links or `packages.lock.yaml`.
- Linux system package managers (`apt`/`apt-get`, `dnf`, `yum`, `pacman`,
  `apk`) are automatically prefixed with `sudo` when the user is not root and
  `sudo` is available. Homebrew (`brew`) is never elevated.
- HTTP downloads and release discovery follow `301/302/307/308` redirects
  across hosts, sending `User-Agent: klua/<version>` on every hop and dropping
  API tokens when the host or API path changes. This fixes `HTTP 403` on
  GitHub repo renames and githubusercontent S3 URLs.
- `@VERSION` pins work for aliases too: `klua install rg@14.0.0` resolves the
  alias first and then pins that release.
- `klua versions <target>` lists available releases from the GitHub/GitLab
  API, marking installed, active and pinned versions. When the API is
  unavailable it falls back to locally installed versions.
- `klua install --select <target>` shows a numbered release menu and installs
  the pinned version you choose (requires a TTY/stdin answer).
- `klua use <target>@<version>` relinks instantly **offline** to an installed
  version: no download, API call or store extraction. It reuses the exact link
  set recorded at install time, falling back to executable discovery when no
  snapshot exists.
- `klua remove <target>@<version>` removes only that stored version and
  relinks the newest remaining one. Removing the last version prunes symlinks
  and package/lock entries as before, and a stale `--locked` pin for the
  removed version is dropped.

**v0.9.1 — system tracking, API-free version discovery & safer lifecycle**

- System-delegated packages are now tracked. Installing `sys:<pkg>` or an
  explicit manager scheme (`apt:`, `apt-get:`, `dnf:`, `yum:`, `pacman:`,
  `apk:`, `brew:`) records a lightweight marker at
  `~/.local/share/klua/store/sys/<manager>/<pkg>/`. `klua list` shows entries
  such as `sys:ffmpeg (apt)`. `klua remove sys:<pkg>` unifies removal by
  invoking the recorded manager's uninstaller (with sudo for non-root Linux
  managers) and deleting the marker.
- `klua versions` and `klua install --select` discover GitHub releases without
  touching the REST API first: they try `releases.atom`, then the releases web
  page, and only fall back to `api.github.com` if both fail. This avoids the
  60-request/hour unauthenticated API limit.
- `.klua-links` snapshots now store `<link_name>=<relative_target_path>` pairs,
  so `klua install --as jq2 ...` keeps the custom `jq2` name when switching
  versions with `klua use`. Legacy snapshots without `=` are still understood.
- `klua cleanup` no longer deletes non-latest versions blindly: it protects
  versions currently active via `~/.local/bin` symlinks and versions pinned in
  `packages.lock.yaml`, while still removing genuinely old unprotected ones.
- klua registry update. It about a total of 200(1chara)*25(ex:a-z,_)


See `AGENTS.md` for the full roadmap.

## Testing

```sh
bash tests/test_milestone1.sh   # offline: CLI, repair, self-healing, XDG
bash tests/test_milestone2.sh   # network: taps, alias sharding, real installs
bash tests/test_milestone3.sh   # add/sync/upgrade + local manifest & build tests
bash tests/test_ux.sh           # remove, CLI/alias typo suggestions
bash tests/test_v04.sh          # offline: conflict safety, run, management, repair
bash tests/test_v05.sh          # offline: API-free GitHub, shard cache, SHA-256
bash tests/test_v06.sh          # offline: sys batching, tokens, lockfiles
bash tests/test_v07.sh          # offline: parallel batches, 3-tier fallback, TOFU, verify
bash tests/test_v08.sh          # offline: approvals, pruning, run refresh, outdated, dry-run
bash tests/test_milestone4.sh   # offline: locks, pins, shell integration, bundles, services, audit
bash tests/test_v091.sh         # offline: sys tracking, API-free versions, snapshots, cleanup
```

## Building (Linux / macOS)

Requirements: CMake >= 3.24, a C++20 compiler (GCC 11+ / Clang 14+), git.
All other dependencies (Lua 5.4, sol2, CLI11) are fetched automatically via
CMake `FetchContent` — no system packages needed.

```sh
cmake -S . -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build -j
./build/klua --version
```

On Windows, build inside WSL (the project targets POSIX only):

```sh
wsl bash -c "cmake -S . -B build && cmake --build build -j"
```

## Usage

```sh
klua tap add https://example.com/klua-registry  # register an alias registry
klua install fd               # alias sharding -> v1/f.yaml -> gh:sharkdp/fd
klua install gh:jqlang/jq     # direct GitHub Releases install
klua i gh:jqlang/jq@jq-1.7.1  # pinned tag
klua install rg@14.0.0       # pin a release through an alias
klua install --dry-run fd    # preview resolved package, version, sys commands
klua install --select jq     # numbered release menu; Atom/web first, API last
klua versions jq             # list releases Atom/web-first; mark installed/active/pinned
klua use jq@jq-1.7.1         # offline relink; preserves --as link names
klua install --force git      # override shadowing/protected-command guard
klua install --as jq2 jq      # link as ~/.local/bin/jq2; name survives klua use
klua install --no-cache fd    # refetch the registry shard instead of using cache
klua install --skip-checksum jq  # bypass SHA-256 verification (explicit)
klua install --yes gh:user/repo  # approve remote build.steps / verify commands
klua install sys:git,curl     # skip installed packages; batch the rest
klua install sys:ffmpeg       # delegate and record a lightweight sys marker
klua sync --lock              # write versions, URLs and digests to the lockfile
klua sync --locked            # reproduce exactly; abort on any hash mismatch
klua sync --dry-run           # preview packages and sys commands; change nothing
klua install --locked gh:jqlang/jq  # TOFU: verify against the locked digest
klua run jq --version         # execute from the store, no global symlink
klua run --upgrade jq         # stage the newest release, then run it
klua run --latest gh:user/repo # alias for --upgrade
klua outdated                 # list installed gh/gl packages with newer releases
klua search jq                # search alias shards across all registries
klua info jq                  # resolution, versions, links, release metadata
klua cleanup                  # prune old unprotected versions; keep active/locked ones
klua doctor                   # diagnose dirs, PATH, registries, links
klua add gh:jqlang/jq fd      # record targets in packages.yaml
klua sync                     # install everything in packages.yaml
klua sync https://host/dotfiles.yaml  # remote source, follows includes:
klua upgrade --dry-run        # preview version changes and sys commands
klua upgrade                  # upgrade all installed packages
klua remove fd                # delete links, store dir, packages.yaml + lock entries
klua remove sys:ffmpeg        # uninstall via recorded manager (sudo on Linux); drop marker
klua remove jq@jq-1.7.1       # remove one version; relink the newest
klua rm gh:jqlang/jq          # alias of remove
klua uninstall url:https://host/tool.tar.gz  # alias of remove
klua list                     # store packages + sys:<pkg> (<manager>) markers
klua pin fd@10.2.0            # persist a pin in packages.yaml
klua unpin fd                 # remove the pin
klua rollback                 # restore the previous history snapshot
klua completion bash          # dynamic shell completion script
klua hook zsh                 # shell hook that loads klua env
eval "$(klua env)"            # scoped .klua-version / klua.yaml exports
klua autoremove               # remove unused auto-installed dependencies
klua export klua-bundle.tar.gz   # verified offline bundle
klua import klua-bundle.tar.gz   # verify and restore a bundle
klua services enable gh:user/daemon  # systemd user unit / LaunchAgent
klua audit                    # query OSV for known vulnerabilities
klua self-update              # verify and atomically replace this binary
klua init-manifest            # starter klua.yaml for a package repo
klua repair                   # back up and restore a clean init.lua
klua repair --dry-run         # preview backup path and diff, change nothing
```

## Layout (XDG)

| Purpose | Path                                            |
| ------- | ----------------------------------------------- |
| Config  | `~/.config/klua/` (`init.lua`, `packages.yaml`, `packages.lock.yaml`, `taps.yaml`) |
| Store   | `~/.local/share/klua/store/<provider>/<user>/<repo>/<version>/` |
| URL store | `~/.local/share/klua/store/url/<host>/<stem>-<url-hash>/direct/` |
| Bin     | `~/.local/bin/` (symlinks into the store)       |
| Cache   | `~/.cache/klua/` (`downloads/`, `checksums/`, `build/`, `shards/`) |

The `<url-hash>` is the first 12 hex characters of the SHA-256 of the full
canonical download URL, so same-named files from different paths stay isolated.

Libraries are never linked into `~/.local/bin/`; they stay inside the store
and are exposed to `klua run` via `LD_LIBRARY_PATH` / `DYLD_LIBRARY_PATH`.

`XDG_CONFIG_HOME`, `XDG_DATA_HOME` and `XDG_CACHE_HOME` overrides are honored.

## Customization

Edit `~/.config/klua/init.lua` to register custom providers or override
command handlers:

```lua
klua.register_provider("my", function(rest, target)
    klua.info("custom provider handling " .. target)
    return 0
end)
```

Native primitives available to Lua: `klua.info/warn/error`,
`klua.file_exists/is_dir/is_executable/read_file/write_file/mkdir/copy/remove/list_dir`,
`klua.find_executables`, `klua.readlink`, `klua.env`, `klua.exec`,
`klua.confirm`, `klua.register_provider`,
`klua.http_get/http_get_batch/http_head_redirect/download/download_batch`,
`klua.sha256/sha256_text`, `klua.extract/is_archive`, `klua.symlink`,
`klua.chmod_exec`, `klua.json_parse/yaml_parse`, `klua.platform`, `klua.paths`,
`klua.version`.
Set `klua.shard_ttl` to change the one-hour cache lifetime and
`klua.cli_flags` to inspect `--no-cache`, `--skip-checksum`, `--lock`,
`--locked`, `--yes`, `--latest`, `--upgrade` and `--dry-run` from your own
handlers. `klua.system` can override system-package detection/status/installation,
and `klua.lockfile` exposes the parsed lock entries plus
`require/get/record/verify/save/prune` helpers. Set `klua.install_opts =
{ force = ..., link = ..., as = ... }` in a custom handler to control conflict
overrides, rename the primary link, or request a store-only (run-only)
install. This is the "self-evolving" part: rebind `klua.commands.<name>` or
register a provider in `init.lua` and the CLI immediately behaves differently.
