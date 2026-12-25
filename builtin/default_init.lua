-- klua built-in baseline logic.
--
-- This file is embedded into the klua binary at build time. It is always
-- loaded first on startup, and it is the clean fallback used when the user's
-- ~/.config/klua/init.lua fails to load. `klua repair` restores this exact
-- content into the user's init.lua.
--
-- Native primitives provided by the C++ core (see src/lua_engine.cpp):
--   klua.version, klua.paths, klua.platform(), klua.cwd()
--   klua.info / klua.warn / klua.error
--   klua.file_exists / klua.is_dir / klua.is_executable
--   klua.read_file / klua.write_file / klua.mkdir
--   klua.copy / klua.remove / klua.list_dir / klua.find_executables
--   klua.readlink / klua.env / klua.exec / klua.register_provider
--   klua.confirm / klua.prompt (interactive input, nil on EOF)
--   klua.http_get / klua.http_head_redirect / klua.download
--   klua.system (optional manager overrides), klua.lockfile
--   klua.sha256 / klua.extract / klua.is_archive
--   klua.symlink / klua.chmod_exec / klua.json_parse / klua.yaml_parse
--   klua.http_post / klua.with_lock / klua.warn_exact / klua.rename
--   klua.temp_path_near / klua.exe_path

klua.providers = klua.providers or {}
klua.commands = klua.commands or {}

-- Install-time options, consumed by the safe linking helpers below.
--   force: link even when the name conflicts with a system/protected command
--   link:  false to stage a package in the store without touching ~/.local/bin
--   as:    link the primary binary under this name instead of its own basename
klua.install_opts = klua.install_opts or {}

-- Official registry (hosted on githubusercontent.com via the klua-registry
-- repository). Users can extend this list in their init.lua; `klua tap add
-- <url>` appends to taps.yaml, which takes precedence over the defaults.
klua.registries = klua.registries or {
    "https://raw.githubusercontent.com/kiru0414/klua-registry/main",
}

-- Service endpoints. Overridable in init.lua for mirrors or testing.
klua.github_api = klua.github_api or "https://api.github.com"
klua.gitlab_api = klua.gitlab_api or "https://gitlab.com/api/v4"
klua.raw_github = klua.raw_github or "https://raw.githubusercontent.com"
klua.raw_gitlab = klua.raw_gitlab or "https://gitlab.com"
klua.github_clone = klua.github_clone or "https://github.com"
klua.gitlab_clone = klua.gitlab_clone or "https://gitlab.com"
-- Web endpoints used for API-free release discovery (overridable in tests).
klua.github_web = klua.github_web or "https://github.com"
-- Vulnerability database endpoint (overridable in init.lua or tests).
klua.osv_api = klua.osv_api or "https://api.osv.dev/v1"

-- Registry shard cache: one-hour TTL by default. Set klua.shard_ttl in
-- init.lua to change it, or pass --no-cache to force a fresh fetch.
klua.shard_ttl = klua.shard_ttl or 3600
klua.cli_flags = klua.cli_flags or {}

-- System package delegation can be configured in init.lua with:
--   klua.system.manager     -- "apt", "dnf", "yum", "pacman", "apk" or "brew"
--   klua.system.status(pkg) -- true/0 when installed (custom predicate)
--   klua.system.install(pkgs) -- install the whole missing batch (custom hook)
-- Otherwise the manager is detected at runtime and sudo is used when needed.
klua.system = klua.system or {}

-- Reproducible lock state, populated lazily from packages.lock.yaml.
klua.lockfile = klua.lockfile or {}

-- Optional signature/artifact verification hooks. A manifest `verify:` field
-- takes precedence; this table can provide a global command and/or Lua hook.
klua.verify = klua.verify or {}

-- v0.8.0 policy state: remote commands are approved once per invocation with
-- --yes/-y or an explicit interactive confirmation. `last_install_version`
-- lets `upgrade --dry-run` report the version a provider would install.
local remote_consent = false
local last_install_version = nil

-- Forward declarations: dependency hooks and the system batch flusher are
-- defined below but called from the release providers.
local install_one
local install_dependencies
local flush_system_packages
local lock_entry_for
local record_lock_entry
local verify_locked_digest
local resolve_alias
local store_path_for
local linked_binaries
local package_dir_for
local save_link_snapshot
local resolve_target
local github_release_versions
local gitlab_release_versions
local set_lock_metadata
local get_lock_metadata
local config_expected_digest
local record_config_digest
local run_lifecycle
local save_manifest
local load_saved_manifest
local validate_manifest_doc
local natural_version_less
local current_version
local installed_packages
local snapshot_state

-- ---------------------------------------------------------------------------
-- Small helpers
-- ---------------------------------------------------------------------------

local function basename(path)
    return string.match(path, "([^/]+)$") or path
end

local function dirname(path)
    return string.match(path, "^(.*)/[^/]*$") or "."
end

local function strip_trailing_slash(url)
    return (string.gsub(url, "/+$", ""))
end

local function dedupe(list)
    local seen, result = {}, {}
    for _, value in ipairs(list) do
        if not seen[value] then
            seen[value] = true
            result[#result + 1] = value
        end
    end
    return result
end

-- Classic Levenshtein distance (two-row, O(n*m) time, O(m) space).
local function levenshtein(a, b)
    local la, lb = #a, #b
    local prev = {}
    for j = 0, lb do
        prev[j] = j
    end
    for i = 1, la do
        local cur = { [0] = i }
        local ai = string.byte(a, i)
        for j = 1, lb do
            local cost = (ai == string.byte(b, j)) and 0 or 1
            local deletion = prev[j] + 1
            local insertion = cur[j - 1] + 1
            local substitution = prev[j - 1] + cost
            cur[j] = math.min(deletion, insertion, substitution)
        end
        prev = cur
    end
    return prev[lb]
end

-- Pick the closest candidate within a length-relative threshold.
local function closest_match(target, candidates, threshold_divisor)
    local best, best_distance = nil, math.huge
    for _, candidate in ipairs(candidates) do
        local distance = levenshtein(target, candidate)
        if distance < best_distance then
            best, best_distance = candidate, distance
        end
    end
    local threshold = math.max(1, math.floor(#target / (threshold_divisor or 3)))
    if best and best_distance <= threshold then
        return best
    end
    return nil
end

-- POSIX shell quoting for commands passed to klua.exec.
local function shq(value)
    return "'" .. string.gsub(value, "'", "'\\''") .. "'"
end

local function expand_home(path)
    if string.sub(path, 1, 2) == "~/" then
        local home = klua.env("HOME") or ""
        return home .. string.sub(path, 2)
    end
    return path
end

-- Version-aware target helpers ----------------------------------------------
-- A target can carry an explicit release pin: `gh:user/repo@v1.2.3` or
-- `alias@v1.2.3`. Scheme targets keep the suffix in `rest` because the
-- providers already parse it; aliases need the suffix re-attached after the
-- registry lookup.

local function split_at_tag(value)
    if type(value) ~= "string" then
        return value, nil
    end
    local name, tag = string.match(value, "^([^@]+)@(.+)$")
    if name then
        return name, tag
    end
    return value, nil
end

-- Resolve an alias that may include an @tag. Returns the full scheme target.
local function resolve_versioned_alias(arg)
    local name, tag = split_at_tag(arg)
    local resolved, err, candidates = resolve_alias(name or arg)
    if not resolved then
        return nil, err, candidates
    end
    if tag then
        resolved = resolved .. "@" .. tag
    end
    return resolved
end

-- v0.8.0 policy helpers -----------------------------------------------------

local function dry_run()
    return (klua.cli_flags or {}).dry_run == true
end

local function dry_run_notice(message)
    klua.info("dry-run: " .. message)
end

-- Ask before executing shell commands that came from a remote klua.yaml.
-- Locally configured init.lua hooks are trusted; remote ones are not.
local function confirm_remote_commands(label, commands)
    local flags = klua.cli_flags or {}
    if flags.yes or flags.force or remote_consent then
        return true
    end
    klua.warn("remote klua.yaml wants to execute " .. label .. ":")
    for _, command in ipairs(commands) do
        klua.warn("  " .. tostring(command))
    end
    if klua.confirm("execute these remote commands? [y/N] ") then
        remote_consent = true
        klua.info("remote commands approved")
        return true
    end
    klua.error("refusing remote " .. label .. " without confirmation (pass --yes / -y / --force)")
    return false
end

-- ---------------------------------------------------------------------------
-- English/format guardrail (Milestone 4)
--
-- Untrusted input (package targets, sync entries and manifest fields) is
-- checked before anything is installed or executed. The warning text is part
-- of the public contract, so it is emitted verbatim without the usual
-- "warning: " prefix. Items are skipped; --force is an explicit override.
-- ---------------------------------------------------------------------------

local function force_enabled()
    return (klua.cli_flags or {}).force == true
end

local function has_non_ascii(value)
    return string.find(value, "[\128-\255]") ~= nil
end

local function valid_text(value)
    if type(value) ~= "string" or value == "" then
        return false
    end
    return not has_non_ascii(value) and string.find(value, "[%c]") == nil
end

local function guardrail_skip(target)
    klua.warn_exact("Warning: skipping '" .. tostring(target)
        .. "' due to non-English or unexpected format. Use --force to override.")
end

local function valid_target_text(target)
    if not valid_text(target) then
        return false
    end
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    if scheme then
        if scheme == "url" then
            return string.match(rest, "^https?://[%w%.%-]+[%d%a%/%.%-%+_%?%=&~:#@]+$") ~= nil
        end
        return string.match(rest, "^[%w%.%/%-+%@:%?%=&~,]+$") ~= nil
    end
    local name, tag = split_at_tag(target)
    if not name or string.match(name, "^[%w][%w%.%-_]*$") == nil then
        return false
    end
    if tag and string.match(tag, "^[%w%.%-+%_]+$") == nil then
        return false
    end
    return true
end

local function check_target(target)
    if valid_target_text(target) or force_enabled() then
        return true
    end
    guardrail_skip(target)
    return false
end

validate_manifest_doc = function(doc)
    if type(doc) ~= "table" then
        return false
    end
    local known = {
        assets = true,
        bins = true,
        configs = true,
        build = true,
        depends = true,
        env = true,
        services = true,
        hooks = true,
        lifecycle = true,
        audit = true,
        version = true,
        name = true,
        verify = true,
        _raw = true,
    }
    local function check_node(node)
        if type(node) == "string" then
            return valid_text(node)
        elseif type(node) == "number" or type(node) == "boolean" then
            return true
        elseif type(node) == "table" then
            for key, value in pairs(node) do
                if type(key) == "string" and not valid_text(key) then
                    return false
                end
                if not check_node(value) then
                    return false
                end
            end
            return true
        end
        return node == nil
    end
    for key, value in pairs(doc) do
        if type(key) ~= "string" or not known[key] then
            return false
        end
        if not check_node(value) then
            return false
        end
    end
    return true
end

-- Lifecycle hooks are opt-in shell commands from klua.yaml. Remote manifests
-- require the same approval as build.steps; locally trusted hooks may set
-- _trusted = true in init.lua overrides.
local function lifecycle_commands(manifest, phase)
    local hooks = manifest and (manifest.hooks or manifest.lifecycle)
    local value = hooks and hooks[phase]
    if type(value) == "string" then
        return { value }
    elseif type(value) == "table" then
        local commands = {}
        for _, command in ipairs(value) do
            if type(command) == "string" then
                commands[#commands + 1] = command
            end
        end
        return commands
    end
    return {}
end

run_lifecycle = function(manifest, phase, store_dir, version, label)
    local commands = lifecycle_commands(manifest, phase)
    if #commands == 0 then
        return 0
    end
    local checked = {}
    for _, command in ipairs(commands) do
        if valid_text(command) or force_enabled() then
            checked[#checked + 1] = command
        else
            guardrail_skip(label or phase)
        end
    end
    if #checked == 0 then
        return 0
    end
    if dry_run() then
        dry_run_notice("would run " .. phase .. " hook for " .. tostring(label or "package"))
        return 0
    end
    if not (manifest and manifest._trusted)
        and not confirm_remote_commands(phase .. " hook", checked) then
        return 1
    end
    -- post_remove runs after the store tree is gone; walk up to the nearest
    -- surviving directory while still exporting the original package location.
    local work_dir = store_dir
    while type(work_dir) == "string" and work_dir ~= "/" and work_dir ~= "."
        and not klua.is_dir(work_dir) do
        work_dir = dirname(work_dir)
    end
    if not klua.is_dir(work_dir) then
        work_dir = "/"
    end
    for _, command in ipairs(checked) do
        klua.info(phase .. ": " .. command)
        local wrapped = "cd " .. shq(work_dir) .. " && KLUA_PKG_DIR=" .. shq(store_dir)
            .. " KLUA_PKG_VERSION=" .. shq(version or "") .. " sh -c " .. shq(command)
        if klua.exec(wrapped) ~= 0 then
            klua.error(phase .. " hook failed for " .. tostring(label or "package"))
            return 1
        end
    end
    return 0
end

save_manifest = function(store_dir, manifest)
    if not manifest or type(manifest._raw) ~= "string" then
        return
    end
    klua.write_file(store_dir .. "/.klua-manifest.yaml", manifest._raw)
end

load_saved_manifest = function(store_dir)
    local path = store_dir .. "/.klua-manifest.yaml"
    local body = klua.read_file(path)
    if not body or body == "" then
        return nil
    end
    local doc, err = klua.yaml_parse(body)
    if err or type(doc) ~= "table" then
        return nil
    end
    doc._raw = body
    return doc
end

-- A short SHA-256 prefix of the full URL makes url: store directories unique
-- even when different URLs share a host and file name.
local function url_hash(url)
    local digest = klua.sha256_text(url)
    if type(digest) ~= "string" or #digest < 12 then
        return nil
    end
    return string.sub(digest, 1, 12)
end

local function url_store_dir(download_url)
    local path_part = string.match(download_url, "^https?://[^/]+(/[^?#]*)") or "/"
    local asset_name = basename(path_part)
    if asset_name == "" or asset_name == "/" then
        return nil
    end
    local host = string.match(download_url, "^https?://([^/]+)") or "unknown-host"
    local stem = string.gsub(asset_name, "%.[^.]+$", "")
    stem = string.gsub(stem, "%.tar$", "")
    local hash = url_hash(download_url)
    if not hash then
        return nil
    end
    return klua.paths.store .. "/url/" .. host .. "/" .. stem .. "-" .. hash .. "/direct"
end

-- ---------------------------------------------------------------------------
-- Conflict-safe linking
--
-- klua never blindly replaces binaries. Before creating a link it checks:
--   1. whether the destination already holds something klua does not manage,
--   2. whether the command shadows a binary elsewhere on PATH,
--   3. whether the name is a protected core system command.
-- Conflicting links are skipped with a warning; --force overrides. Shared
-- libraries are never linked: they stay inside the store and klua run
-- exposes them through LD_LIBRARY_PATH / DYLD_LIBRARY_PATH only.
-- ---------------------------------------------------------------------------

local CORE_COMMANDS = {
    -- shells and coreutils
    sh = true,
    bash = true,
    zsh = true,
    fish = true,
    dash = true,
    ksh = true,
    ls = true,
    cp = true,
    mv = true,
    rm = true,
    ln = true,
    mkdir = true,
    rmdir = true,
    cat = true,
    echo = true,
    grep = true,
    sed = true,
    awk = true,
    find = true,
    xargs = true,
    tar = true,
    gzip = true,
    gunzip = true,
    bzip2 = true,
    xz = true,
    zstd = true,
    unzip = true,
    mount = true,
    umount = true,
    kill = true,
    ps = true,
    chmod = true,
    chown = true,
    -- network and transport
    git = true,
    curl = true,
    wget = true,
    ssh = true,
    scp = true,
    rsync = true,
    openssl = true,
    -- language runtimes and package managers
    python = true,
    ["python3"] = true,
    pip = true,
    ["pip3"] = true,
    node = true,
    npm = true,
    npx = true,
    perl = true,
    ruby = true,
    php = true,
    java = true,
    javac = true,
    -- build toolchains
    make = true,
    cmake = true,
    cc = true,
    gcc = true,
    ["g++"] = true,
    clang = true,
    ["clang++"] = true,
    ld = true,
    ["pkg-config"] = true,
    -- system / package managers
    sudo = true,
    su = true,
    systemctl = true,
    pacman = true,
    apt = true,
    ["apt-get"] = true,
    dnf = true,
    yum = true,
    apk = true,
    brew = true,
    port = true,
    docker = true,
    podman = true,
    kubectl = true,
    -- editors and pagers
    vim = true,
    vi = true,
    nano = true,
    emacs = true,
    man = true,
    less = true,
    more = true,
    -- never let a package shadow klua itself
    klua = true,
}

-- Shared/static library names must never be linked into ~/.local/bin.
local function is_library_name(name)
    local lower = string.lower(name)
    if string.sub(lower, -3) == ".so" or string.find(lower, "%.so%.", 1, false) then
        return true
    end
    return string.sub(lower, -6) == ".dylib"
        or string.sub(lower, -2) == ".a"
        or string.sub(lower, -3) == ".la"
        or string.sub(lower, -4) == ".dll"
end

local function normalize_dir(dir)
    if #dir > 1 then
        return (string.gsub(dir, "/+$", ""))
    end
    return dir
end

local function path_dirs()
    local dirs, seen = {}, {}
    for dir in string.gmatch(klua.env("PATH") or "", "[^:]+") do
        dir = normalize_dir(dir)
        if dir ~= "" and not seen[dir] then
            seen[dir] = true
            dirs[#dirs + 1] = dir
        end
    end
    return dirs
end

local function is_under_store(path)
    local store = normalize_dir(klua.paths.store)
    return path == store or string.sub(path, 1, #store + 1) == store .. "/"
end

-- First executable named `name` on PATH, ignoring klua's own bin directory
-- and links that already point into the store.
local function find_on_path(name)
    local own_bin = normalize_dir(klua.paths.bin)
    for _, dir in ipairs(path_dirs()) do
        if dir ~= own_bin then
            local candidate = dir .. "/" .. name
            if klua.is_executable(candidate) then
                local link_target = klua.readlink(candidate)
                if not (link_target and is_under_store(link_target)) then
                    return candidate
                end
            end
        end
    end
    return nil
end

-- Create a link into ~/.local/bin after conflict checks. Returns false only
-- for real filesystem errors; a deliberately skipped conflict is success.
local function safe_link(target_path, link_path, name)
    local opts = klua.install_opts or {}
    name = name or basename(link_path)

    if opts.link == false then
        return true -- run-only staging: keep the store isolated
    end

    -- `klua install --as NAME` renames the first linked binary. Extra binaries
    -- from the same package keep their own names so they never overwrite each
    -- other.
    if opts.as and not opts._as_used then
        opts._as_used = true
        name = opts.as
        link_path = klua.paths.bin .. "/" .. name
    elseif opts.as and opts._as_used and not opts._as_warned then
        opts._as_warned = true
        klua.warn("--as applies to the primary binary only; additional binaries "
            .. "keep their own names")
    end

    if is_library_name(name) then
        klua.warn("skipping shared library '" .. name
            .. "'; libraries stay isolated inside the store")
        return true
    end

    local existing = klua.readlink(link_path)
    local managed = existing ~= nil and is_under_store(existing)
    local occupied = existing ~= nil or klua.file_exists(link_path)
    if occupied and not managed and not opts.force then
        klua.warn(link_path .. " already exists and is not managed by klua; "
            .. "not linking '" .. name .. "' (use --force to replace)")
        return true
    end

    local system_path = not managed and find_on_path(name) or nil

    if CORE_COMMANDS[name] and not managed then
        if not opts.force then
            klua.warn("refusing to link protected command '" .. name .. "'"
                .. (system_path and (" (system binary: " .. system_path .. ")") or "")
                .. "; use --force to override")
            return true
        end
        klua.warn("overriding protected command '" .. name .. "'")
    elseif system_path then
        if not opts.force then
            klua.warn("'" .. name .. "' already exists on PATH at " .. system_path
                .. "; not linking (use --force to shadow)")
            return true
        end
        klua.warn("shadowing existing '" .. name .. "' at " .. system_path)
    end

    local ok, err = klua.symlink(target_path, link_path)
    if not ok then
        klua.error(tostring(err))
        return false
    end
    klua.info("linked " .. link_path)
    return true
end

-- Translate a simple glob (* and ?) into an anchored Lua pattern.
local function glob_to_pattern(glob)
    local pattern = string.gsub(glob, "[%(%)%.%%%+%-%^%$%[%]]", "%%%0")
    pattern = string.gsub(pattern, "%*", ".*")
    pattern = string.gsub(pattern, "%?", ".")
    return "^" .. pattern .. "$"
end

-- ---------------------------------------------------------------------------
-- Taps (taps.yaml): a plain YAML list of registry base URLs.
-- ---------------------------------------------------------------------------

local function load_taps()
    if not klua.file_exists(klua.paths.taps) then
        return {}
    end
    local content = klua.read_file(klua.paths.taps)
    if not content or content == "" then
        return {}
    end
    local doc, err = klua.yaml_parse(content)
    if not doc then
        klua.warn("could not parse taps.yaml: " .. tostring(err))
        return {}
    end
    local taps = {}
    for _, value in ipairs(doc) do
        if type(value) == "string" then
            taps[#taps + 1] = value
        end
    end
    return taps
end

local function save_taps(taps)
    local lines = {}
    for _, url in ipairs(taps) do
        lines[#lines + 1] = "- " .. url
    end
    local content = #lines > 0 and (table.concat(lines, "\n") .. "\n") or "[]\n"
    local ok, err = klua.write_file(klua.paths.taps, content)
    if not ok then
        klua.error("could not write taps.yaml: " .. tostring(err))
        return false
    end
    return true
end

local function all_registries()
    local combined = {}
    for _, url in ipairs(load_taps()) do
        combined[#combined + 1] = url
    end
    for _, url in ipairs(klua.registries) do
        combined[#combined + 1] = url
    end
    return dedupe(combined)
end

-- ---------------------------------------------------------------------------
-- Registry shard cache
--
-- Shards are stored under ~/.cache/klua/shards/ with a content-independent
-- key derived from the URL. A sibling .ts file records the fetch time so
-- repeated installs/search calls stay instant within klua.shard_ttl.
-- ---------------------------------------------------------------------------

local function shard_cache_key(url)
    local hash = 0xcbf29ce484222325
    for index = 1, #url do
        hash = hash ~ string.byte(url, index)
        hash = (hash * 0x100000001b3) & 0xffffffffffffffff
    end
    return string.format("%016x", hash)
end

local function shard_cache_paths(url)
    local key = shard_cache_key(url)
    local path = klua.paths.shards .. "/" .. key .. ".yaml"
    return path, path .. ".ts"
end

-- Fetch many shards through the bounded native worker pool. Fresh cache hits
-- are served locally; all misses are requested together (at most 8 at once),
-- then cached in input order. Returned table: url -> {body=...} or {error=...}.
local function fetch_shards_batch(urls)
    local flags = klua.cli_flags or {}
    local results, stale, pending, pending_urls, seen = {}, {}, {}, {}, {}
    for _, url in ipairs(urls) do
        if not seen[url] then
            seen[url] = true
            local path, stamp_path = shard_cache_paths(url)
            local cached_body = klua.read_file(path)
            local cached_stamp = tonumber(klua.read_file(stamp_path) or "")
            if cached_body and cached_stamp and not flags.no_cache
                and os.time() - cached_stamp < klua.shard_ttl then
                results[url] = { body = cached_body }
            else
                stale[url] = cached_body
                pending_urls[#pending_urls + 1] = url
            end
        end
    end

    if #pending_urls > 0 then
        local responses = klua.http_get_batch(pending_urls)
        for index, url in ipairs(pending_urls) do
            local response = responses[index] or { error = "missing batch response" }
            if not response.error and response.status == 200 then
                local path, stamp_path = shard_cache_paths(url)
                klua.write_file(path, response.body)
                klua.write_file(stamp_path, tostring(os.time()))
                results[url] = { body = response.body }
            elseif stale[url] and not flags.no_cache then
                klua.warn("using stale cached shard for " .. url
                    .. " (" .. tostring(response.error
                        or ("HTTP " .. tostring(response.status))) .. ")")
                results[url] = { body = stale[url], stale = true }
            else
                results[url] = {
                    error = response.error or ("HTTP " .. tostring(response.status)),
                }
            end
        end
    end
    return results
end

local function fetch_shard(url)
    local result = fetch_shards_batch({ url })[url]
    if result and result.body then
        return result.body
    end
    return nil, (result and result.error) or "shard fetch failed"
end

-- ---------------------------------------------------------------------------
-- Alias sharding lookup: fetch v1/<first_char>.yaml from each registry and
-- resolve the alias to a scheme target. Non-alpha first characters map to
-- the "_" shard.
-- ---------------------------------------------------------------------------

local function shard_char(target)
    local first = string.lower(string.sub(target, 1, 1))
    if string.match(first, "%a") then
        return first
    end
    return "_"
end

local function shard_entries(doc)
    if type(doc) ~= "table" then return {} end
    if type(doc.aliases) == "table" then return doc.aliases end
    return doc
end

resolve_alias = function(target)
    local registries = all_registries()
    if #registries == 0 then
        return nil, "no registries configured for alias '" .. target
            .. "'; add one with 'klua tap add <url>' or set klua.registries in init.lua"
    end

    local shard = shard_char(target)
    local candidates, seen = {}, {}
    for _, base in ipairs(registries) do
        local url = strip_trailing_slash(base) .. "/v1/" .. shard .. ".yaml"
        local body, err = fetch_shard(url)
        if body then
            local doc, parse_err = klua.yaml_parse(body)
            if doc and type(doc) == "table" then
                local entries = shard_entries(doc)
                for key in pairs(entries) do
                    if type(key) == "string" and not seen[key] then
                        seen[key] = true
                        candidates[#candidates + 1] = key
                    end
                end
                local resolved = entries[target]
                local depth = 0
                while type(resolved) == "string" and resolved ~= "" and not string.find(resolved, ":", 1, true) and depth < 5 do
                    resolved = entries[resolved]
                    depth = depth + 1
                end
                if type(resolved) == "string" and resolved ~= "" then
                    return resolved
                end
            elseif parse_err then
                klua.warn("registry " .. base .. " returned invalid YAML: " .. parse_err)
            end
        elseif err then
            klua.warn("could not fetch shard " .. url .. ": " .. err)
        end
    end
    return nil, "alias '" .. target .. "' not found in any configured registry", candidates
end

-- ---------------------------------------------------------------------------
-- Asset scoring and binary selection
-- ---------------------------------------------------------------------------

local IGNORED_SUFFIXES = {
    ".sha256", ".sha256sum", ".sig", ".asc", ".deb", ".rpm",
    ".msi", ".apk", ".txt", ".json", ".yaml", ".yml",
}

local ARCH_TOKENS = {
    x86_64 = { "x86_64", "amd64", "x64" },
    arm64 = { "arm64", "aarch64" },
}

local ALL_ARCH_TOKENS = {
    "x86_64", "amd64", "x64", "arm64", "aarch64",
    "i686", "i386", "386", "armv7", "armv6", "riscv64", "ppc64le", "s390x",
}

local function score_asset(name, platform)
    local lower = string.lower(name)

    for _, suffix in ipairs(IGNORED_SUFFIXES) do
        if string.sub(lower, - #suffix) == suffix then
            return -1
        end
    end

    -- Operating system must match.
    local os_ok = false
    if platform.os == "linux" then
        os_ok = string.find(lower, "linux", 1, true) ~= nil
    elseif platform.os == "macos" then
        os_ok = string.find(lower, "darwin", 1, true) ~= nil
            or string.find(lower, "macos", 1, true) ~= nil
            or string.find(lower, "apple", 1, true) ~= nil
    end
    if not os_ok then
        return -1
    end

    -- Architecture: reject assets that advertise a different architecture;
    -- accept assets with no architecture token (often universal builds).
    local wanted = ARCH_TOKENS[platform.arch] or {}
    local has_any_arch, has_matching_arch = false, false
    for _, token in ipairs(ALL_ARCH_TOKENS) do
        if string.find(lower, token, 1, true) then
            has_any_arch = true
            for _, want in ipairs(wanted) do
                if token == want then
                    has_matching_arch = true
                end
            end
        end
    end
    if has_any_arch and not has_matching_arch then
        return -1
    end

    local score = 10
    if has_matching_arch then
        score = score + 10
    end
    if klua.is_archive(name) then
        score = score + 2 -- archives usually carry docs/completions too
    end
    if string.find(lower, "musl", 1, true) then
        score = score + 1 -- static builds are the most portable
    end
    return score
end

local function pick_binary(candidates, preferred_name)
    local function rank(path)
        local name = basename(path)
        if name == preferred_name then
            return 0
        end
        if string.find(path, "/bin/", 1, true) then
            return 1
        end
        return 2
    end
    table.sort(candidates, function(a, b)
        local ra, rb = rank(a), rank(b)
        if ra ~= rb then
            return ra < rb
        end
        if #a ~= #b then
            return #a < #b
        end
        return a < b
    end)
    return candidates[1]
end

-- Select a release asset: explicit manifest patterns win over scoring.
local function select_asset(assets, manifest, platform)
    if manifest and type(manifest.assets) == "table" and #manifest.assets > 0 then
        for _, asset in ipairs(assets) do
            local asset_name = asset.name or ""
            for _, pattern in ipairs(manifest.assets) do
                if type(pattern) == "string" and string.match(asset_name, glob_to_pattern(pattern)) then
                    return asset
                end
            end
        end
        return nil
    end

    local best, best_score = nil, 0
    for _, asset in ipairs(assets) do
        local score = score_asset(asset.name or "", platform)
        if score > best_score then
            best, best_score = asset, score
        end
    end
    return best
end

-- ---------------------------------------------------------------------------
-- API-free GitHub release discovery
--
-- `https://github.com/<user>/<repo>/releases/latest` redirects to the tag
-- page; HEAD exposes that tag without a REST call. GitHub's
-- `releases/expanded_assets/<tag>` fragment then lists every downloadable
-- asset as an ordinary HTML link. The REST API remains a fallback for repos
-- whose web layout changes or when GITHUB_TOKEN is available.
-- ---------------------------------------------------------------------------

local function html_unescape(value)
    value = string.gsub(value, "&amp;", "&")
    value = string.gsub(value, "&quot;", "\"")
    value = string.gsub(value, "&#39;", "'")
    return value
end

local function absolute_url(base, href)
    href = html_unescape(href)
    if string.match(href, "^https?://") then
        return href
    end
    local origin = string.match(base, "^(%w+://[^/]+)")
    if string.sub(href, 1, 1) == "/" then
        return (origin or "") .. href
    end
    local prefix = string.match(base, "^(.*/)[^/]*$") or ((origin or base) .. "/")
    return prefix .. href
end

local function tag_from_location(location)
    local tag = string.match(location or "", "/releases/tag/([^?#]+)")
    if tag then
        tag = string.gsub(tag, "/+$", "")
        if tag ~= "" then
            return tag
        end
    end
    return nil
end

local function github_parse_assets(body, web, tag_filter)
    local assets, seen = {}, {}
    for href in string.gmatch(body, [=[href=["']([^"']+)["']]=]) do
        local path = string.match(html_unescape(href), "^([^?#]+)")
        local asset_tag, asset_name
        if path then
            asset_tag, asset_name = string.match(path, "/releases/download/([^/]+)/([^/]+)$")
        end
        if asset_name and asset_name ~= ""
            and (not tag_filter or asset_tag == tag_filter)
            and not seen[asset_name] then
            seen[asset_name] = true
            assets[#assets + 1] = {
                name = asset_name,
                browser_download_url = absolute_url(web, path),
            }
        end
    end
    return assets
end

local function github_expanded_assets(web, user, name, tag)
    local url = web .. "/" .. user .. "/" .. name .. "/releases/expanded_assets/" .. tag
    local body, status, err = klua.http_get(url)
    if err or status ~= 200 then
        return nil, "could not fetch " .. url .. ": "
            .. tostring(err or ("HTTP " .. tostring(status)))
    end
    local assets = github_parse_assets(body, web, tag)
    if #assets == 0 then
        -- Never treat an empty scrape as success: the caller must continue to
        -- the Atom feed and then the REST API.
        return nil, "0 assets parsed from " .. url
    end
    return assets
end

local function github_web_release(user, name, tag)
    local web = strip_trailing_slash(klua.github_web)

    if not tag then
        local latest = web .. "/" .. user .. "/" .. name .. "/releases/latest"
        local location, status, err = klua.http_head_redirect(latest)
        if err then
            return nil, "HEAD " .. latest .. " failed: " .. err
        end
        tag = tag_from_location(location)
        if not tag then
            return nil, "could not determine latest tag from " .. latest
                .. " (HTTP " .. tostring(status) .. ", Location: " .. tostring(location) .. ")"
        end
    end

    local assets, assets_err = github_expanded_assets(web, user, name, tag)
    if not assets then
        return nil, assets_err
    end
    return { tag_name = tag, assets = assets }
end

-- Atom tier: GitHub exposes recent releases as XML. It usually carries the
-- tag (and sometimes release notes with download links) but not a reliable
-- complete asset list, so when no assets are embedded we re-read the expanded
-- assets page for the tag found in the feed.
local function github_atom_release(user, name, tag)
    local web = strip_trailing_slash(klua.github_web)
    local url = web .. "/" .. user .. "/" .. name .. "/releases.atom"
    local body, status, err = klua.http_get(url)
    if err or status ~= 200 then
        return nil, "could not fetch " .. url .. ": "
            .. tostring(err or ("HTTP " .. tostring(status)))
    end

    local found
    for entry in string.gmatch(body, "<entry[^>]*>(.-)</entry>") do
        local entry_tag
        for href in string.gmatch(entry, [=[href=["']([^"']+)["']]=]) do
            local candidate = string.match(html_unescape(href), "/releases/tag/([^?#\"']+)")
            if candidate then
                candidate = string.gsub(candidate, "/+$", "")
                if candidate ~= "" then
                    entry_tag = candidate
                    break
                end
            end
        end
        if entry_tag and not found then
            found = entry_tag
        end
        if tag and entry_tag == tag then
            found = tag
            break
        end
    end

    if not found then
        return nil, "no release entry for " .. (tag or "latest") .. " in " .. url
    end
    if tag and found ~= tag then
        return nil, "requested tag '" .. tag .. "' is not present in " .. url
    end

    local assets = github_parse_assets(body, web, found)
    if #assets == 0 then
        local expanded, expanded_err = github_expanded_assets(web, user, name, found)
        if not expanded then
            return nil, expanded_err
        end
        assets = expanded
    end
    return { tag_name = found, assets = assets }
end

local function github_api_release(user, name, tag)
    local endpoint = tag and ("tags/" .. tag) or "latest"
    local api = klua.github_api .. "/repos/" .. user .. "/" .. name .. "/releases/" .. endpoint
    local body, status, err = klua.http_get(api)
    if err then
        return nil, "request failed: " .. err
    end
    if status == 200 then
        local release, json_err = klua.json_parse(body)
        if not release then
            return nil, "could not parse release JSON: " .. tostring(json_err)
        end
        return release
    end
    if status == 404 then
        return nil, "no release at " .. api
    end
    return nil, "GitHub API returned HTTP " .. tostring(status)
end

-- Fail-safe resolution order: expanded_assets HTML -> releases.atom -> REST.
-- Successful results are cached so a sync prefetch and the later install do
-- not repeat the same discovery work.
local github_release_cache = {}

local function github_release_for(user, name, tag)
    local web = strip_trailing_slash(klua.github_web)
    local key = web .. "|" .. user .. "/" .. name .. "@" .. (tag or "latest")
    local cached = github_release_cache[key]
    if cached then
        return cached.release, nil, cached.source
    end

    local release, web_err = github_web_release(user, name, tag)
    if release then
        github_release_cache[key] = { release = release, source = "web" }
        return release, nil, "web"
    end

    local atom_release, atom_err = github_atom_release(user, name, tag)
    if atom_release then
        github_release_cache[key] = { release = atom_release, source = "atom" }
        return atom_release, nil, "atom"
    end

    local api_release, api_err = github_api_release(user, name, tag)
    if api_release then
        github_release_cache[key] = { release = api_release, source = "api" }
        return api_release, nil, "api"
    end

    return nil, "web: " .. tostring(web_err)
        .. "; atom: " .. tostring(atom_err)
        .. "; api: " .. tostring(api_err)
end

-- ---------------------------------------------------------------------------
-- SHA-256 verification
--
-- A release may ship <asset>.sha256, <asset>.sha256sum or checksums.txt. The
-- digest is checked before extraction; a mismatch aborts the install unless
-- --skip-checksum was passed.
-- ---------------------------------------------------------------------------

local function checksum_candidates(assets, asset_name)
    local wanted = {
        asset_name .. ".sha256",
        asset_name .. ".sha256sum",
        "checksums.txt",
    }
    local found = {}
    for _, name in ipairs(wanted) do
        for _, asset in ipairs(assets or {}) do
            if (asset.name or "") == name then
                found[#found + 1] = asset
                break
            end
        end
    end
    return found
end

local function parse_checksum_text(text, asset_name, allow_bare)
    local target = string.lower(asset_name)
    for line in string.gmatch(text or "", "[^\r\n]+") do
        local hash, name = string.match(line, "^%s*([%xX]+)%s+[*]?([^%s]+)")
        if hash and #hash == 64 then
            local file_name = string.match(name, "([^/]+)$") or name
            if string.lower(file_name) == target then
                return string.lower(hash)
            end
        end

        local bsd_name, bsd_hash = string.match(
            line, "^%s*SHA%d*%s*%(%s*([^)]+)%s*%)%s*=%s*([%xX]+)")
        if bsd_hash and #bsd_hash == 64 then
            local file_name = string.match(bsd_name, "([^/]+)$") or bsd_name
            if string.lower(file_name) == target then
                return string.lower(bsd_hash)
            end
        end

        if allow_bare then
            local bare = string.match(line, "^%s*([%xX]+)%s*$")
            if bare and #bare == 64 then
                return string.lower(bare)
            end
        end
    end
    return nil
end

local function verify_checksum(payload_path, asset_name, assets, label)
    local candidates = checksum_candidates(assets, asset_name)
    if #candidates == 0 then
        return 0
    end

    local flags = klua.cli_flags or {}
    if flags.skip_checksum then
        klua.warn("checksum verification skipped via --skip-checksum for " .. asset_name)
        return 0
    end

    local actual, digest_err = klua.sha256(payload_path)
    if not actual or digest_err then
        klua.error("could not compute SHA-256 for " .. asset_name .. ": "
            .. tostring(digest_err))
        return 1
    end
    actual = string.lower(actual)

    local checked = false
    for _, checksum_asset in ipairs(candidates) do
        local url = checksum_asset.browser_download_url
        if url then
            local name = basename(url)
            local checksum_path = klua.paths.cache .. "/checksums/" .. name
            local ok, dl_err = klua.download(url, checksum_path)
            if ok then
                local text = klua.read_file(checksum_path) or ""
                local sidecar = checksum_asset.name == asset_name .. ".sha256"
                    or checksum_asset.name == asset_name .. ".sha256sum"
                local expected = parse_checksum_text(text, asset_name, sidecar)
                if expected then
                    checked = true
                    if expected ~= actual then
                        klua.error("SHA-256 mismatch for " .. asset_name .. ": expected "
                            .. expected .. ", got " .. actual .. " (" .. label .. ")")
                        return 1
                    end
                    klua.info("sha256 verified for " .. asset_name)
                    return 0
                end
            else
                klua.warn("could not download checksum asset " .. name .. ": "
                    .. tostring(dl_err))
            end
        end
    end

    if not checked then
        klua.warn("no matching SHA-256 entry found for " .. asset_name
            .. "; install continues unverified")
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- Optional signature/artifact verification
--
-- `verify:` in klua.yaml (or klua.verify.command in init.lua) runs after the
-- SHA-256 check and before extraction. Commands may use {payload}, {file},
-- {asset}, {version}, {target} and {sha256}; the payload is appended when no
-- file placeholder is present. A Lua hook can inspect the same context.
-- Verification fails closed: a missing tool or non-zero exit aborts install.
-- ---------------------------------------------------------------------------

local function verify_command_list(value)
    if type(value) == "string" and value ~= "" then
        return { value }
    end
    if type(value) == "table" then
        if type(value.command) == "string" and value.command ~= "" then
            return { value.command }
        end
        local commands = {}
        for _, item in ipairs(value) do
            if type(item) == "string" and item ~= "" then
                commands[#commands + 1] = item
            end
        end
        return commands
    end
    return {}
end

local function render_verify_command(template, context)
    local rendered = template
    local placeholders = {
        payload = context.payload,
        file = context.payload,
        asset = context.asset,
        version = context.version,
        target = context.target,
        sha256 = context.sha256,
    }
    local used_payload = false
    for name, value in pairs(placeholders) do
        local token = "{" .. name .. "}"
        if string.find(rendered, token, 1, true) then
            if name == "payload" or name == "file" then
                used_payload = true
            end
            rendered = string.gsub(rendered, token,
                function() return shq(tostring(value or "")) end)
        end
    end
    if not used_payload then
        rendered = rendered .. " " .. shq(context.payload)
    end
    return rendered
end

local function verify_payload(manifest, payload, asset_name, version, target, digest)
    local configured = manifest and manifest.verify
    if configured == false then
        return 0
    end
    local global = klua.verify or {}
    local manifest_commands = verify_command_list(configured)
    local commands = manifest_commands
    if #commands == 0 then
        commands = verify_command_list(global.command)
    end
    local hook = type(global.hook) == "function" and global.hook or nil
    if #commands == 0 and not hook then
        return 0
    end

    local context = {
        payload = payload,
        asset = asset_name,
        version = tostring(version or ""),
        target = target,
        sha256 = tostring(digest or ""),
        manifest = manifest,
    }

    if dry_run() then
        for _, template in ipairs(commands) do
            dry_run_notice("would verify " .. asset_name .. ": "
                .. render_verify_command(template, context))
        end
        if hook then
            dry_run_notice("would run verify hook for " .. asset_name)
        end
        return 0
    end

    if #manifest_commands > 0
        and not confirm_remote_commands("verify command(s)", commands) then
        return 1
    end

    if hook then
        local ok, result = pcall(hook, context)
        if not ok then
            klua.error("verify hook failed for " .. asset_name .. ": " .. tostring(result))
            return 1
        end
        if result == false or (type(result) == "number" and result ~= 0) then
            klua.error("verify hook rejected " .. asset_name)
            return 1
        end
    end

    for _, template in ipairs(commands) do
        local command = render_verify_command(template, context)
        klua.info("verify: " .. command)
        local code = klua.exec(command)
        if code ~= 0 then
            klua.error("verify command failed (exit " .. tostring(code) .. ") for " .. asset_name)
            return 1
        end
    end
    klua.info("verify: signature accepted for " .. asset_name)
    return 0
end

-- ---------------------------------------------------------------------------
-- In-repo klua.yaml manifests
-- ---------------------------------------------------------------------------

local manifest_cache = {}

local function fetch_manifest(raw_base, user, name, tag, style)
    local ref = tag or "HEAD"
    local url
    if style == "gitlab" then
        url = raw_base .. "/" .. user .. "/" .. name .. "/-/raw/" .. ref .. "/klua.yaml"
    else
        url = raw_base .. "/" .. user .. "/" .. name .. "/" .. ref .. "/klua.yaml"
    end
    local key = (style or "github") .. "|" .. url
    local cached = manifest_cache[key]
    if cached ~= nil then
        if cached == "INVALID" then
            return false
        end
        return cached or nil
    end

    local body, status, err = klua.http_get(url)
    if err or status ~= 200 then
        manifest_cache[key] = false
        return nil
    end
    local doc, parse_err = klua.yaml_parse(body)
    if parse_err then
        klua.warn("ignoring invalid klua.yaml: " .. parse_err)
        guardrail_skip((klua.install_opts or {})._current_target
            or user .. "/" .. name)
        manifest_cache[key] = "INVALID"
        return false
    end
    if doc == nil then
        doc = {} -- comment-only manifest: valid, but no overrides
    end
    if type(doc) ~= "table" or not validate_manifest_doc(doc) then
        guardrail_skip((klua.install_opts or {})._current_target
            or user .. "/" .. name)
        manifest_cache[key] = "INVALID"
        return false
    end
    doc._raw = body
    doc._trusted = false
    manifest_cache[key] = doc
    return doc
end

-- Link binaries listed in manifest.bins, or auto-detect one executable.
local function link_binaries(store_dir, manifest, preferred_name)
    if (klua.install_opts or {}).link == false then
        return 0 -- run-only staging
    end
    if manifest and type(manifest.bins) == "table" and #manifest.bins > 0 then
        for _, bin in ipairs(manifest.bins) do
            local path = store_dir .. "/" .. bin
            if not klua.file_exists(path) then
                klua.error("manifest bin not found in store: " .. bin)
                return 1
            end
            local ok, err = klua.chmod_exec(path)
            if not ok then
                klua.error(tostring(err))
                return 1
            end
            local link_name = basename(bin)
            if is_library_name(link_name) then
                klua.warn("manifest bin '" .. bin
                    .. "' is a shared library; leaving it inside the store")
            elseif not safe_link(path, klua.paths.bin .. "/" .. link_name, link_name) then
                return 1
            end
        end
        return 0
    end

    local raw = klua.find_executables(store_dir)
    local candidates = {}
    for _, path in ipairs(raw) do
        local name = basename(path)
        if is_library_name(name) then
            klua.warn("ignoring shared library '" .. name .. "' (left in the store)")
        else
            candidates[#candidates + 1] = path
        end
    end
    if #candidates == 0 then
        klua.error("no executable binary found in " .. store_dir)
        return 1
    end
    local binary = pick_binary(candidates, preferred_name)
    local ok, err = klua.chmod_exec(binary)
    if not ok then
        klua.error(tostring(err))
        return 1
    end
    if not safe_link(binary, klua.paths.bin .. "/" .. basename(binary)) then
        return 1
    end
    return 0
end

-- Copy manifest.configs entries out of the store into user locations.
-- Existing files are treated as user data: unless --purge/--force is given,
-- a modified config is never overwritten. The installed digest is tracked in
-- packages.lock.yaml so later installs can detect local edits.
local function apply_configs(store_dir, manifest)
    if not manifest or type(manifest.configs) ~= "table" then
        return 0
    end
    local flags = klua.cli_flags or {}
    local target = (klua.install_opts or {})._current_target
    for _, config in ipairs(manifest.configs) do
        if type(config) == "table" and config.src and config.dest then
            local src = store_dir .. "/" .. config.src
            local dest = expand_home(config.dest)
            dest = string.gsub(dest, "${KLUA_PKG_DIR}", store_dir)
            if string.sub(dest, -1) == "/" then
                dest = dest .. basename(config.src)
            end
            if not klua.file_exists(src) then
                klua.error("manifest config source not found: " .. config.src)
                return 1
            end
            if klua.file_exists(dest) and not flags.purge and not flags.force then
                local expected = target and config_expected_digest(target, dest) or nil
                local actual, digest_err = klua.sha256(dest)
                if expected and actual and string.lower(actual) ~= string.lower(expected) then
                    klua.warn("config '" .. dest .. "' was modified; skipping (use --purge to overwrite)")
                else
                    klua.info("config unchanged -> " .. dest)
                end
            else
                local ok, err = klua.copy(src, dest)
                if not ok then
                    klua.error("could not install config: " .. tostring(err))
                    return 1
                end
                klua.info("config -> " .. dest)
            end
            if target then
                local digest, digest_err = klua.sha256(dest)
                if digest and not digest_err then
                    record_config_digest(target, dest, string.lower(digest))
                end
            end
        end
    end
    return 0
end

-- Install a downloaded file into the store and link its binaries.
-- `asset_name` drives archive detection; `preferred_name` is the naming hint
-- (repo name for gh/gl, file stem for url). Archives are linked under the
-- real binary's basename; raw binaries under the preferred name.
local function install_payload(payload_path, asset_name, store_dir, preferred_name, manifest)
    local opts = klua.install_opts or {}
    local target = opts._current_target
    local version = basename(normalize_dir(store_dir))
    if run_lifecycle(manifest, "pre_install", store_dir, version, target) ~= 0 then
        return 1
    end
    if dry_run() then
        dry_run_notice("would install " .. asset_name .. " into " .. store_dir)
        return 0
    end
    local ok, err = klua.remove(store_dir)
    if not ok then
        klua.error("could not clean store directory: " .. tostring(err))
        return 1
    end

    if klua.is_archive(asset_name) then
        ok, err = klua.extract(payload_path, store_dir)
        if not ok then
            klua.error("extraction failed: " .. tostring(err))
            return 1
        end
    else
        -- Raw binary asset: store it intact under its own name.
        ok, err = klua.mkdir(store_dir)
        if not ok then
            klua.error("could not create store directory: " .. tostring(err))
            return 1
        end
        ok, err = klua.copy(payload_path, store_dir .. "/" .. asset_name)
        if not ok then
            klua.error("could not store binary: " .. tostring(err))
            return 1
        end
    end

    -- With explicit manifest bins the link names come from the manifest;
    -- otherwise raw binaries use the preferred name (jq-linux-amd64 -> jq).
    local has_manifest_bins = manifest and type(manifest.bins) == "table" and #manifest.bins > 0
    if not has_manifest_bins and not klua.is_archive(asset_name) then
        ok, err = klua.chmod_exec(store_dir .. "/" .. asset_name)
        if not ok then
            klua.error(tostring(err))
            return 1
        end
        if not safe_link(store_dir .. "/" .. asset_name,
                klua.paths.bin .. "/" .. preferred_name, preferred_name) then
            return 1
        end
    else
        local code = link_binaries(store_dir, manifest, preferred_name)
        if code ~= 0 then
            return code
        end
    end

    local code = apply_configs(store_dir, manifest)
    if code ~= 0 then
        return code
    end

    save_manifest(store_dir, manifest)
    save_link_snapshot(store_dir)
    klua.info("installed -> " .. store_dir)
    return run_lifecycle(manifest, "post_install", store_dir, version, target)
end

-- ---------------------------------------------------------------------------
-- Source builds (manifest build.steps, no suitable release asset)
-- ---------------------------------------------------------------------------

local function build_from_source(clone_base, user, name, tag, manifest, store_dir)
    local steps = manifest.build.steps
    local opts = klua.install_opts or {}
    local target = opts._current_target
    local version = basename(normalize_dir(store_dir))
    if run_lifecycle(manifest, "pre_install", store_dir, version, target) ~= 0 then
        return 1
    end
    if dry_run() then
        local repo = clone_base .. "/" .. user .. "/" .. name .. ".git"
        dry_run_notice("would clone " .. repo)
        for _, step in ipairs(steps) do
            dry_run_notice("would run build step: " .. step)
        end
        dry_run_notice("would install built binaries into " .. store_dir)
        return 0
    end
    if #steps > 0 and not confirm_remote_commands("build.steps", steps) then
        return 1
    end

    local clone_dir = klua.paths.cache .. "/build/" .. user .. "-" .. name
    local ok, err = klua.remove(clone_dir)
    if not ok then
        klua.error(tostring(err))
        return 1
    end

    local repo_url = clone_base .. "/" .. user .. "/" .. name .. ".git"
    local clone_cmd = "git clone --depth 1 "
    if tag then
        clone_cmd = clone_cmd .. "--branch " .. shq(tag) .. " "
    end
    clone_cmd = clone_cmd .. shq(repo_url) .. " " .. shq(clone_dir)
    klua.info("cloning " .. repo_url)
    if klua.exec(clone_cmd) ~= 0 then
        klua.error("git clone failed for " .. repo_url)
        return 1
    end

    for _, step in ipairs(manifest.build.steps) do
        klua.info("build: " .. step)
        if klua.exec("cd " .. shq(clone_dir) .. " && " .. step) ~= 0 then
            klua.error("build step failed: " .. step)
            return 1
        end
    end

    ok, err = klua.remove(store_dir)
    if not ok then
        klua.error(tostring(err))
        return 1
    end
    ok, err = klua.mkdir(store_dir)
    if not ok then
        klua.error(tostring(err))
        return 1
    end

    -- Collect produced binaries: manifest.bins wins, then common output
    -- directories, then a full scan of the clone.
    local binaries = {}
    if type(manifest.bins) == "table" and #manifest.bins > 0 then
        for _, bin in ipairs(manifest.bins) do
            binaries[#binaries + 1] = clone_dir .. "/" .. bin
        end
    else
        for _, subdir in ipairs({ "target/release", "build", "bin" }) do
            local found = klua.find_executables(clone_dir .. "/" .. subdir)
            if #found > 0 then
                binaries = found
                break
            end
        end
        if #binaries == 0 then
            binaries = klua.find_executables(clone_dir)
        end
    end
    if #binaries == 0 then
        klua.error("no executable produced by build.steps")
        return 1
    end

    for _, binary in ipairs(binaries) do
        if not klua.file_exists(binary) then
            klua.error("build output not found: " .. binary)
            return 1
        end
        local dest = store_dir .. "/" .. basename(binary)
        ok, err = klua.copy(binary, dest)
        if not ok then
            klua.error(tostring(err))
            return 1
        end
        ok, err = klua.chmod_exec(dest)
        if not ok then
            klua.error(tostring(err))
            return 1
        end
        if not safe_link(dest, klua.paths.bin .. "/" .. basename(binary)) then
            return 1
        end
    end

    local code = apply_configs(store_dir, manifest)
    if code ~= 0 then
        return code
    end
    save_manifest(store_dir, manifest)
    save_link_snapshot(store_dir)
    klua.info("installed -> " .. store_dir)
    return run_lifecycle(manifest, "post_install", store_dir, version, target)
end

-- ---------------------------------------------------------------------------
-- GitHub provider: gh:user/repo[@tag]
-- ---------------------------------------------------------------------------

local function github_install(rest, target_key)
    local repo, tag = string.match(rest, "^([^@]+)@(.+)$")
    if not repo then
        repo = rest
    end
    local user, name = string.match(repo, "^([%w_.-]+)/([%w_.-]+)$")
    if not user then
        klua.error("gh: expected 'user/repo' (optionally '@tag'), got '" .. rest .. "'")
        return 1
    end

    local key = target_key or ("gh:" .. repo)
    local flags = klua.cli_flags or {}
    local lock_entry, lock_failed = lock_entry_for(key, "gh")
    if lock_failed then
        return 1
    end
    if lock_entry and tag and lock_entry.version ~= tag then
        klua.error("--locked: requested tag '" .. tag .. "' for " .. key
            .. " but lockfile records '" .. tostring(lock_entry.version) .. "'")
        return 1
    end
    local resolved_tag = tag or (lock_entry and lock_entry.version) or nil

    local release = nil
    if lock_entry then
        klua.info("gh: using lockfile entry for " .. repo .. " " .. lock_entry.version)
        release = {
            tag_name = lock_entry.version,
            assets = { { name = lock_entry.asset, browser_download_url = lock_entry.url } },
        }
    else
        -- Fail-safe 3-tier discovery: web HTML, Atom feed, then REST API.
        local release_err, source
        release, release_err, source = github_release_for(user, name, resolved_tag)
        if release and source == "web" then
            klua.info("gh: resolved " .. repo .. " " .. release.tag_name .. " from web release")
        elseif release and source == "atom" then
            klua.info("gh: resolved " .. repo .. " " .. release.tag_name
                .. " from releases.atom")
        elseif release then
            klua.warn("gh: web/Atom discovery failed; falling back to GitHub API")
            klua.info("gh: resolved " .. repo .. " " .. release.tag_name .. " from GitHub API")
        else
            klua.warn("gh: release discovery failed (" .. tostring(release_err) .. ")")
        end
    end

    -- Fetch the in-repo manifest using the resolved tag so `depends:` is
    -- read from the exact version being installed. HEAD is still tried first
    -- for source-only repositories that have no release.
    local manifest = fetch_manifest(klua.raw_github, user, name, resolved_tag)
    if manifest == false then
        return 1
    end
    if release and release.tag_name and release.tag_name ~= resolved_tag then
        local tagged = fetch_manifest(klua.raw_github, user, name, release.tag_name)
        if tagged == false then
            return 1
        end
        if tagged then
            manifest = tagged
        end
    end
    if manifest then
        local code = install_dependencies(manifest)
        if code ~= 0 then
            return code
        end
    end

    if release then
        local version = release.tag_name or resolved_tag or "unknown"
        last_install_version = version
        local assets = release.assets or {}
        local asset = lock_entry and assets[1] or select_asset(assets, manifest, klua.platform())
        if asset then
            klua.info("gh: " .. repo .. " " .. version .. " -> " .. asset.name)
            local payload = klua.paths.cache .. "/downloads/" .. asset.name
            if dry_run() then
                local code = verify_payload(manifest, payload, asset.name, version, key, nil)
                if code ~= 0 then
                    return code
                end
                local store_dir = klua.paths.store .. "/gh/" .. user .. "/" .. name .. "/" .. version
                return install_payload(payload, asset.name, store_dir, name, manifest)
            end
            local ok, dl_err = klua.download(asset.browser_download_url, payload)
            if not ok then
                klua.error("gh: download failed: " .. tostring(dl_err))
                return 1
            end

            local digest
            if lock_entry then
                local code = verify_locked_digest(payload, asset.name, lock_entry, "gh:" .. repo)
                if code ~= 0 then
                    return code
                end
                digest = lock_entry.sha256
            else
                local code = verify_checksum(payload, asset.name, assets, "gh:" .. repo)
                if code ~= 0 then
                    return code
                end
                if flags.lock then
                    local digest_err
                    digest, digest_err = klua.sha256(payload)
                    if not digest or digest_err then
                        klua.error("could not compute SHA-256 for " .. asset.name .. ": "
                            .. tostring(digest_err))
                        return 1
                    end
                    record_lock_entry(key, "gh", version, asset.name,
                        asset.browser_download_url, digest)
                end
            end

            local code = verify_payload(manifest, payload, asset.name, version, key, digest)
            if code ~= 0 then
                return code
            end

            local store_dir = klua.paths.store .. "/gh/" .. user .. "/" .. name .. "/" .. version
            return install_payload(payload, asset.name, store_dir, name, manifest)
        end
    end

    -- No release or no suitable asset: try manifest build.steps. System
    -- dependencies are flushed before any build command runs.
    if manifest and type(manifest.build) == "table"
        and type(manifest.build.steps) == "table" and #manifest.build.steps > 0 then
        local code = flush_system_packages()
        if code ~= 0 then
            return code
        end
        local version = resolved_tag or "source"
        last_install_version = version
        local store_dir = klua.paths.store .. "/gh/" .. user .. "/" .. name .. "/" .. version
        return build_from_source(klua.github_clone, user, name, resolved_tag, manifest, store_dir)
    end

    if not release then
        klua.error("gh: no release found for " .. repo
            .. " (add build.steps to klua.yaml for source builds)")
    else
        klua.error("gh: no suitable release asset for "
            .. klua.platform().os .. "/" .. klua.platform().arch)
    end
    return 1
end

klua.register_provider("gh", github_install)

-- ---------------------------------------------------------------------------
-- GitLab provider: gl:user/repo[@tag]
-- ---------------------------------------------------------------------------

local gitlab_release_cache = {}

local function gitlab_release_for(user, name, tag)
    local key = strip_trailing_slash(klua.gitlab_api) .. "|" .. user .. "/" .. name
        .. "@" .. (tag or "latest")
    local cached = gitlab_release_cache[key]
    if cached then
        return cached
    end

    local project = user .. "%2F" .. name
    local endpoint = tag and ("releases/" .. tag) or "releases/permalink/latest"
    local api = klua.gitlab_api .. "/projects/" .. project .. "/" .. endpoint
    local body, status, err = klua.http_get(api)
    if err then
        return nil, "request failed: " .. err
    end
    if status == 200 then
        local release, json_err = klua.json_parse(body)
        if not release then
            return nil, "could not parse release JSON: " .. tostring(json_err)
        end
        gitlab_release_cache[key] = release
        return release
    end
    if status == 404 then
        return nil, "no release at " .. api
    end
    return nil, "GitLab API returned HTTP " .. tostring(status)
end

local function gitlab_install(rest, target_key)
    local repo, tag = string.match(rest, "^([^@]+)@(.+)$")
    if not repo then
        repo = rest
    end
    local user, name = string.match(repo, "^([%w_.-]+)/([%w_.-]+)$")
    if not user then
        klua.error("gl: expected 'user/repo' (optionally '@tag'), got '" .. rest .. "'")
        return 1
    end

    local key = target_key or ("gl:" .. repo)
    local flags = klua.cli_flags or {}
    local lock_entry, lock_failed = lock_entry_for(key, "gl")
    if lock_failed then
        return 1
    end
    if lock_entry and tag and lock_entry.version ~= tag then
        klua.error("--locked: requested tag '" .. tag .. "' for " .. key
            .. " but lockfile records '" .. tostring(lock_entry.version) .. "'")
        return 1
    end
    local resolved_tag = tag or (lock_entry and lock_entry.version) or nil

    local release = nil
    if lock_entry then
        klua.info("gl: using lockfile entry for " .. repo .. " " .. lock_entry.version)
        release = {
            tag_name = lock_entry.version,
            assets = {
                links = { { name = lock_entry.asset, url = lock_entry.url } },
            },
        }
    else
        local release_err
        release, release_err = gitlab_release_for(user, name, resolved_tag)
        if not release then
            klua.warn("gl: release discovery failed (" .. tostring(release_err) .. ")")
        end
    end

    -- Re-read the manifest at the resolved tag so depends/settings match the
    -- release that is actually installed.
    local manifest = fetch_manifest(klua.raw_gitlab, user, name, resolved_tag, "gitlab")
    if manifest == false then
        return 1
    end
    if release and release.tag_name and release.tag_name ~= resolved_tag then
        local tagged = fetch_manifest(klua.raw_gitlab, user, name, release.tag_name, "gitlab")
        if tagged == false then
            return 1
        end
        if tagged then
            manifest = tagged
        end
    end
    if manifest then
        local code = install_dependencies(manifest)
        if code ~= 0 then
            return code
        end
    end

    if release then
        local version = release.tag_name or resolved_tag or "unknown"
        last_install_version = version
        -- Normalize GitLab asset links into the GitHub asset shape.
        local assets = {}
        for _, link in ipairs((release.assets and release.assets.links) or {}) do
            assets[#assets + 1] = { name = link.name or "", browser_download_url = link.url }
        end
        local asset = lock_entry and assets[1] or select_asset(assets, manifest, klua.platform())
        if asset then
            klua.info("gl: " .. repo .. " " .. version .. " -> " .. asset.name)
            local asset_name = basename(asset.browser_download_url or asset.name)
            local payload = klua.paths.cache .. "/downloads/" .. asset_name
            if dry_run() then
                local code = verify_payload(manifest, payload, asset_name, version, key, nil)
                if code ~= 0 then
                    return code
                end
                local store_dir = klua.paths.store .. "/gl/" .. user .. "/" .. name .. "/" .. version
                return install_payload(payload, asset_name, store_dir, name, manifest)
            end
            local ok, dl_err = klua.download(asset.browser_download_url, payload)
            if not ok then
                klua.error("gl: download failed: " .. tostring(dl_err))
                return 1
            end

            local digest
            if lock_entry then
                local code = verify_locked_digest(payload, asset_name, lock_entry, "gl:" .. repo)
                if code ~= 0 then
                    return code
                end
                digest = lock_entry.sha256
            else
                local code = verify_checksum(payload, asset_name, assets, "gl:" .. repo)
                if code ~= 0 then
                    return code
                end
                if flags.lock then
                    local digest_err
                    digest, digest_err = klua.sha256(payload)
                    if not digest or digest_err then
                        klua.error("could not compute SHA-256 for " .. asset_name .. ": "
                            .. tostring(digest_err))
                        return 1
                    end
                    record_lock_entry(key, "gl", version, asset_name,
                        asset.browser_download_url, digest)
                end
            end

            local code = verify_payload(manifest, payload, asset_name, version, key, digest)
            if code ~= 0 then
                return code
            end

            local store_dir = klua.paths.store .. "/gl/" .. user .. "/" .. name .. "/" .. version
            return install_payload(payload, asset_name, store_dir, name, manifest)
        end
    end

    if manifest and type(manifest.build) == "table"
        and type(manifest.build.steps) == "table" and #manifest.build.steps > 0 then
        local code = flush_system_packages()
        if code ~= 0 then
            return code
        end
        local version = resolved_tag or "source"
        last_install_version = version
        local store_dir = klua.paths.store .. "/gl/" .. user .. "/" .. name .. "/" .. version
        return build_from_source(klua.gitlab_clone, user, name, resolved_tag, manifest, store_dir)
    end

    if not release then
        klua.error("gl: no release found for " .. repo
            .. " (add build.steps to klua.yaml for source builds)")
    else
        klua.error("gl: no suitable release asset for "
            .. klua.platform().os .. "/" .. klua.platform().arch)
    end
    return 1
end

klua.register_provider("gl", gitlab_install)

-- ---------------------------------------------------------------------------
-- Direct URL provider: url:https://host/path/tool.tar.gz
-- ---------------------------------------------------------------------------

local function url_install(rest, target_key)
    if not string.match(rest, "^https?://") then
        klua.error("url: expected an http(s) URL, got '" .. rest .. "'")
        return 1
    end

    local key = target_key or ("url:" .. rest)
    local flags = klua.cli_flags or {}
    local lock_entry, lock_failed = lock_entry_for(key, "url")
    if lock_failed then
        return 1
    end
    local download_url = lock_entry and lock_entry.url or rest
    if not string.match(download_url, "^https?://") then
        klua.error("url: lockfile entry has an invalid URL for " .. key)
        return 1
    end

    local path_part = string.match(download_url, "^https?://[^/]+(/[^?#]*)") or "/"
    local asset_name = lock_entry and lock_entry.asset
        or basename(path_part)
    if asset_name == nil or asset_name == "" or asset_name == "/" then
        klua.error("url: could not derive a file name from '" .. download_url .. "'")
        return 1
    end
    local stem = string.gsub(asset_name, "%.[^.]+$", "")
    stem = string.gsub(stem, "%.tar$", "")
    -- The store identity follows the canonical target, not a redirected or
    -- lockfile-supplied download URL, so info/remove can derive the same path.
    local store_dir = url_store_dir(rest)
    if not store_dir then
        klua.error("url: could not derive a store path for '" .. rest .. "'")
        return 1
    end
    last_install_version = "direct"
    local payload = klua.paths.cache .. "/downloads/" .. asset_name

    if dry_run() then
        dry_run_notice("would download " .. download_url)
        local code = verify_payload(nil, payload, asset_name, "direct", key, nil)
        if code ~= 0 then
            return code
        end
        return install_payload(payload, asset_name, store_dir, stem, nil)
    end

    klua.info("url: downloading " .. download_url)
    local ok, dl_err = klua.download(download_url, payload)
    if not ok then
        klua.error("url: download failed: " .. tostring(dl_err))
        return 1
    end

    local digest
    if lock_entry then
        local code = verify_locked_digest(payload, asset_name, lock_entry, "url")
        if code ~= 0 then
            return code
        end
        digest = lock_entry.sha256
    elseif flags.lock then
        local digest_err
        digest, digest_err = klua.sha256(payload)
        if not digest or digest_err then
            klua.error("could not compute SHA-256 for " .. asset_name .. ": "
                .. tostring(digest_err))
            return 1
        end
        record_lock_entry(key, "url", "direct", asset_name, download_url, digest)
    end

    local code = verify_payload(nil, payload, asset_name, "direct", key, digest)
    if code ~= 0 then
        return code
    end

    return install_payload(payload, asset_name, store_dir, stem, nil)
end

klua.register_provider("url", url_install)

-- ---------------------------------------------------------------------------
-- Batch download prefetch (used by sync and upgrade)
--
-- Plans are resolved without extracting anything, then every archive URL is
-- downloaded by the native bounded worker pool. The normal providers still
-- run afterwards, but the download wrapper below returns the prefetched result
-- so an asset is fetched exactly once.
-- ---------------------------------------------------------------------------

local native_download = klua.download
local prefetched_downloads = {}

local function prefetch_key(url, dest)
    return url .. "\0" .. dest
end

local function download_cached(url, dest)
    local result = prefetched_downloads[prefetch_key(url, dest)]
    if result then
        return result.ok, result.error
    end
    return native_download(url, dest)
end
klua.download = download_cached

local function github_download_plan(rest, target_key)
    local repo, tag = string.match(rest, "^([^@]+)@(.+)$")
    if not repo then
        repo = rest
    end
    local user, name = string.match(repo, "^([%w_.-]+)/([%w_.-]+)$")
    if not user then
        return nil
    end
    local key = target_key or ("gh:" .. repo)
    local lock_entry, lock_failed = lock_entry_for(key, "gh")
    if lock_failed or (lock_entry and tag and lock_entry.version ~= tag) then
        return nil
    end
    local resolved_tag = tag or (lock_entry and lock_entry.version) or nil

    local release
    if lock_entry then
        release = {
            tag_name = lock_entry.version,
            assets = { { name = lock_entry.asset, browser_download_url = lock_entry.url } },
        }
    else
        release = github_release_for(user, name, resolved_tag)
    end
    if not release then
        return nil
    end

    local manifest = fetch_manifest(klua.raw_github, user, name, resolved_tag)
    if release.tag_name and release.tag_name ~= resolved_tag then
        manifest = fetch_manifest(klua.raw_github, user, name, release.tag_name) or manifest
    end
    local assets = release.assets or {}
    local asset = lock_entry and assets[1]
        or select_asset(assets, manifest, klua.platform())
    if not asset or not asset.browser_download_url then
        return nil
    end
    return {
        url = asset.browser_download_url,
        path = klua.paths.cache .. "/downloads/" .. asset.name,
        label = "gh:" .. repo,
    }
end

local function gitlab_download_plan(rest, target_key)
    local repo, tag = string.match(rest, "^([^@]+)@(.+)$")
    if not repo then
        repo = rest
    end
    local user, name = string.match(repo, "^([%w_.-]+)/([%w_.-]+)$")
    if not user then
        return nil
    end
    local key = target_key or ("gl:" .. repo)
    local lock_entry, lock_failed = lock_entry_for(key, "gl")
    if lock_failed or (lock_entry and tag and lock_entry.version ~= tag) then
        return nil
    end
    local resolved_tag = tag or (lock_entry and lock_entry.version) or nil

    local release
    if lock_entry then
        release = {
            tag_name = lock_entry.version,
            assets = { links = { { name = lock_entry.asset, url = lock_entry.url } } },
        }
    else
        release = gitlab_release_for(user, name, resolved_tag)
    end
    if not release then
        return nil
    end

    local manifest = fetch_manifest(klua.raw_gitlab, user, name, resolved_tag, "gitlab")
    if release.tag_name and release.tag_name ~= resolved_tag then
        manifest = fetch_manifest(klua.raw_gitlab, user, name, release.tag_name, "gitlab")
            or manifest
    end
    local assets = {}
    for _, link in ipairs((release.assets and release.assets.links) or {}) do
        assets[#assets + 1] = { name = link.name or "", browser_download_url = link.url }
    end
    local asset = lock_entry and assets[1]
        or select_asset(assets, manifest, klua.platform())
    if not asset or not asset.browser_download_url then
        return nil
    end
    local asset_name = basename(asset.browser_download_url or asset.name)
    return {
        url = asset.browser_download_url,
        path = klua.paths.cache .. "/downloads/" .. asset_name,
        label = "gl:" .. repo,
    }
end

local function url_download_plan(rest, target_key)
    if not string.match(rest, "^https?://") then
        return nil
    end
    local key = target_key or ("url:" .. rest)
    local lock_entry, lock_failed = lock_entry_for(key, "url")
    if lock_failed then
        return nil
    end
    local url = lock_entry and lock_entry.url or rest
    local path_part = string.match(url, "^https?://[^/]+(/[^?#]*)") or "/"
    local asset_name = lock_entry and lock_entry.asset or basename(path_part)
    if not asset_name or asset_name == "" or asset_name == "/" then
        return nil
    end
    return {
        url = url,
        path = klua.paths.cache .. "/downloads/" .. asset_name,
        label = key,
    }
end

local function plan_download(target)
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    if not scheme then
        local resolved = resolve_alias(target)
        if not resolved then
            return nil
        end
        return plan_download(resolved)
    end
    if scheme == "gh" then
        return github_download_plan(rest, target)
    elseif scheme == "gl" then
        return gitlab_download_plan(rest, target)
    elseif scheme == "url" then
        return url_download_plan(rest, target)
    end
    return nil
end

local function prefetch_downloads(targets)
    local by_path, order = {}, {}
    for _, target in ipairs(targets) do
        local job = plan_download(target)
        if job then
            local previous = by_path[job.path]
            if previous == nil then
                by_path[job.path] = job
                order[#order + 1] = job.path
            elseif previous and previous.url ~= job.url then
                -- Two different assets share a cache filename; leave both to
                -- the normal sequential provider path instead of racing.
                by_path[job.path] = false
            end
        end
    end

    local jobs = {}
    for _, path in ipairs(order) do
        local job = by_path[path]
        if job then
            jobs[#jobs + 1] = job
        end
    end
    if #jobs == 0 then
        return
    end

    if #jobs == 1 then
        local job = jobs[1]
        local ok = native_download(job.url, job.path)
        if ok then
            prefetched_downloads[prefetch_key(job.url, job.path)] = { ok = true }
        end
        return
    end

    klua.info("batch: downloading " .. #jobs .. " asset(s) in parallel (max 8 workers)")
    local requests = {}
    for index, job in ipairs(jobs) do
        requests[index] = { url = job.url, dest = job.path }
    end
    local results = klua.download_batch(requests)
    for index, result in ipairs(results) do
        local job = jobs[index]
        if result.ok == true then
            prefetched_downloads[prefetch_key(job.url, job.path)] = { ok = true }
            klua.info("batch: " .. job.label .. " -> " .. basename(job.path))
        else
            -- Prefetch is best-effort: leave the cache empty so the normal
            -- provider path retries sequentially and reports its own error.
            klua.warn("batch download failed for " .. job.label .. ": "
                .. tostring(result.error))
        end
    end
end

-- ---------------------------------------------------------------------------
-- System package delegation (sys: and klua.yaml depends:)
--
-- Package names are validated and shell-quoted. Installation is idempotent:
-- status is checked first, and every missing package from one klua invocation
-- is installed with a single manager command instead of one sudo per package.
-- ---------------------------------------------------------------------------

local SYSTEM_SCHEMES = {
    apt = true,
    ["apt-get"] = true,
    dnf = true,
    yum = true,
    pacman = true,
    apk = true,
    brew = true,
    sys = true,
}

local SYSTEM_MANAGERS = {
    apt = {
        probe = "dpkg-query",
        status = function(pkg)
            return "dpkg-query -W -f='${Status}' " .. shq(pkg)
                .. " 2>/dev/null | grep -qx 'install ok installed'"
        end,
        install = "apt-get install -y -- %s",
        install_bin = "apt-get",
        uninstall = "apt-get remove -y -- %s",
    },
    dnf = {
        probe = "dnf",
        status = function(pkg) return "rpm -q " .. shq(pkg) .. " >/dev/null 2>&1" end,
        install = "dnf install -y %s",
        install_bin = "dnf",
        uninstall = "dnf remove -y %s",
    },
    yum = {
        probe = "yum",
        status = function(pkg) return "rpm -q " .. shq(pkg) .. " >/dev/null 2>&1" end,
        install = "yum install -y %s",
        install_bin = "yum",
        uninstall = "yum remove -y %s",
    },
    pacman = {
        probe = "pacman",
        status = function(pkg) return "pacman -Q " .. shq(pkg) .. " >/dev/null 2>&1" end,
        install = "pacman -S --noconfirm -- %s",
        install_bin = "pacman",
        uninstall = "pacman -R --noconfirm -- %s",
    },
    apk = {
        probe = "apk",
        status = function(pkg) return "apk info -e " .. shq(pkg) .. " >/dev/null 2>&1" end,
        install = "apk add %s",
        install_bin = "apk",
        uninstall = "apk del %s",
    },
    brew = {
        probe = "brew",
        status = function(pkg) return "brew list " .. shq(pkg) .. " >/dev/null 2>&1" end,
        install = "brew install %s",
        install_bin = "brew",
        uninstall = "brew uninstall %s",
    },
}
-- `apt-get:` targets and explicit manager overrides share the apt spec.
SYSTEM_MANAGERS["apt-get"] = SYSTEM_MANAGERS.apt

local function canonical_system_manager(name)
    if name == "apt-get" then
        return "apt"
    end
    return name
end

local system_queue = {}
local system_seen = {}

-- System packages are tracked with a lightweight store marker so `list` and
-- `remove` can treat delegated packages like any other klua-managed package.
local function system_marker_dir(manager, pkg)
    return klua.paths.store .. "/sys/" .. canonical_system_manager(manager) .. "/" .. pkg
end

local function record_system_marker(manager, pkg)
    local dir = system_marker_dir(manager, pkg)
    if klua.is_dir(dir) then
        return true
    end
    if not klua.mkdir(dir) then
        klua.warn("could not create system marker " .. dir)
        return false
    end
    local body = "manager: " .. canonical_system_manager(manager)
        .. "\npackage: " .. pkg .. "\n"
    if not klua.write_file(dir .. "/.klua-system", body) then
        klua.warn("could not write system marker in " .. dir)
        return false
    end
    return true
end

-- All recorded markers for a package, across managers. A package can legally
-- appear under more than one manager on a machine, so removal handles each.
local function system_marker_entries(pkg)
    local entries = {}
    local sys_root = klua.paths.store .. "/sys"
    for _, manager in ipairs(klua.list_dir(sys_root)) do
        if manager.is_dir then
            local marker = system_marker_dir(manager.name, pkg)
            if klua.is_dir(marker) then
                entries[#entries + 1] = {
                    manager = canonical_system_manager(manager.name),
                    dir = marker,
                }
            end
        end
    end
    return entries
end

local function detect_system_manager()
    local configured = klua.system.manager
    if configured ~= nil then
        if type(configured) == "string" and configured ~= "" then
            local lower = string.lower(configured)
            local has_custom_hooks = type(klua.system.status) == "function"
                and type(klua.system.install) == "function"
            if not SYSTEM_MANAGERS[lower] and not has_custom_hooks then
                klua.error("unknown system package manager '" .. configured .. "'")
                return nil
            end
            return lower
        end
        klua.error("klua.system.manager must be a non-empty string")
        return nil
    end
    for _, name in ipairs({ "apt", "dnf", "yum", "pacman", "apk", "brew" }) do
        local spec = SYSTEM_MANAGERS[name]
        if klua.exec("command -v " .. spec.probe .. " >/dev/null 2>&1") == 0 then
            return name
        end
    end
    klua.error("could not detect a supported system package manager; "
        .. "set klua.system.manager in init.lua")
    return nil
end

local function parse_system_packages(rest)
    local packages, seen = {}, {}
    local normalized = string.gsub(tostring(rest or ""), ",", " ")
    for name in string.gmatch(normalized, "%S+") do
        if not string.match(name, "^[%w][%w.+_:-]*$") then
            klua.error("invalid system package name '" .. name .. "'")
            return nil
        end
        if not seen[name] then
            seen[name] = true
            packages[#packages + 1] = name
        end
    end
    if #packages == 0 then
        klua.error("sys: expected one or more package names")
        return nil
    end
    return packages
end

local function system_package_installed(manager, pkg)
    if type(klua.system.status) == "function" then
        local result = klua.system.status(pkg)
        return result == true or result == 0
    end
    if type(klua.system.status_cmd) == "string" then
        return klua.exec(string.format(klua.system.status_cmd, shq(pkg))) == 0
    end
    return klua.exec(SYSTEM_MANAGERS[manager].status(pkg)) == 0
end

-- `id -u` prints the numeric UID but exits 0 for every user, so the exit code
-- alone cannot identify root. Test the printed value instead.
local function is_root()
    return klua.exec("[ \"$(id -u)\" = 0 ]") == 0
end

local function sudo_prefix(manager)
    -- Homebrew is a user-space manager and must never be wrapped in sudo.
    if manager == "brew" then
        return ""
    end
    if is_root() then
        return ""
    end
    if klua.exec("command -v sudo >/dev/null 2>&1") == 0 then
        return "sudo "
    end
    klua.warn("not root and sudo is unavailable; system operation may fail")
    return ""
end

local function system_uninstall_command(manager, packages)
    if type(klua.system.uninstall) == "function" then
        return nil
    end
    if type(klua.system.uninstall_cmd) == "string" then
        local quoted = {}
        for _, pkg in ipairs(packages) do
            quoted[#quoted + 1] = shq(pkg)
        end
        return string.format(klua.system.uninstall_cmd, table.concat(quoted, " "))
    end
    local spec = SYSTEM_MANAGERS[manager]
    if not spec or not spec.uninstall then
        return nil
    end
    local quoted = {}
    for _, pkg in ipairs(packages) do
        quoted[#quoted + 1] = shq(pkg)
    end
    local prefix = sudo_prefix(manager)
    if spec.install_bin and klua.exec("command -v " .. spec.install_bin .. " >/dev/null 2>&1") ~= 0 then
        return nil
    end
    return prefix .. string.format(spec.uninstall, table.concat(quoted, " "))
end

-- Remove tracked system packages. Returns an exit code; each marker is removed
-- only after its manager confirms the uninstall succeeded.
local function uninstall_system_packages(rest)
    local packages = parse_system_packages(rest)
    if not packages then
        return 1
    end
    local status = 0
    for _, pkg in ipairs(packages) do
        local markers = system_marker_entries(pkg)
        if #markers == 0 then
            klua.error("package not installed: sys:" .. pkg)
            status = 1
        else
            for _, marker in ipairs(markers) do
                local command = system_uninstall_command(marker.manager, { pkg })
                if dry_run() then
                    if command then
                        dry_run_notice("would run: " .. command)
                    else
                        dry_run_notice("would call the configured system uninstaller for: " .. pkg)
                    end
                else
                    local code
                    if type(klua.system.uninstall) == "function" then
                        local result = klua.system.uninstall({ pkg })
                        code = result == true and 0 or (type(result) == "number" and result or 1)
                    elseif type(klua.system.uninstall_cmd) == "string" then
                        code = klua.exec(string.format(klua.system.uninstall_cmd, shq(pkg)))
                    elseif command then
                        klua.info("sys: " .. command)
                        code = klua.exec(command)
                    else
                        klua.error("no uninstaller available for " .. marker.manager)
                        code = 1
                    end
                    if code ~= 0 then
                        klua.error("sys: failed to remove " .. pkg .. " with " .. marker.manager)
                        status = 1
                    else
                        local ok, err = klua.remove(marker.dir)
                        if not ok then
                            klua.error("could not remove system marker " .. marker.dir
                                .. ": " .. tostring(err))
                            status = 1
                        else
                            klua.info("removed sys:" .. pkg .. " (" .. marker.manager .. ")")
                        end
                    end
                end
            end
        end
    end
    return status
end

-- Build the exact command a manager would run. Returns nil for a custom Lua
-- installer (there is no shell command to preview in that case).
local function system_command_for(manager, packages)
    if type(klua.system.install) == "function" then
        return nil
    end
    if type(klua.system.install_cmd) == "string" then
        local quoted = {}
        for _, pkg in ipairs(packages) do
            quoted[#quoted + 1] = shq(pkg)
        end
        return string.format(klua.system.install_cmd, table.concat(quoted, " "))
    end
    local spec = SYSTEM_MANAGERS[manager]
    if not spec then
        return nil
    end
    local quoted = {}
    for _, pkg in ipairs(packages) do
        quoted[#quoted + 1] = shq(pkg)
    end
    local prefix = sudo_prefix(manager)
    if spec.install_bin and klua.exec("command -v " .. spec.install_bin .. " >/dev/null 2>&1") ~= 0 then
        return nil
    end
    return prefix .. string.format(spec.install, table.concat(quoted, " "))
end

local function install_system_batch(manager, packages)
    if dry_run() then
        local command = system_command_for(manager, packages)
        if command then
            dry_run_notice("would run: " .. command)
        else
            dry_run_notice("would call the configured system installer for: "
                .. table.concat(packages, ", "))
        end
        return 0
    end
    if type(klua.system.install) == "function" then
        local result = klua.system.install(packages)
        return result == true and 0 or (type(result) == "number" and result or 1)
    end
    if type(klua.system.install_cmd) == "string" then
        local quoted = {}
        for _, pkg in ipairs(packages) do
            quoted[#quoted + 1] = shq(pkg)
        end
        return klua.exec(string.format(klua.system.install_cmd, table.concat(quoted, " ")))
    end
    local spec = SYSTEM_MANAGERS[manager]
    local quoted = {}
    for _, pkg in ipairs(packages) do
        quoted[#quoted + 1] = shq(pkg)
    end
    local prefix = sudo_prefix(manager)
    if spec.install_bin and klua.exec("command -v " .. spec.install_bin .. " >/dev/null 2>&1") ~= 0 then
        klua.error("system package manager '" .. spec.install_bin .. "' is not available")
        return 1
    end
    local command = prefix .. string.format(spec.install, table.concat(quoted, " "))
    klua.info("sys: " .. command)
    return klua.exec(command)
end

local function queue_system_packages(packages, explicit_manager)
    local added = 0
    local manager = explicit_manager and canonical_system_manager(explicit_manager) or nil
    for _, pkg in ipairs(packages) do
        if system_seen[pkg] then
            local entry = system_queue[system_seen[pkg]]
            if not entry.manager and manager then
                entry.manager = manager
            end
        else
            system_seen[pkg] = #system_queue + 1
            system_queue[#system_queue + 1] = { pkg = pkg, manager = manager }
            added = added + 1
        end
    end
    return added
end

flush_system_packages = function()
    if #system_queue == 0 then
        return 0
    end
    local queued = system_queue
    system_queue = {}
    system_seen = {}

    local detected
    for _, entry in ipairs(queued) do
        if not entry.manager then
            if not detected then
                detected = detect_system_manager()
                if not detected then
                    return 1
                end
            end
            entry.manager = canonical_system_manager(detected)
        end
    end

    -- Explicit manager schemes are kept separate instead of being batched into
    -- one detected manager command.
    local groups, order = {}, {}
    for _, entry in ipairs(queued) do
        if not groups[entry.manager] then
            groups[entry.manager] = {}
            order[#order + 1] = entry.manager
        end
        local group = groups[entry.manager]
        group[#group + 1] = entry.pkg
    end

    local status = 0
    for _, manager in ipairs(order) do
        local packages = groups[manager]
        local missing, confirmed = {}, {}
        for _, pkg in ipairs(packages) do
            if system_package_installed(manager, pkg) then
                klua.info("sys: '" .. pkg .. "' is already installed")
                confirmed[pkg] = true
            else
                missing[#missing + 1] = pkg
            end
        end

        if #missing == 0 then
            klua.info("sys: all " .. #packages .. " requested package(s) are already installed")
        else
            if dry_run() then
                dry_run_notice("would install " .. #missing .. " missing package(s) with "
                    .. manager .. ": " .. table.concat(missing, ", "))
            else
                klua.info("sys: installing " .. #missing .. " missing package(s) with "
                    .. manager .. ": " .. table.concat(missing, ", "))
            end
            if install_system_batch(manager, missing) ~= 0 then
                klua.error("sys: failed to install package(s): " .. table.concat(missing, ", "))
                status = 1
            elseif dry_run() then
                -- Preview only: no marker or package state is changed.
            else
                local failed = {}
                for _, pkg in ipairs(missing) do
                    if not system_package_installed(manager, pkg) then
                        failed[#failed + 1] = pkg
                    else
                        confirmed[pkg] = true
                    end
                end
                if #failed > 0 then
                    klua.warn("sys: package(s) still not available after install: "
                        .. table.concat(failed, ", "))
                    status = 1
                else
                    klua.info("sys: installed " .. #missing .. " package(s)")
                end
            end
        end

        if not dry_run() then
            for pkg in pairs(confirmed) do
                record_system_marker(manager, pkg)
            end
        end
    end
    return status
end

local function system_install(rest, target)
    local packages = parse_system_packages(rest)
    if not packages then
        return 1
    end
    local scheme = string.match(target or "", "^([%w][%w+_-]*):")
    queue_system_packages(packages, scheme ~= "sys" and scheme or nil)
    return 0
end

klua.register_provider("sys", system_install)
for _, scheme in ipairs({ "apt", "apt-get", "dnf", "yum", "pacman", "apk", "brew" }) do
    klua.register_provider(scheme, system_install)
end

-- Manifest `depends:` entries and the Lua dependency resolver ---------------
--
-- klua does not pull in a SAT solver. Constraints are resolved greedily from
-- installed and release versions, then the dependency graph is topologically
-- sorted. Cycles are reported instead of recursively installing forever.
--
-- Supported constraints: ^1.2.3, ~1.2.3, >=1.2.3, <=1.2.3, =1.2.3 and exact
-- release tags. System packages are delegated in one batch as before.

local function raw_dependency_items(manifest)
    local items = {}
    local function add(value, constraint, system)
        if type(value) == "string" then
            items[#items + 1] = { spec = value, constraint = constraint, system = system }
        elseif type(value) == "table" and type(value.target) == "string" then
            items[#items + 1] = {
                spec = value.target,
                constraint = value.version or value.constraint or constraint,
                system = value.system or system,
                nested = type(value.depends) == "table" and value.depends or nil,
            }
        end
    end
    local value = manifest and manifest.depends
    if type(value) == "string" then
        add(value)
    elseif type(value) == "table" then
        if value[1] ~= nil then
            for _, item in ipairs(value) do
                add(item)
            end
        else
            for _, key in ipairs({ "system", "packages" }) do
                local group = value[key]
                if type(group) == "string" then
                    add(group, nil, key == "system")
                elseif type(group) == "table" then
                    for _, item in ipairs(group) do
                        add(item, nil, key == "system")
                    end
                end
            end
        end
    end
    return items
end

local function parse_dependency(raw)
    if type(raw) == "string" then
        raw = { spec = raw }
    elseif type(raw) ~= "table" then
        raw = {}
    end
    local spec = raw.spec or raw.target
    local target, version
    if type(spec) == "string" then
        target, version = string.match(spec, "^(.+)@(.+)$")
        if not target then
            target, version = string.match(spec, "^(%S+)%s+(.+)$")
        end
    end
    target = target or spec
    local constraint = raw.constraint or raw.version or version
    local nested = raw.nested or (type(raw.depends) == "table" and raw.depends or nil)
    if type(target) ~= "string" then
        return { invalid = true, target = target }
    end
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    if raw.system == true or (scheme and SYSTEM_SCHEMES[scheme]) then
        local packages = parse_system_packages(scheme and rest or target)
        return { system = true, packages = packages, target = scheme and rest or target }
    end
    if not scheme then
        -- Bare names in `depends:` historically delegate to the system package
        -- manager. klua package dependencies must use an explicit scheme.
        local packages = parse_system_packages(target)
        if packages then
            return { system = true, packages = packages, target = target }
        end
    end
    return { target = target, constraint = constraint, nested = nested }
end

local function parse_semver(value)
    local text = string.match(tostring(value or ""), "^[vV]?(.+)$") or ""
    local major, minor, patch = string.match(text, "^(%d+)%.?(%d*)%.?(%d*)")
    if not major then
        return nil
    end
    return {
        major = tonumber(major),
        minor = tonumber(minor ~= "" and minor or "0"),
        patch = tonumber(patch ~= "" and patch or "0"),
    }
end

local function compare_versions(a, b)
    local left, right = parse_semver(a), parse_semver(b)
    if left and right then
        for _, field in ipairs({ "major", "minor", "patch" }) do
            if left[field] ~= right[field] then
                return left[field] < right[field] and -1 or 1
            end
        end
        return 0
    end
    local la = string.match(tostring(a), "^[vV]?(.+)$") or tostring(a)
    local lb = string.match(tostring(b), "^[vV]?(.+)$") or tostring(b)
    if la == lb then
        return 0
    end
    return natural_version_less(la, lb) and -1 or 1
end

local function constraint_matches(version, constraint)
    if not constraint or constraint == "" then
        return true
    end
    local operator, wanted
    for _, candidate in ipairs({ ">=", "<=", "==", "=", "~", "^" }) do
        if string.sub(constraint, 1, #candidate) == candidate then
            operator = candidate
            wanted = string.match(string.sub(constraint, #candidate + 1), "^%s*(.+)$")
            break
        end
    end
    if not operator then
        local actual = string.match(tostring(version), "^[vV]?(.+)$") or tostring(version)
        local expected = string.match(tostring(constraint), "^[vV]?(.+)$") or tostring(constraint)
        return actual == expected
    end
    local cmp = compare_versions(version, wanted)
    if operator == ">=" then
        return cmp >= 0
    elseif operator == "<=" then
        return cmp <= 0
    elseif operator == "=" or operator == "==" then
        return cmp == 0
    end
    local base = parse_semver(wanted)
    local current = parse_semver(version)
    if not base or not current or cmp < 0 then
        return false
    end
    if operator == "^" then
        local upper
        if base.major > 0 then
            upper = { major = base.major + 1, minor = 0, patch = 0 }
        elseif base.minor > 0 then
            upper = { major = 0, minor = base.minor + 1, patch = 0 }
        else
            upper = { major = 0, minor = 0, patch = base.patch + 1 }
        end
        return current.major < upper.major
            or (current.major == upper.major and current.minor < upper.minor)
            or (current.major == upper.major and current.minor == upper.minor
                and current.patch < upper.patch)
    end
    -- ~1.2.3 allows patch updates inside the same minor series.
    return current.major == base.major and current.minor == base.minor
end

local function dependency_candidates(target, options)
    if options and type(options.versions) == "table"
        and type(options.versions[target]) == "table" then
        return dedupe(options.versions[target])
    end
    local versions = {}
    local function add(version)
        if version and version ~= "" then
            versions[#versions + 1] = tostring(version)
        end
    end
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    local base = scheme and store_path_for(scheme, rest) or nil
    if base then
        for _, entry in ipairs(sorted_versions(klua.list_dir(base))) do
            add(entry.name)
        end
    end
    if scheme == "url" then
        add("direct")
    elseif scheme == "gh" or scheme == "gl" then
        local user, name = string.match(rest or "", "^([^/@]+)/([^/@]+)")
        if user then
            if scheme == "gh" then
                local remote = github_release_versions(user, name)
                for _, version in ipairs(remote or {}) do
                    add(version)
                end
            else
                local remote = gitlab_release_versions(user, name)
                for _, version in ipairs(remote or {}) do
                    add(version)
                end
            end
        end
    end
    return dedupe(versions)
end

local function select_dependency_version(target, constraints, options)
    local candidates = dependency_candidates(target, options)
    if #candidates == 0 then
        local constraint = constraints and constraints[1]
        if constraint and string.match(constraint, "^[%w%.%-+_]+$") then
            return constraint
        end
        return nil
    end
    local best
    for _, version in ipairs(candidates) do
        local matches = true
        for _, constraint in ipairs(constraints or {}) do
            if not constraint_matches(version, constraint) then
                matches = false
                break
            end
        end
        if matches and (not best or compare_versions(version, best) > 0) then
            best = version
        end
    end
    return best
end

local function topo_sort(nodes, edges)
    local indegree = {}
    for node in pairs(nodes) do
        indegree[node] = 0
    end
    for target, parents in pairs(edges) do
        for _, parent in ipairs(parents) do
            indegree[parent] = (indegree[parent] or 0) + 1
        end
    end
    local ready = {}
    for node, degree in pairs(indegree) do
        if degree == 0 then
            ready[#ready + 1] = node
        end
    end
    table.sort(ready)
    local order = {}
    while #ready > 0 do
        local node = table.remove(ready, 1)
        order[#order + 1] = node
        for _, parent in ipairs(edges[node] or {}) do
            indegree[parent] = indegree[parent] - 1
            if indegree[parent] == 0 then
                ready[#ready + 1] = parent
            end
        end
        table.sort(ready)
    end
    do
        for node in pairs(nodes) do
            local found = false
            for _, item in ipairs(order) do
                if item == node then
                    found = true
                    break
                end
            end
            if not found then
                return nil, "dependency cycle detected at " .. node
            end
        end
    end
    return order
end

local function resolve_dependencies(manifest, options)
    local nodes, edges = {}, {}
    local constraints = {}
    local system_packages = {}
    local visited = {}

    local function add_constraint(target, constraint)
        if constraint and constraint ~= "" then
            constraints[target] = constraints[target] or {}
            for _, existing in ipairs(constraints[target]) do
                if existing == constraint then
                    return
                end
            end
            constraints[target][#constraints[target] + 1] = constraint
        end
    end

    local function add_edge(dependency, dependent)
        if not dependent or dependent == dependency or not nodes[dependent] then
            return
        end
        for _, existing in ipairs(edges[dependency] or {}) do
            if existing == dependent then
                return
            end
        end
        edges[dependency][#edges[dependency] + 1] = dependent
    end

    local function visit(raw, parent)
        local item = parse_dependency(raw)
        if item.invalid then
            guardrail_skip(tostring(item.target or "dependency"))
            return true
        end
        if item.system then
            if not item.packages then
                return nil, "could not parse system dependency: " .. tostring(item.target)
            end
            for _, pkg in ipairs(item.packages) do
                system_packages[#system_packages + 1] = pkg
            end
            return true
        end
        if not check_target(item.target) then
            return true
        end
        local resolved = item.target
        if not string.match(resolved, "^[%w][%w+_-]*:") then
            local alias, err = resolve_alias(split_at_tag(resolved))
            if not alias then
                return nil, err
            end
            resolved = alias
        end
        nodes[resolved] = true
        edges[resolved] = edges[resolved] or {}
        add_constraint(resolved, item.constraint)
        add_edge(resolved, parent)
        if not visited[resolved] then
            visited[resolved] = true
            for _, nested in ipairs(item.nested or {}) do
                local ok, err = visit(nested, resolved)
                if not ok then
                    return nil, err
                end
            end
        end
        return true
    end

    local root = (klua.install_opts or {})._current_target
    for _, raw in ipairs(raw_dependency_items(manifest)) do
        local ok, err = visit(raw, root)
        if not ok then
            return nil, nil, err
        end
    end

    local order, cycle = topo_sort(nodes, edges)
    if not order then
        return nil, nil, cycle
    end

    local selected = {}
    for _, target in ipairs(order) do
        selected[target] = select_dependency_version(target, constraints[target], options)
    end
    return order, selected, nil, system_packages, constraints
end

install_dependencies = function(manifest)
    local order, selected, err, system_packages = resolve_dependencies(manifest)
    if not order then
        klua.error("dependency resolution failed: " .. tostring(err))
        return 1
    end
    local opts = klua.install_opts or {}
    opts._dependency_seen = opts._dependency_seen or {}
    for _, target in ipairs(order) do
        if not opts._dependency_seen[target] then
            opts._dependency_seen[target] = true
            local version = selected[target]
            local install_target = version and (target .. "@" .. version) or target
            local code = install_one(install_target)
            if code ~= 0 then
                return code
            end
            set_lock_metadata(target, { auto_installed = true })
        end
    end
    if #system_packages > 0 then
        queue_system_packages(system_packages)
    end
    return 0
end

klua.dependencies = {
    resolve = function(manifest, options)
        local order, selected, err, systems, constraints = resolve_dependencies(manifest, options)
        if not order then
            return nil, err
        end
        return {
            order = order,
            selected = selected,
            system = systems,
            constraints = constraints
        }
    end,
    satisfies = constraint_matches,
    parse = parse_dependency,
    compare = compare_versions,
}

-- ---------------------------------------------------------------------------
-- Install dispatch
-- ---------------------------------------------------------------------------

local function install_one(target)
    if not check_target(target) then
        return 0 -- the guardrail already warned and skipped this item
    end
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    if not scheme then
        local name = split_at_tag(target)
        local resolved, err, candidates = resolve_versioned_alias(target)
        if not resolved then
            local suggestion = closest_match(name or target, candidates or {})
            if suggestion then
                klua.warn("did you mean '" .. suggestion .. "'?")
            end
            klua.error(err)
            return 1
        end
        klua.info("resolved '" .. target .. "' -> " .. resolved)
        return install_one(resolved)
    end

    local provider = klua.providers[scheme]
    if not provider then
        klua.error("no provider registered for scheme '" .. scheme .. "'")
        return 1
    end
    if (klua.cli_flags or {}).locked and scheme ~= "sys"
        and not SYSTEM_SCHEMES[scheme] then
        local _, failed = lock_entry_for(target)
        if failed then
            return 1
        end
    end
    local opts = klua.install_opts or {}
    local saved_target = opts._current_target
    opts._current_target = target
    local ok, result = pcall(provider, rest, target)
    opts._current_target = saved_target
    if not ok then
        klua.error("provider '" .. scheme .. "' failed: " .. tostring(result))
        return 1
    end
    if type(result) == "number" then
        return result
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- Store introspection (shared by list and upgrade)
-- ---------------------------------------------------------------------------

installed_packages = function()
    local result = {}
    for _, provider in ipairs(klua.list_dir(klua.paths.store)) do
        if provider.is_dir then
            if provider.name == "sys" then
                -- Delegated packages use a lightweight marker directory instead
                -- of version directories.
                for _, manager in ipairs(klua.list_dir(provider.path)) do
                    if manager.is_dir then
                        for _, pkg in ipairs(klua.list_dir(manager.path)) do
                            if pkg.is_dir then
                                result[#result + 1] = {
                                    provider = "sys",
                                    user = canonical_system_manager(manager.name),
                                    manager = canonical_system_manager(manager.name),
                                    repo = pkg.name,
                                    version = "",
                                    target = "sys:" .. pkg.name,
                                    system = true,
                                }
                            end
                        end
                    end
                end
            else
                for _, user in ipairs(klua.list_dir(provider.path)) do
                    if user.is_dir then
                        for _, repo in ipairs(klua.list_dir(user.path)) do
                            if repo.is_dir then
                                for _, version in ipairs(klua.list_dir(repo.path)) do
                                    if version.is_dir then
                                        result[#result + 1] = {
                                            provider = provider.name,
                                            user = user.name,
                                            repo = repo.name,
                                            version = version.name,
                                            target = provider.name .. ":" .. user.name
                                                .. "/" .. repo.name,
                                        }
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    return result
end

-- Natural (digit-aware) version comparison: 1.10.0 sorts after 1.9.0.
natural_version_less = function(a, b)
    local i, j = 1, 1
    while i <= #a and j <= #b do
        local da, db = string.match(a, "^%d+", i), string.match(b, "^%d+", j)
        if da and db then
            local va, vb = tonumber(da), tonumber(db)
            if va ~= vb then
                return va < vb
            end
            i, j = i + #da, j + #db
        else
            local ca, cb = string.sub(a, i, i), string.sub(b, j, j)
            if ca ~= cb then
                return ca < cb
            end
            i, j = i + 1, j + 1
        end
    end
    return (#a - i) < (#b - j)
end

local function sorted_versions(entries)
    local copy = {}
    for _, entry in ipairs(entries) do
        if entry.is_dir then
            copy[#copy + 1] = entry
        end
    end
    table.sort(copy, function(a, b)
        return natural_version_less(a.name, b.name)
    end)
    return copy
end

-- Latest stored version for a scheme target (nil when not installed).
current_version = function(target)
    local scheme, user, repo = string.match(target, "^([%w][%w+_-]*):([^/@]+)/([^/@]+)")
    if not scheme then
        return nil
    end
    local versions = sorted_versions(
        klua.list_dir(klua.paths.store .. "/" .. scheme .. "/" .. user .. "/" .. repo))
    if #versions == 0 then
        return nil
    end
    return versions[#versions].name
end

-- ---------------------------------------------------------------------------
-- packages.yaml helpers (add / sync)
-- ---------------------------------------------------------------------------

local function yaml_quote(value)
    local escaped = string.gsub(value, "\\", "\\\\")
    escaped = string.gsub(escaped, '"', '\\"')
    escaped = string.gsub(escaped, "\n", "\\n")
    escaped = string.gsub(escaped, "\r", "\\r")
    escaped = string.gsub(escaped, "\t", "\\t")
    return '"' .. escaped .. '"'
end

local function load_packages_file()
    local includes, packages, pins = {}, {}, {}
    if klua.file_exists(klua.paths.packages) then
        local content = klua.read_file(klua.paths.packages)
        local doc = content and klua.yaml_parse(content)
        if type(doc) == "table" then
            if type(doc.includes) == "table" then
                includes = doc.includes
            end
            if type(doc.packages) == "table" then
                packages = doc.packages
            end
            if type(doc.pins) == "table" then
                pins = doc.pins
            end
        end
    end
    -- Normalise package entries: inline table entries with `pin: true` are
    -- accepted as a compact alternative to the top-level `pins:` map.
    local plain = {}
    for _, entry in ipairs(packages) do
        if type(entry) == "string" then
            plain[#plain + 1] = entry
        elseif type(entry) == "table" and type(entry.target) == "string" then
            plain[#plain + 1] = entry.target
            if entry.pin == true then
                pins[entry.target] = { pin = true, version = entry.version }
            end
        end
    end
    return includes, plain, pins
end

local function save_packages_file(includes, packages, pins)
    local lines = {}
    if #includes > 0 then
        lines[#lines + 1] = "includes:"
        for _, url in ipairs(includes) do
            lines[#lines + 1] = "  - " .. yaml_quote(url)
        end
    end
    lines[#lines + 1] = "packages:"
    for _, target in ipairs(packages) do
        lines[#lines + 1] = "  - " .. yaml_quote(target)
    end
    pins = pins or {}
    local keys = {}
    for key in pairs(pins) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    if #keys > 0 then
        lines[#lines + 1] = "pins:"
        for _, key in ipairs(keys) do
            local entry = pins[key]
            if type(entry) == "table" and entry.pin == true then
                lines[#lines + 1] = "  " .. yaml_quote(key) .. ":"
                lines[#lines + 1] = "    pin: true"
                if entry.version and entry.version ~= "" then
                    lines[#lines + 1] = "    version: " .. yaml_quote(tostring(entry.version))
                end
            end
        end
    end
    local ok, err = klua.write_file(klua.paths.packages, table.concat(lines, "\n") .. "\n")
    if not ok then
        klua.error("could not write packages.yaml: " .. tostring(err))
        return false
    end
    return true
end

-- Pins are stored in packages.yaml as `pins: <target>: {pin: true, ...}`.
-- A pinned version is used by install/sync; upgrade skips pinned targets.
local function pin_for_target(target)
    local _, _, pins = load_packages_file()
    local entry = pins[target]
    if not entry then
        local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
        if scheme then
            local base = string.match(rest, "^([^@]+)") or rest
            entry = pins[scheme .. ":" .. base]
        end
    end
    return type(entry) == "table" and entry.pin == true and entry or nil
end

local function apply_pin(target)
    local _, tag = split_at_tag(target)
    if tag then
        return target
    end
    local entry = pin_for_target(target)
    if entry and entry.version and entry.version ~= "" then
        return target .. "@" .. entry.version
    end
    return target
end

-- ---------------------------------------------------------------------------
-- Reproducible lockfile (packages.lock.yaml)
--
-- The lockfile maps a canonical scheme target to the exact resolution used by
-- a successful install: version/tag, selected asset, its URL and SHA-256.
-- `--lock` records those values; `--locked` requires them and never performs
-- fresh release discovery.
-- ---------------------------------------------------------------------------

local function canonical_lock_target(target)
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    if scheme == "gh" or scheme == "gl" then
        local repo = string.match(rest, "^([^@]+)") or rest
        return scheme .. ":" .. repo
    end
    return target
end

local function load_lockfile()
    if klua.lockfile.loaded then
        return true
    end
    local entries, metadata = {}, {}
    if klua.file_exists(klua.paths.lock) then
        local content = klua.read_file(klua.paths.lock) or ""
        local doc, parse_err = klua.yaml_parse(content)
        if parse_err then
            klua.error("could not parse " .. klua.paths.lock .. ": " .. tostring(parse_err))
            return false
        end
        if type(doc) == "table" and type(doc.entries) == "table" then
            for key, entry in pairs(doc.entries) do
                if type(key) == "string" and type(entry) == "table" then
                    entries[key] = entry
                end
            end
        end
        if type(doc) == "table" and type(doc.metadata) == "table" then
            for key, entry in pairs(doc.metadata) do
                if type(key) == "string" and type(entry) == "table" then
                    metadata[key] = entry
                end
            end
        end
    end
    klua.lockfile.entries = entries
    klua.lockfile.metadata = metadata
    klua.lockfile.loaded = true
    return true
end

local function require_lockfile()
    if not klua.file_exists(klua.paths.lock) then
        klua.error("no " .. klua.paths.lock .. " found; run with --lock first")
        return false
    end
    return load_lockfile()
end

local function valid_sha256(value)
    return type(value) == "string" and string.match(value, "^%x+$") ~= nil and #value == 64
end

lock_entry_for = function(target, provider)
    local flags = klua.cli_flags or {}
    if not flags.locked then
        return nil
    end
    if not load_lockfile() then
        return nil
    end
    local key = canonical_lock_target(target)
    local entry = klua.lockfile.entries[key]
    if not entry then
        klua.error("--locked: no lock entry for '" .. key .. "' in " .. klua.paths.lock)
        return nil, true
    end
    if provider and entry.provider ~= provider then
        klua.error("--locked: '" .. key .. "' is locked to provider '"
            .. tostring(entry.provider) .. "', not '" .. provider .. "'")
        return nil, true
    end
    if not valid_sha256(entry.sha256) then
        klua.error("--locked: invalid sha256 for '" .. key .. "'")
        return nil, true
    end
    if type(entry.url) ~= "string" or entry.url == "" then
        klua.error("--locked: missing asset URL for '" .. key .. "'")
        return nil, true
    end
    return entry
end

record_lock_entry = function(target, provider, version, asset, url, sha256)
    local flags = klua.cli_flags or {}
    if not flags.lock then
        return
    end
    if not load_lockfile() then
        return
    end
    if not valid_sha256(sha256) then
        klua.warn("not locking '" .. target .. "': invalid SHA-256 digest")
        return
    end
    local key = canonical_lock_target(target)
    klua.lockfile.entries[key] = {
        provider = provider,
        version = tostring(version or ""),
        asset = tostring(asset or ""),
        url = tostring(url or ""),
        sha256 = string.lower(sha256),
    }
    klua.lockfile.dirty = true
end

local function write_lockfile()
    local keys = {}
    for key in pairs(klua.lockfile.entries) do
        keys[#keys + 1] = key
    end
    table.sort(keys)
    local lines = {
        "# Generated by klua sync/install --lock; do not edit by hand.",
        "version: 1",
        "entries:",
    }
    for _, key in ipairs(keys) do
        local entry = klua.lockfile.entries[key]
        lines[#lines + 1] = "  " .. yaml_quote(key) .. ":"
        lines[#lines + 1] = "    provider: " .. yaml_quote(tostring(entry.provider or ""))
        lines[#lines + 1] = "    version: " .. yaml_quote(tostring(entry.version or ""))
        lines[#lines + 1] = "    asset: " .. yaml_quote(tostring(entry.asset or ""))
        lines[#lines + 1] = "    url: " .. yaml_quote(tostring(entry.url or ""))
        lines[#lines + 1] = "    sha256: " .. yaml_quote(tostring(entry.sha256 or ""))
    end

    -- Compact ownership/state metadata is kept separate from --locked entries
    -- so an empty sha256 here can never weaken lock verification.
    local meta_keys = {}
    for key in pairs(klua.lockfile.metadata or {}) do
        meta_keys[#meta_keys + 1] = key
    end
    table.sort(meta_keys)
    if #meta_keys > 0 then
        lines[#lines + 1] = "metadata:"
        for _, key in ipairs(meta_keys) do
            local entry = klua.lockfile.metadata[key]
            lines[#lines + 1] = "  " .. yaml_quote(key) .. ":"
            if entry.auto_installed == true then
                lines[#lines + 1] = "    auto_installed: true"
            end
            local config_keys = {}
            for dest in pairs(entry.configs or {}) do
                config_keys[#config_keys + 1] = dest
            end
            table.sort(config_keys)
            if #config_keys > 0 then
                lines[#lines + 1] = "    configs:"
                for _, dest in ipairs(config_keys) do
                    lines[#lines + 1] = "      " .. yaml_quote(dest) .. ": "
                        .. yaml_quote(tostring(entry.configs[dest]))
                end
            end
        end
    end

    local ok, err = klua.write_file(klua.paths.lock, table.concat(lines, "\n") .. "\n")
    if not ok then
        klua.error("could not write " .. klua.paths.lock .. ": " .. tostring(err))
        return 1
    end
    klua.info("lockfile updated: " .. klua.paths.lock)
    klua.lockfile.dirty = false
    return 0
end

local function save_lockfile()
    local flags = klua.cli_flags or {}
    if not flags.lock and not klua.lockfile.dirty then
        return 0
    end
    if dry_run() then
        dry_run_notice("would update lockfile " .. klua.paths.lock)
        return 0
    end
    if not load_lockfile() then
        return 1
    end
    return write_lockfile()
end

-- Removing a package must not leave a stale pin behind: a later --locked run
-- would otherwise reinstall something the user deliberately uninstalled.
local function prune_lockfile(removed)
    if not klua.file_exists(klua.paths.lock) then
        return true
    end
    if not load_lockfile() then
        return false
    end
    local dropped = 0
    for key in pairs(removed) do
        local canonical = canonical_lock_target(key)
        if klua.lockfile.entries[canonical] then
            klua.lockfile.entries[canonical] = nil
            dropped = dropped + 1
        end
        if klua.lockfile.metadata[canonical] then
            klua.lockfile.metadata[canonical] = nil
            klua.lockfile.dirty = true
        end
    end
    if dropped == 0 and not klua.lockfile.dirty then
        return true
    end
    if dry_run() then
        dry_run_notice("would remove " .. dropped .. " lock entry/entries from "
            .. klua.paths.lock)
        return true
    end
    if write_lockfile() ~= 0 then
        return false
    end
    klua.info("lockfile pruned: " .. dropped .. " entry/entries removed")
    return true
end

-- Compact lockfile metadata is used for automatic-dependency ownership and
-- config SHA-256 tracking. It never participates in --locked verification.
get_lock_metadata = function(target)
    if not load_lockfile() then
        return nil
    end
    return klua.lockfile.metadata[canonical_lock_target(target)]
end

set_lock_metadata = function(target, data)
    if dry_run() then
        return 0
    end
    if not load_lockfile() then
        return 1
    end
    local key = canonical_lock_target(target)
    local entry = klua.lockfile.metadata[key]
    if type(entry) ~= "table" then
        entry = {}
        klua.lockfile.metadata[key] = entry
    end
    for name, value in pairs(data) do
        entry[name] = value
    end
    klua.lockfile.dirty = true
    return 0
end

config_expected_digest = function(target, dest)
    local entry = get_lock_metadata(target)
    return entry and type(entry.configs) == "table" and entry.configs[dest] or nil
end

record_config_digest = function(target, dest, digest)
    local entry = get_lock_metadata(target) or {}
    entry.configs = entry.configs or {}
    entry.configs[dest] = string.lower(digest)
    return set_lock_metadata(target, entry)
end

verify_locked_digest = function(payload, asset_name, entry, label)
    -- Locked digests are always enforced. --locked and --skip-checksum are
    -- rejected by the CLI, and this helper must fail closed even if called
    -- directly from custom Lua.
    local actual, err = klua.sha256(payload)
    if not actual or err then
        klua.error("could not compute SHA-256 for " .. asset_name .. ": " .. tostring(err))
        return 1
    end
    if string.lower(actual) ~= string.lower(entry.sha256) then
        klua.error("SHA-256 mismatch for " .. asset_name .. ": expected "
            .. entry.sha256 .. ", got " .. string.lower(actual) .. " (lockfile " .. label .. ")")
        return 1
    end
    klua.info("sha256 verified for " .. asset_name .. " (lockfile)")
    return 0
end

-- Custom providers can opt into the same lockfile policy by calling these
-- helpers with their resolved version, asset URL and digest.
klua.lockfile.require = require_lockfile
klua.lockfile.get = lock_entry_for
klua.lockfile.record = record_lock_entry
klua.lockfile.verify = verify_locked_digest
klua.lockfile.save = save_lockfile
klua.lockfile.prune = prune_lockfile

-- ---------------------------------------------------------------------------
-- Release listing, pinning and offline switching (v0.9.0)
-- ---------------------------------------------------------------------------

-- Listing releases must not spend the unauthenticated REST quota. GitHub's
-- Atom feed and releases page expose the tags without an API call; the REST
-- endpoint is only a last resort when both scrapes fail.
local function release_tags_from_html(body)
    local tags, seen = {}, {}
    for href in string.gmatch(body, [=[href=["']([^"']+)["']]=]) do
        local tag = tag_from_location(html_unescape(href))
        if tag and not seen[tag] then
            seen[tag] = true
            tags[#tags + 1] = tag
        end
    end
    return tags
end

local function github_atom_release_versions(user, name)
    local web = strip_trailing_slash(klua.github_web)
    local url = web .. "/" .. user .. "/" .. name .. "/releases.atom"
    local body, status, err = klua.http_get(url)
    if err or status ~= 200 then
        return nil, "could not fetch " .. url .. ": "
            .. tostring(err or ("HTTP " .. tostring(status)))
    end

    local tags, seen = {}, {}
    for entry in string.gmatch(body, "<entry[^>]*>(.-)</entry>") do
        local tag
        for href in string.gmatch(entry, [=[href=["']([^"']+)["']]=]) do
            tag = tag_from_location(html_unescape(href))
            if tag then
                break
            end
        end
        if not tag then
            local title = string.match(entry, "<title[^>]*>(.-)</title>")
            if title then
                title = html_unescape(string.match(title, "^%s*(.-)%s*$"))
                if title ~= "" then
                    tag = title
                end
            end
        end
        if tag and not seen[tag] then
            seen[tag] = true
            tags[#tags + 1] = tag
        end
    end
    if #tags == 0 then
        return nil, "no release entries in " .. url
    end
    return tags
end

local function github_web_release_versions(user, name)
    local web = strip_trailing_slash(klua.github_web)
    local url = web .. "/" .. user .. "/" .. name .. "/releases"
    local body, status, err = klua.http_get(url)
    if err or status ~= 200 then
        return nil, "could not fetch " .. url .. ": "
            .. tostring(err or ("HTTP " .. tostring(status)))
    end
    local tags = release_tags_from_html(body)
    if #tags == 0 then
        return nil, "no release tags in " .. url
    end
    return tags
end

github_release_versions = function(user, name)
    local versions, scrape_err = github_atom_release_versions(user, name)
    if not versions then
        versions, scrape_err = github_web_release_versions(user, name)
    end
    if versions then
        return versions
    end

    local api = klua.github_api .. "/repos/" .. user .. "/" .. name
        .. "/releases?per_page=100"
    local body, status, err = klua.http_get(api)
    if err then
        return nil, "request failed: " .. err
    end
    if status ~= 200 then
        return nil, "GitHub API returned HTTP " .. tostring(status)
            .. " (after " .. tostring(scrape_err) .. ")"
    end
    local releases, json_err = klua.json_parse(body)
    if type(releases) ~= "table" then
        return nil, "could not parse release JSON: " .. tostring(json_err)
    end
    versions = {}
    for _, release in ipairs(releases) do
        if type(release) == "table" then
            local tag = release.tag_name or release.name
            if tag and tag ~= "" then
                versions[#versions + 1] = tostring(tag)
            end
        end
    end
    if #versions == 0 then
        return nil, "no releases found"
    end
    return versions
end

gitlab_release_versions = function(user, name)
    local api = klua.gitlab_api .. "/projects/" .. user .. "%2F" .. name
        .. "/releases?per_page=100"
    local body, status, err = klua.http_get(api)
    if err then
        return nil, "request failed: " .. err
    end
    if status ~= 200 then
        return nil, "GitLab API returned HTTP " .. tostring(status)
    end
    local releases, json_err = klua.json_parse(body)
    if type(releases) ~= "table" then
        return nil, "could not parse release JSON: " .. tostring(json_err)
    end
    local versions = {}
    for _, release in ipairs(releases) do
        if type(release) == "table" then
            local tag = release.tag_name or release.name
            if tag and tag ~= "" then
                versions[#versions + 1] = tostring(tag)
            end
        end
    end
    if #versions == 0 then
        return nil, "no releases found"
    end
    return versions
end

local function installed_version_set(scheme, rest)
    local set = {}
    local base = store_path_for(scheme, rest)
    if not base then
        return set
    end
    for _, entry in ipairs(sorted_versions(klua.list_dir(base))) do
        set[entry.name] = true
    end
    return set
end

-- The active version is the one the ~/.local/bin symlinks point into. When a
-- package has never been linked (run-only staging), fall back to the newest
-- stored version.
local function active_version(scheme, rest)
    local base = store_path_for(scheme, rest)
    if not base then
        return nil
    end
    local pinned = split_at_tag(rest)
    if pinned and klua.is_dir(normalize_dir(base) .. "/" .. pinned) then
        return pinned
    end
    local entries = sorted_versions(klua.list_dir(base))
    if #entries == 0 then
        return nil
    end
    if scheme == "url" then
        return "direct"
    end
    for _, name in ipairs(linked_binaries(base)) do
        local target = klua.readlink(klua.paths.bin .. "/" .. name)
        if target then
            local full = normalize_dir(target)
            for _, entry in ipairs(entries) do
                local prefix = normalize_dir(base) .. "/" .. entry.name
                if full == prefix or string.sub(full, 1, #prefix + 1) == prefix .. "/" then
                    return entry.name
                end
            end
        end
    end
    return entries[#entries].name
end

-- Collect the binaries that were linked for a given store version. The
-- snapshot lets `use` and `remove` reproduce the exact link set offline,
-- including manifest-declared bin names and --as overrides.
save_link_snapshot = function(store_dir)
    local base = normalize_dir(store_dir)
    local lines = {}
    for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
        if not entry.is_dir then
            local target = klua.readlink(entry.path)
            if target then
                local full = normalize_dir(target)
                if full == base or string.sub(full, 1, #base + 1) == base .. "/" then
                    local relative = string.sub(full, #base + 2)
                    if relative ~= "" then
                        -- Store the link name as well: `install --as jq2` must
                        -- survive a later `use` switch to another version.
                        lines[#lines + 1] = entry.name .. "=" .. relative
                    end
                end
            end
        end
    end
    table.sort(lines)
    klua.write_file(store_dir .. "/.klua-links", table.concat(lines, "\n") .. "\n")
end

local function clear_package_links(base)
    for _, name in ipairs(linked_binaries(base)) do
        local ok, err = klua.remove(klua.paths.bin .. "/" .. name)
        if not ok then
            return false, err
        end
    end
    return true
end

local function relink_version(scheme, repo, version)
    local base = store_path_for(scheme, repo)
    if not base then
        klua.error("unsupported target: " .. scheme .. ":" .. repo)
        return 1
    end
    local store_dir = normalize_dir(base) .. "/" .. version
    if scheme == "url" then
        if version ~= "direct" then
            klua.error("url: packages have a single version; use @direct")
            return 1
        end
        store_dir = base
    end
    if not klua.is_dir(store_dir) then
        klua.error("version '" .. version .. "' is not installed for " .. scheme .. ":" .. repo)
        return 1
    end

    local ok, err = clear_package_links(base)
    if not ok then
        klua.error(tostring(err))
        return 1
    end

    local saved = klua.install_opts
    klua.install_opts = { force = true, link = true, _dependency_seen = {} }
    local code = 0
    local snapshot = klua.read_file(store_dir .. "/.klua-links")
    if snapshot and snapshot ~= "" then
        for line in string.gmatch(snapshot, "[^\r\n]+") do
            local name, relative = string.match(line, "^([^=]+)=(.+)$")
            if not name then
                -- Legacy v0.9.0 snapshots stored only the relative target.
                name, relative = basename(line), line
            end
            local target = store_dir .. "/" .. relative
            if not klua.file_exists(target) then
                klua.warn("saved link target is missing: " .. target)
            elseif not safe_link(target, klua.paths.bin .. "/" .. name, name) then
                code = 1
            end
        end
    else
        code = link_binaries(store_dir, nil, basename(repo))
    end
    klua.install_opts = saved
    if code ~= 0 then
        return code
    end
    klua.info("switched " .. scheme .. ":" .. repo .. " -> " .. version)
    return 0
end

-- Return release metadata for `versions`, `install --select` and friends.
-- Falls back to locally installed versions when the release API is offline.
local function version_info(target, allow_remote)
    local scheme, rest, resolved, err = resolve_target(target)
    if not scheme then
        return nil, err
    end
    local repo = split_at_tag(rest)
    local user, name = string.match(repo, "^([^/@]+)/([^/@]+)")
    local info = {
        scheme = scheme,
        rest = rest,
        repo = repo,
        user = user,
        name = name,
        target = resolved,
        installed = installed_version_set(scheme, rest),
        active = active_version(scheme, rest),
        remote = false,
    }
    if (scheme == "gh" or scheme == "gl") and user and allow_remote ~= false then
        local versions, version_err = scheme == "gh"
            and github_release_versions(user, name)
            or gitlab_release_versions(user, name)
        if versions then
            info.versions = versions
            info.remote = true
        else
            klua.warn("could not list releases (" .. tostring(version_err)
                .. "); showing installed versions only")
        end
    end
    if not info.versions then
        local list = {}
        for version in pairs(info.installed) do
            list[#list + 1] = version
        end
        table.sort(list, natural_version_less)
        info.versions = list
    end
    return info
end

local function format_version_line(version, info, pinned)
    local marks = {}
    if info.installed[version] then
        marks[#marks + 1] = "installed"
    end
    if info.active == version then
        marks[#marks + 1] = "active"
    end
    if pinned == version then
        marks[#marks + 1] = "pinned"
    end
    local suffix = #marks > 0 and ("  [" .. table.concat(marks, ", ") .. "]") or ""
    return version .. suffix
end

local function select_version_interactively(info)
    if type(klua.prompt) ~= "function" then
        return nil, "interactive selection is unavailable; install with an explicit @VERSION"
    end
    local _, pinned = split_at_tag(info.target)
    klua.info("available versions for " .. info.target .. ":")
    for index, version in ipairs(info.versions) do
        klua.info(string.format("  %2d) %s", index,
            format_version_line(version, info, pinned)))
    end
    local answer = klua.prompt("select a version number [1-" .. #info.versions .. "]: ")
    if not answer or answer == "" then
        return nil, "no version selected"
    end
    local index = tonumber(answer)
    if not index or index ~= math.floor(index) or index < 1 or index > #info.versions then
        return nil, "invalid selection: '" .. answer .. "'"
    end
    return info.versions[index]
end

-- A version-specific removal must not leave a --locked pin pointing at a
-- version that no longer exists, but the package declaration itself stays.
local function prune_lock_version(target, version)
    if not klua.file_exists(klua.paths.lock) then
        return true
    end
    if not load_lockfile() then
        return false
    end
    local canonical = canonical_lock_target(target)
    local entry = klua.lockfile.entries[canonical]
    if not entry or entry.version ~= version then
        return true
    end
    klua.lockfile.entries[canonical] = nil
    if dry_run() then
        dry_run_notice("would remove stale lock entry for " .. canonical)
        return true
    end
    if write_lockfile() ~= 0 then
        return false
    end
    klua.info("lockfile pruned: removed stale pin for " .. canonical)
    return true
end

local function remove_links_for_version(base, version)
    local store_dir = normalize_dir(base) .. "/" .. version
    local prefix = normalize_dir(store_dir)
    local removed = {}
    for _, name in ipairs(linked_binaries(base)) do
        local target = klua.readlink(klua.paths.bin .. "/" .. name)
        if target then
            local full = normalize_dir(target)
            if full == prefix or string.sub(full, 1, #prefix + 1) == prefix .. "/" then
                local ok, err = klua.remove(klua.paths.bin .. "/" .. name)
                if not ok then
                    return nil, err
                end
                removed[#removed + 1] = name
            end
        end
    end
    return removed
end

-- ---------------------------------------------------------------------------
-- Command handlers
-- ---------------------------------------------------------------------------

function klua.commands.install(args)
    local flags = klua.cli_flags or {}
    if flags.locked and not require_lockfile() then
        return 1
    end
    local force = false
    local as_name = nil
    local select_version = false
    local targets = {}
    local index = 1
    while index <= #args do
        local arg = args[index]
        if arg == "--force" then
            force = true
        elseif arg == "--as" then
            index = index + 1
            as_name = args[index]
            if not as_name then
                klua.error("--as requires a command name")
                return 1
            end
        elseif arg == "--select" then
            select_version = true
        else
            targets[#targets + 1] = arg
        end
        index = index + 1
    end
    if #targets == 0 then
        klua.error("usage: klua install [--force] [--as NAME] [--select] [--dry-run] <target> [<target>...]")
        return 1
    end
    if select_version then
        if #targets ~= 1 then
            klua.error("--select requires exactly one target")
            return 1
        end
        local info, info_err = version_info(targets[1], true)
        if not info then
            klua.error(info_err)
            return 1
        end
        local chosen, select_err = select_version_interactively(info)
        if not chosen then
            klua.error(select_err)
            return 1
        end
        local base_target = split_at_tag(targets[1])
        targets[1] = base_target .. "@" .. chosen
    end
    if dry_run() then
        dry_run_notice("install preview for " .. #targets
            .. " target(s); no files will be changed")
    end
    if as_name then
        if as_name == "" or as_name == "." or as_name == ".."
            or string.find(as_name, "/") or string.find(as_name, "%c") then
            klua.error("invalid --as name: '" .. as_name .. "'")
            return 1
        end
        if #targets > 1 then
            klua.error("--as can only be used with a single target")
            return 1
        end
    end

    snapshot_state("install: " .. table.concat(targets, " "))
    local saved = klua.install_opts
    klua.install_opts = { force = force, link = true, as = as_name, _dependency_seen = {} }
    local status = 0
    for _, target in ipairs(targets) do
        local code = install_one(apply_pin(target))
        if code ~= 0 then
            status = code
        end
    end
    local system_status = flush_system_packages()
    if system_status ~= 0 and status == 0 then
        status = system_status
    end
    if status == 0 then
        local lock_status = save_lockfile()
        if lock_status ~= 0 then
            status = lock_status
        end
    end
    klua.install_opts = saved
    if dry_run() then
        dry_run_notice("preview complete; store, links and lockfile were not changed")
    end
    return status
end

function klua.commands.add(args)
    if #args == 0 then
        klua.error("usage: klua add <target> [<target>...]")
        return 1
    end
    local includes, packages, pins = load_packages_file()
    for _, target in ipairs(args) do
        if check_target(target) then
            packages[#packages + 1] = target
        end
    end
    packages = dedupe(packages)
    snapshot_state("add: " .. table.concat(args, " "))
    if not save_packages_file(includes, packages, pins) then
        return 1
    end
    klua.info("packages.yaml updated (" .. #packages .. " target(s))")
    return 0
end

-- Resolve a scheme target to its store directory (provider + package path,
-- no version). Mirrors the layouts used by the install providers.
store_path_for = function(scheme, rest)
    if scheme == "gh" or scheme == "gl" then
        local repo = string.match(rest, "^([^@]+)") or rest
        local user, name = string.match(repo, "^([^/]+)/([^/]+)$")
        if not user then
            return nil
        end
        return klua.paths.store .. "/" .. scheme .. "/" .. user .. "/" .. name
    elseif scheme == "url" then
        return url_store_dir(rest)
    end
    return nil
end

-- Drop removed targets (and their resolved/untagged forms) from packages.yaml.
local function prune_packages(removed)
    local includes, packages, pins = load_packages_file()
    local kept = {}
    for _, existing in ipairs(packages) do
        if not removed[existing] then
            kept[#kept + 1] = existing
        end
    end
    local pin_changed = false
    for key in pairs(pins) do
        if removed[key] then
            pins[key] = nil
            pin_changed = true
        end
    end
    if #kept ~= #packages or pin_changed then
        return save_packages_file(includes, kept, pins)
    end
    return true
end

-- Locate the manifest that should supply pre_remove/post_remove hooks. The
-- store tree is still present at this point, so it can be read before any
-- links or payloads are deleted.
local function removal_hook_context(base, requested_version)
    local dir
    if requested_version then
        dir = normalize_dir(base) .. "/" .. requested_version
    else
        local versions = sorted_versions(klua.list_dir(base))
        dir = #versions > 0 and versions[#versions].path or base
    end
    if not klua.is_dir(dir) then
        return nil
    end
    return dir, load_saved_manifest(dir), basename(normalize_dir(dir))
end

function klua.commands.remove(args)
    if #args == 0 then
        klua.error("usage: klua remove <target>[@VERSION] [<target>...]")
        return 1
    end
    snapshot_state("remove: " .. table.concat(args, " "))

    local removed = {}
    local status = 0
    for _, arg in ipairs(args) do
        local scheme, rest = string.match(arg, "^([%w][%w+_-]*):(.+)$")
        local resolved = arg
        if not scheme then
            local name = split_at_tag(arg)
            local alias_target, err, candidates = resolve_versioned_alias(arg)
            if not alias_target then
                local match = closest_match(name or arg, candidates or {})
                if match then
                    klua.warn("did you mean '" .. match .. "'?")
                end
                klua.error(err)
                status = 1
            else
                resolved = alias_target
                scheme, rest = string.match(resolved, "^([%w][%w+_-]*):(.+)$")
            end
        end

        if scheme and SYSTEM_SCHEMES[scheme] then
            local code = uninstall_system_packages(rest)
            if code ~= 0 then
                status = 1
            else
                local names = parse_system_packages(rest) or {}
                for _, pkg in ipairs(names) do
                    removed["sys:" .. pkg] = true
                    removed[scheme .. ":" .. pkg] = true
                    removed[resolved] = true
                end
            end
        elseif scheme then
            local base = store_path_for(scheme, rest)
            local repo, requested_version = split_at_tag(rest)
            local hook_dir, hook_manifest, hook_version = removal_hook_context(base, requested_version)
            if hook_manifest then
                if run_lifecycle(hook_manifest, "pre_remove", hook_dir, hook_version,
                        scheme .. ":" .. repo) ~= 0 then
                    status = 1
                    goto continue
                end
            end
            if not base or not klua.file_exists(base) then
                klua.error("package not installed: " .. arg)
                status = 1
            elseif requested_version then
                if scheme == "url" then
                    klua.error("url: packages have a single version; use 'klua remove "
                        .. repo .. "'")
                    status = 1
                else
                    local version_dir = normalize_dir(base) .. "/" .. requested_version
                    if not klua.is_dir(version_dir) then
                        klua.error("version '" .. requested_version .. "' is not installed for "
                            .. scheme .. ":" .. repo)
                        status = 1
                    else
                        local links, link_err = remove_links_for_version(base, requested_version)
                        if not links then
                            klua.error(tostring(link_err))
                            status = 1
                        else
                            local ok, err = klua.remove(version_dir)
                            if not ok then
                                klua.error(tostring(err))
                                status = 1
                            else
                                local suffix = #links > 0
                                    and (" (" .. table.concat(links, ", ") .. ")") or ""
                                klua.info("removed " .. scheme .. ":" .. repo .. "@"
                                    .. requested_version .. suffix)
                                if not prune_lock_version(scheme .. ":" .. repo,
                                        requested_version) then
                                    status = 1
                                end
                                local remaining = sorted_versions(klua.list_dir(base))
                                if #remaining > 0 then
                                    local fallback = remaining[#remaining].name
                                    if relink_version(scheme, repo, fallback) == 0 then
                                        klua.info("fallback to " .. fallback)
                                    else
                                        status = 1
                                    end
                                else
                                    klua.info("no versions remain for " .. scheme .. ":" .. repo)
                                    removed[arg] = true
                                    removed[resolved] = true
                                    removed[scheme .. ":" .. repo] = true
                                end
                                if hook_manifest and run_lifecycle(hook_manifest,
                                        "post_remove", hook_dir, hook_version,
                                        scheme .. ":" .. repo) ~= 0 then
                                    status = 1
                                end
                            end
                        end
                    end
                end
            else
                local links = {}
                for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
                    if not entry.is_dir then
                        local target = klua.readlink(entry.path)
                        if target and (target == base
                                or string.sub(target, 1, #base + 1) == base .. "/") then
                            local ok, err = klua.remove(entry.path)
                            if not ok then
                                klua.error(tostring(err))
                                status = 1
                            else
                                links[#links + 1] = entry.name
                            end
                        end
                    end
                end

                local ok, err = klua.remove(base)
                if not ok then
                    klua.error(tostring(err))
                    status = 1
                else
                    local suffix = #links > 0 and (" (" .. table.concat(links, ", ") .. ")") or ""
                    klua.info("removed " .. scheme .. ":" .. rest .. suffix)
                    removed[arg] = true
                    removed[resolved] = true
                    local untagged = string.match(rest, "^([^@]+)")
                    if untagged then
                        removed[scheme .. ":" .. untagged] = true
                    end
                    if hook_manifest and run_lifecycle(hook_manifest, "post_remove",
                            hook_dir, hook_version, scheme .. ":" .. repo) ~= 0 then
                        status = 1
                    end
                end
            end
        end
        ::continue::
    end

    if next(removed) and not prune_packages(removed) then
        return 1
    end
    if next(removed) and not prune_lockfile(removed) then
        return 1
    end
    return status
end

-- ---------------------------------------------------------------------------
-- Shared helpers for run / info / cleanup / doctor
-- ---------------------------------------------------------------------------

-- Symlinks in ~/.local/bin that point into a package's store path.
linked_binaries = function(store_base)
    local base = normalize_dir(store_base)
    local links = {}
    for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
        if not entry.is_dir then
            local target = klua.readlink(entry.path)
            if target and (target == base or string.sub(target, 1, #base + 1) == base .. "/") then
                links[#links + 1] = entry.name
            end
        end
    end
    return links
end

-- Full store directory of the newest installed version (nil when missing).
-- For `url:` packages the store path already ends in `/direct`.
package_dir_for = function(scheme, rest)
    local base = store_path_for(scheme, rest)
    if not base then
        return nil
    end
    if scheme == "url" then
        return klua.is_dir(base) and base or nil
    end
    local versions = sorted_versions(klua.list_dir(base))
    if #versions == 0 then
        return nil
    end
    return versions[#versions].path
end

-- Resolve an alias or a scheme target into (scheme, rest, resolved_target).
resolve_target = function(arg)
    local scheme, rest = string.match(arg, "^([%w][%w+_-]*):(.+)$")
    if scheme then
        return scheme, rest, arg
    end
    local name = split_at_tag(arg)
    local resolved, err, candidates = resolve_versioned_alias(arg)
    if not resolved then
        local suggestion = closest_match(name or arg, candidates or {})
        if suggestion then
            klua.warn("did you mean '" .. suggestion .. "'?")
        end
        return nil, nil, nil, err
    end
    scheme, rest = string.match(resolved, "^([%w][%w+_-]*):(.+)$")
    return scheme, rest, resolved
end

-- Execute a store binary with the store's libraries isolated to this process
-- (never linked into system paths).
local function execute_from_store(binary, store_dir, extra_args)
    local dirs, seen = {}, {}
    local function add_dir(dir)
        if dir and dir ~= "" and not seen[dir] and klua.is_dir(dir) then
            seen[dir] = true
            dirs[#dirs + 1] = dir
        end
    end

    add_dir(dirname(binary))
    add_dir(store_dir .. "/bin")
    add_dir(store_dir .. "/sbin")

    -- Collect lib/lib64/lib32 directories up to two levels deep.
    local lib_dirs, seen_lib = {}, {}
    local function add_lib(dir)
        if klua.is_dir(dir) and not seen_lib[dir] then
            seen_lib[dir] = true
            lib_dirs[#lib_dirs + 1] = dir
        end
    end
    add_lib(store_dir)
    add_lib(store_dir .. "/lib")
    add_lib(store_dir .. "/lib64")
    add_lib(store_dir .. "/lib32")
    local function scan_libs(root, depth)
        if depth > 2 then
            return
        end
        for _, entry in ipairs(klua.list_dir(root)) do
            if entry.is_dir then
                local name = entry.name
                if name == "lib" or name == "lib64" or name == "lib32" then
                    add_lib(entry.path)
                end
                if name ~= "lib" and name ~= "lib64" and name ~= "lib32" then
                    scan_libs(entry.path, depth + 1)
                end
            end
        end
    end
    scan_libs(store_dir, 0)

    local lib_path = table.concat(lib_dirs, ":")
    local existing_lib = klua.env("LD_LIBRARY_PATH")
    if existing_lib and existing_lib ~= "" then
        lib_path = lib_path .. ":" .. existing_lib
    end

    local path_entries = { dirname(binary), store_dir .. "/bin", store_dir .. "/sbin" }
    local path_value = table.concat(path_entries, ":")
    local existing_path = klua.env("PATH")
    if existing_path and existing_path ~= "" then
        path_value = path_value .. ":" .. existing_path
    end

    local env_parts = {}
    if klua.platform().os == "macos" then
        local existing_dyld = klua.env("DYLD_LIBRARY_PATH")
        if existing_dyld and existing_dyld ~= "" then
            lib_path = lib_path .. ":" .. existing_dyld
        end
        env_parts[#env_parts + 1] = "DYLD_LIBRARY_PATH=" .. shq(lib_path)
    else
        env_parts[#env_parts + 1] = "LD_LIBRARY_PATH=" .. shq(lib_path)
    end
    env_parts[#env_parts + 1] = "PATH=" .. shq(path_value)

    local parts = { "env" }
    for _, assignment in ipairs(env_parts) do
        parts[#parts + 1] = assignment
    end
    parts[#parts + 1] = shq(binary)
    for _, arg in ipairs(extra_args or {}) do
        parts[#parts + 1] = shq(arg)
    end
    return klua.exec(table.concat(parts, " "))
end

-- ---------------------------------------------------------------------------
-- klua run <target> [args...]
-- ---------------------------------------------------------------------------

function klua.commands.run(args)
    if #args == 0 then
        klua.error("usage: klua run [--upgrade|--latest] <target> [--] [args...]")
        return 1
    end

    -- `run` is a CLI11 prefix command: everything after it arrives here
    -- verbatim. Consume only klua flags that appear *before* the target so
    -- flags after the target keep flowing through to the executed binary.
    local flags = klua.cli_flags or {}
    local refresh = flags.latest == true or flags.upgrade == true
    local index = 1
    while index <= #args do
        local token = args[index]
        if token == "--upgrade" then
            refresh, flags.upgrade = true, true
        elseif token == "--latest" then
            refresh, flags.latest = true, true
        elseif token == "--yes" or token == "-y" then
            flags.yes = true
        elseif token == "--no-cache" then
            flags.no_cache = true
        elseif token == "--skip-checksum" then
            flags.skip_checksum = true
        elseif token == "--" then
            index = index + 1
            break
        else
            break
        end
        index = index + 1
    end

    local target = args[index]
    if not target then
        klua.error("usage: klua run [--upgrade|--latest] <target> [--] [args...]")
        return 1
    end
    local extra = {}
    for position = index + 1, #args do
        extra[#extra + 1] = args[position]
    end

    -- --upgrade / --latest intentionally ignore a pinned @tag so the newest
    -- release is staged before the binary is executed.
    if refresh then
        local pinned_scheme, pinned_rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
        if pinned_scheme then
            local untagged = string.match(pinned_rest, "^([^@]+)")
            if untagged and untagged ~= pinned_rest then
                target = pinned_scheme .. ":" .. untagged
            end
        end
    end

    local scheme, rest, resolved, err = resolve_target(target)
    if not scheme then
        klua.error(err)
        return 1
    end

    local dir = package_dir_for(scheme, rest)
    if refresh then
        klua.info("run: checking latest release for '" .. target .. "'")
        dir = nil
    end
    if not dir then
        klua.info("installing '" .. target .. "' for this run (store only, no links)")
        local saved = klua.install_opts
        klua.install_opts = { force = false, link = false, _dependency_seen = {} }
        local code = install_one(resolved)
        if code == 0 then
            code = flush_system_packages()
        end
        klua.install_opts = saved
        if code ~= 0 then
            return code
        end
        dir = package_dir_for(scheme, rest)
    end
    if not dir then
        klua.error("could not locate installed package for '" .. target .. "'")
        return 1
    end

    local candidates = {}
    for _, path in ipairs(klua.find_executables(dir)) do
        local name = basename(path)
        if not is_library_name(name) then
            klua.chmod_exec(path)
            candidates[#candidates + 1] = path
        end
    end
    if #candidates == 0 then
        klua.error("no runnable binary found in " .. dir)
        return 1
    end

    local preferred = nil
    if scheme == "gh" or scheme == "gl" then
        preferred = string.match(rest, "^[^@]+/([^@/]+)")
    end
    local binary = pick_binary(candidates, preferred)
    return execute_from_store(binary, dir, extra)
end

-- ---------------------------------------------------------------------------
-- klua search <query>
-- ---------------------------------------------------------------------------

local SEARCH_SHARDS = { "_" }
for character in string.gmatch("abcdefghijklmnopqrstuvwxyz", ".") do
    SEARCH_SHARDS[#SEARCH_SHARDS + 1] = character
end

function klua.commands.search(args)
    local query = args[1]
    if not query or query == "" then
        klua.error("usage: klua search <query>")
        return 1
    end

    local registries = all_registries()
    if #registries == 0 then
        klua.error("no registries configured; add one with 'klua tap add <url>'")
        return 1
    end

    local needle = string.lower(query)
    local aliases, order = {}, {}
    local reachable = 0
    for _, base in ipairs(registries) do
        local base_reachable = false
        local urls = {}
        for _, shard in ipairs(SEARCH_SHARDS) do
            urls[#urls + 1] = strip_trailing_slash(base) .. "/v1/" .. shard .. ".yaml"
        end
        local bodies = fetch_shards_batch(urls)
        for _, shard in ipairs(SEARCH_SHARDS) do
            local url = strip_trailing_slash(base) .. "/v1/" .. shard .. ".yaml"
            local result = bodies[url] or { error = "shard fetch failed" }
            local body = result.body
            if body then
                base_reachable = true
                local doc, parse_err = klua.yaml_parse(body)
                if doc and type(doc) == "table" then
                    for alias, target in pairs(shard_entries(doc)) do
                        if type(alias) == "string" and type(target) == "string"
                            and aliases[alias] == nil then
                            aliases[alias] = target
                            order[#order + 1] = alias
                        end
                    end
                elseif parse_err then
                    klua.warn("registry " .. base .. " returned invalid YAML: " .. parse_err)
                end
            end
        end
        if base_reachable then
            reachable = reachable + 1
        end
    end

    if reachable == 0 then
        klua.error("could not fetch any registry shards; check your network or taps")
        return 1
    end

    table.sort(order)
    local matches = 0
    for _, alias in ipairs(order) do
        local target = aliases[alias]
        if string.find(string.lower(alias), needle, 1, true)
            or string.find(string.lower(target), needle, 1, true) then
            matches = matches + 1
            local padding = string.rep(" ", math.max(1, 20 - #alias))
            klua.info(alias .. padding .. target)
        end
    end
    if matches == 0 then
        klua.info("no packages matched '" .. query .. "'")
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- klua info <target>
-- ---------------------------------------------------------------------------

function klua.commands.info(args)
    local target = args[1]
    if not target or target == "" then
        klua.error("usage: klua info <target>")
        return 1
    end

    local scheme, rest, resolved, err = resolve_target(target)
    if not scheme then
        klua.error(err)
        return 1
    end

    klua.info("package:  " .. (resolved ~= target and target or resolved))
    if resolved ~= target then
        klua.info("target:   " .. resolved)
    end
    klua.info("provider: " .. scheme)

    local base = store_path_for(scheme, rest)
    if not base then
        klua.error("unsupported target: " .. resolved)
        return 1
    end

    local versions = {}
    if scheme == "url" then
        if klua.is_dir(base) then
            versions[1] = "direct"
        end
    else
        for _, entry in ipairs(sorted_versions(klua.list_dir(base))) do
            versions[#versions + 1] = entry.name
        end
    end
    klua.info("installed: " .. (#versions > 0 and table.concat(versions, ", ") or "no"))
    klua.info("store:    " .. base .. (scheme == "url" and "" or "/<version>"))

    local links = linked_binaries(base)
    klua.info("linked:   " .. (#links > 0 and table.concat(links, ", ") or "none"))

    if scheme == "gh" or scheme == "gl" then
        local user, name = string.match(rest, "^([^/@]+)/([^@/]+)")
        local tag = string.match(rest, "@(.+)$")
        if user then
            local api
            if scheme == "gh" then
                api = klua.github_api .. "/repos/" .. user .. "/" .. name
                    .. "/releases/" .. (tag and ("tags/" .. tag) or "latest")
            else
                api = klua.gitlab_api .. "/projects/" .. user .. "%2F" .. name .. "/"
                    .. (tag and ("releases/" .. tag) or "releases/permalink/latest")
            end
            local body, status, request_err = klua.http_get(api)
            if request_err then
                klua.warn("could not query release metadata: " .. request_err)
            elseif status == 200 then
                local doc = klua.json_parse(body)
                if type(doc) == "table" then
                    klua.info("release:  " .. tostring(doc.tag_name or doc.name or "unknown"))
                    local assets = 0
                    if scheme == "gh" and type(doc.assets) == "table" then
                        assets = #doc.assets
                    elseif scheme == "gl" and type(doc.assets) == "table"
                        and type(doc.assets.links) == "table" then
                        assets = #doc.assets.links
                    end
                    klua.info("assets:   " .. assets)
                end
            elseif status == 404 then
                klua.info("release:  none")
            else
                klua.warn("release query returned HTTP " .. tostring(status))
            end
        end
    elseif scheme == "url" then
        klua.info("url:      " .. rest)
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- klua versions <target>
-- ---------------------------------------------------------------------------

function klua.commands.versions(args)
    local target = args[1]
    if not target or target == "" then
        klua.error("usage: klua versions <target>")
        return 1
    end
    local info, err = version_info(target, true)
    if not info then
        klua.error(err)
        return 1
    end
    local _, pinned = split_at_tag(target)
    klua.info("versions for " .. info.target .. ":")
    for _, version in ipairs(info.versions) do
        klua.info("  " .. format_version_line(version, info, pinned))
    end
    if #info.versions == 0 then
        klua.info("  (no versions found)")
    end
    if not info.remote then
        klua.info("(release API unavailable; listing installed versions)")
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- klua use <target>@<version> -- offline relink to an installed version
-- ---------------------------------------------------------------------------

function klua.commands.use(args)
    local target = args[1]
    if not target or target == "" then
        klua.error("usage: klua use <target>@<version>")
        return 1
    end
    local scheme, rest, resolved, err = resolve_target(target)
    if not scheme then
        klua.error(err)
        return 1
    end
    local repo, version = split_at_tag(rest)
    if not version or version == "" then
        klua.error("usage: klua use <target>@<version> (for example gh:user/repo@v1.2.3)")
        return 1
    end
    snapshot_state("use: " .. target)
    return relink_version(scheme, repo, version)
end

-- ---------------------------------------------------------------------------
-- klua cleanup
-- ---------------------------------------------------------------------------

-- A non-latest version is still in use when any ~/.local/bin symlink points
-- into its store directory. `use` deliberately creates that situation, so
-- cleanup must not treat "oldest" as "disposable".
local function version_has_active_link(path)
    local prefix = normalize_dir(path)
    for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
        if not entry.is_dir and klua.file_exists(entry.path) then
            local target = klua.readlink(entry.path)
            if target then
                local full = normalize_dir(target)
                if full == prefix or string.sub(full, 1, #prefix + 1) == prefix .. "/" then
                    return true
                end
            end
        end
    end
    return false
end

local function pinned_version_paths()
    local paths = {}
    if not klua.file_exists(klua.paths.lock) then
        return paths
    end
    if not load_lockfile() then
        return paths
    end
    for key, entry in pairs(klua.lockfile.entries) do
        if type(entry) == "table" and type(entry.version) == "string"
            and entry.version ~= "" then
            local scheme, user, repo = string.match(key,
                "^([%w][%w+_-]*):([^/@]+)/([^/@]+)")
            if scheme and user and repo then
                paths[normalize_dir(klua.paths.store .. "/" .. scheme .. "/"
                    .. user .. "/" .. repo .. "/" .. entry.version)] = true
            end
        end
    end
    return paths
end

function klua.commands.cleanup(args)
    snapshot_state("cleanup")
    local removed_versions, kept_versions = 0, 0
    local broken_links, library_links, cache_removed = 0, 0, 0
    local status = 0
    local pinned = pinned_version_paths()

    for _, provider in ipairs(klua.list_dir(klua.paths.store)) do
        if provider.is_dir then
            for _, user in ipairs(klua.list_dir(provider.path)) do
                if user.is_dir then
                    for _, repo in ipairs(klua.list_dir(user.path)) do
                        if repo.is_dir then
                            local versions = sorted_versions(klua.list_dir(repo.path))
                            for index = 1, #versions - 1 do
                                local version_path = normalize_dir(versions[index].path)
                                if pinned[version_path] or version_has_active_link(version_path) then
                                    kept_versions = kept_versions + 1
                                    klua.info("kept protected version " .. versions[index].path)
                                else
                                    local ok, err = klua.remove(versions[index].path)
                                    if ok then
                                        removed_versions = removed_versions + 1
                                        klua.info("removed old version " .. versions[index].path)
                                    else
                                        klua.error("could not remove " .. versions[index].path
                                            .. ": " .. tostring(err))
                                        status = 1
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
        if not entry.is_dir then
            local target = klua.readlink(entry.path)
            if target then
                if is_library_name(entry.name) then
                    local ok = klua.remove(entry.path)
                    if ok then
                        library_links = library_links + 1
                        klua.info("removed library link " .. entry.path)
                    else
                        status = 1
                    end
                elseif is_under_store(target) and not klua.file_exists(target) then
                    local ok = klua.remove(entry.path)
                    if ok then
                        broken_links = broken_links + 1
                        klua.info("removed broken link " .. entry.path)
                    else
                        status = 1
                    end
                end
            end
        end
    end

    for _, subdir in ipairs({ "downloads", "build" }) do
        local path = klua.paths.cache .. "/" .. subdir
        if klua.is_dir(path) then
            local ok = klua.remove(path)
            if ok then
                cache_removed = cache_removed + 1
            else
                status = 1
            end
        end
    end

    klua.info("cleanup: " .. removed_versions .. " old version(s), "
        .. kept_versions .. " protected version(s) kept, "
        .. broken_links .. " broken link(s), " .. library_links
        .. " library link(s), " .. cache_removed .. " cache dir(s) removed")
    return status
end

-- ---------------------------------------------------------------------------
-- klua doctor
-- ---------------------------------------------------------------------------

local function dir_writable(dir)
    local probe = dir .. "/.klua-doctor-probe"
    if not klua.write_file(probe, "ok") then
        return false
    end
    klua.remove(probe)
    return true
end

function klua.commands.doctor(args)
    local problems, warnings = 0, 0
    local function good(message)
        klua.info("[ok]   " .. message)
    end
    local function warning(message)
        warnings = warnings + 1
        klua.info("[warn] " .. message)
    end
    local function bad(message)
        problems = problems + 1
        klua.info("[fail] " .. message)
    end

    local platform = klua.platform()
    good("klua " .. klua.version .. " (" .. platform.os .. "/" .. platform.arch .. ")")

    local dirs = {
        { name = "config", path = klua.paths.config },
        { name = "store",  path = klua.paths.store },
        { name = "bin",    path = klua.paths.bin },
        { name = "cache",  path = klua.paths.cache },
    }
    for _, dir in ipairs(dirs) do
        if not klua.mkdir(dir.path) then
            bad(dir.name .. " directory could not be created: " .. dir.path)
        elseif not dir_writable(dir.path) then
            bad(dir.name .. " directory is not writable: " .. dir.path)
        else
            good(dir.name .. ": " .. dir.path)
        end
    end

    if klua.file_exists(klua.paths.init) then
        good("init.lua: " .. klua.paths.init)
    else
        warning("init.lua not materialized; using built-in defaults (run 'klua repair')")
    end

    local own_bin = normalize_dir(klua.paths.bin)
    local in_path = false
    for _, dir in ipairs(path_dirs()) do
        if dir == own_bin then
            in_path = true
            break
        end
    end
    if in_path then
        good("PATH includes " .. klua.paths.bin)
    else
        warning("PATH does not include " .. klua.paths.bin
            .. "; linked commands will not be discoverable")
    end

    local registries = all_registries()
    if #registries == 0 then
        warning("no registries configured; alias installs and search will fail")
    else
        for _, base in ipairs(registries) do
            local url = strip_trailing_slash(base) .. "/v1/_.yaml"
            local _, status, err = klua.http_get(url)
            if err then
                warning("registry unreachable: " .. base .. " (" .. err .. ")")
            elseif status == 200 then
                good("registry: " .. base)
            else
                warning("registry " .. base .. " returned HTTP " .. tostring(status))
            end
        end
    end

    local total, broken, libraries = 0, 0, 0
    local links = {}
    for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
        if not entry.is_dir then
            local target = klua.readlink(entry.path)
            if target then
                total = total + 1
                links[#links + 1] = { name = entry.name, target = target }
                if is_library_name(entry.name) then
                    libraries = libraries + 1
                elseif is_under_store(target) and not klua.file_exists(target) then
                    broken = broken + 1
                    warning("broken symlink: " .. entry.path .. " -> " .. target)
                end
            end
        end
    end
    if broken == 0 then
        good("symlinks: " .. total .. " managed link(s), none broken")
    end
    if libraries > 0 then
        warning(libraries .. " shared library link(s) in " .. klua.paths.bin
            .. "; libraries belong in the store (run 'klua cleanup')")
    end

    local shadowed = 0
    for _, link in ipairs(links) do
        local system_path = find_on_path(link.name)
        if system_path then
            shadowed = shadowed + 1
            if CORE_COMMANDS[link.name] then
                warning("'" .. link.name .. "' shadows protected command at " .. system_path)
            else
                warning("'" .. link.name .. "' shadows " .. system_path)
            end
        end
    end
    if shadowed == 0 then
        good("no system commands are shadowed")
    end

    local packages = installed_packages()
    good("store: " .. #packages .. " installed version(s)")

    if problems > 0 then
        klua.info("doctor: " .. problems .. " error(s), " .. warnings .. " warning(s)")
        return 1
    elseif warnings > 0 then
        klua.info("doctor: no errors, " .. warnings .. " warning(s)")
    else
        klua.info("doctor: no problems found")
    end
    return 0
end

-- Read a sync source (local path or URL); returns content, error, resolved
-- location. Relative sources resolve against base_dir, which may itself be
-- a URL (relative includes of a remote source stay remote).
local function read_source(source, base_dir)
    local location = source
    if not string.match(source, "^https?://")
        and not string.match(source, "^/") and base_dir then
        location = base_dir .. "/" .. source
    end

    if string.match(location, "^https?://") then
        local body, status, err = klua.http_get(location)
        if err then
            return nil, "fetch failed: " .. err
        end
        if status ~= 200 then
            return nil, "HTTP " .. tostring(status) .. " for " .. location
        end
        return body, nil, location
    end

    local content = klua.read_file(location)
    if not content then
        return nil, "could not read " .. location
    end
    return content, nil, location
end

-- Recursively collect packages from a source and its includes, guarding
-- against cycles. Entries are appended to `out` (deduplicated by caller).
local function collect_packages(source, base_dir, visited, out)
    local content, err, resolved = read_source(source, base_dir)
    if not content then
        klua.error("sync: " .. tostring(err))
        return false
    end
    local key = resolved or source
    if visited[key] then
        return true
    end
    visited[key] = true

    local doc, parse_err = klua.yaml_parse(content)
    if parse_err then
        klua.error("sync: invalid YAML in " .. key .. ": " .. parse_err)
        return false
    end

    local next_base = dirname(key)
    if type(doc) == "table" and type(doc.includes) == "table" then
        for _, include in ipairs(doc.includes) do
            if type(include) == "string" then
                if not collect_packages(include, next_base, visited, out) then
                    return false
                end
            end
        end
    end

    local list = {}
    if type(doc) == "table" and type(doc.packages) == "table" then
        list = doc.packages
    elseif type(doc) == "table" and doc[1] ~= nil then
        list = doc -- a bare YAML list is also accepted
    end
    for _, entry in ipairs(list) do
        local target = type(entry) == "string" and entry
            or (type(entry) == "table" and type(entry.target) == "string" and entry.target)
            or nil
        if target and check_target(target) then
            out[#out + 1] = target
        end
    end
    return true
end

function klua.commands.sync(args)
    local flags = klua.cli_flags or {}
    if flags.locked and not require_lockfile() then
        return 1
    end
    local source = args[1] or klua.paths.packages
    if not args[1] and not klua.file_exists(source) then
        klua.error("no packages.yaml found; add targets with 'klua add <target>' first")
        return 1
    end

    local collected = {}
    if not collect_packages(source, nil, {}, collected) then
        return 1
    end
    local packages = dedupe(collected)
    if #packages == 0 then
        klua.info("nothing to sync")
        return 0
    end

    snapshot_state("sync: " .. source)
    local saved = klua.install_opts
    klua.install_opts = { force = flags.force == true, link = true, _dependency_seen = {} }
    if dry_run() then
        dry_run_notice("would sync " .. #packages .. " package(s)")
    else
        klua.info("syncing " .. #packages .. " package(s)")
        prefetch_downloads(packages)
    end
    local failed = 0
    for _, target in ipairs(packages) do
        if install_one(apply_pin(target)) ~= 0 then
            failed = failed + 1
        end
    end
    if flush_system_packages() ~= 0 then
        failed = failed + 1
    end
    if failed == 0 and save_lockfile() ~= 0 then
        failed = failed + 1
    end
    klua.install_opts = saved
    if failed > 0 then
        klua.error("sync finished with " .. failed .. " failure(s)")
        return 1
    end
    if dry_run() then
        dry_run_notice("sync preview complete: " .. #packages .. " package(s); no changes made")
    else
        klua.info("sync complete: " .. #packages .. " package(s)")
    end
    return 0
end

function klua.commands.upgrade(args)
    local flags = klua.cli_flags or {}
    if flags.locked then
        klua.error("--locked cannot be combined with 'upgrade'; use 'klua sync --locked'")
        return 1
    end
    local targets = {}
    if #args > 0 then
        for _, target in ipairs(args) do
            if not check_target(target) then
                goto continue_upgrade
            end
            local resolved = target
            if not string.find(target, ":", 1, true) then
                local alias, err = resolve_alias(target)
                if not alias then
                    klua.error(err)
                    return 1
                end
                resolved = alias
            end
            if pin_for_target(resolved) then
                klua.info("skipping pinned " .. resolved)
            else
                targets[#targets + 1] = resolved
            end
            ::continue_upgrade::
        end
    else
        local seen = {}
        for _, package in ipairs(installed_packages()) do
            if (package.provider == "gh" or package.provider == "gl")
                and not seen[package.target] then
                seen[package.target] = true
                if pin_for_target(package.target) then
                    klua.info("skipping pinned " .. package.target)
                else
                    targets[#targets + 1] = package.target
                end
            end
        end
        if #targets == 0 then
            klua.info("nothing to upgrade")
            return 0
        end
    end

    snapshot_state("upgrade: " .. table.concat(targets, " "))
    local saved = klua.install_opts
    klua.install_opts = { force = false, link = true, _dependency_seen = {} }
    if not dry_run() then
        prefetch_downloads(targets)
    end
    local status = 0
    for _, target in ipairs(targets) do
        local before = current_version(target)
        last_install_version = nil
        if dry_run() then
            dry_run_notice("would upgrade " .. target .. " ...")
        else
            klua.info("upgrading " .. target .. " ...")
        end
        local code = install_one(target)
        if code ~= 0 then
            status = 1
        else
            local after = current_version(target)
            local planned = last_install_version or after or before
            if dry_run() then
                dry_run_notice("would change " .. target .. ": "
                    .. tostring(before or "not installed") .. " -> "
                    .. tostring(planned or "unknown"))
            elseif before and after and before ~= after then
                klua.info("upgraded " .. target .. ": " .. before .. " -> " .. after)
            else
                klua.info(target .. " is up to date (" .. tostring(after or before or "unknown") .. ")")
            end
        end
    end
    if flush_system_packages() ~= 0 then
        status = 1
    end
    if status == 0 and save_lockfile() ~= 0 then
        status = 1
    end
    klua.install_opts = saved
    return status
end

-- ---------------------------------------------------------------------------
-- klua outdated [targets...]
-- ---------------------------------------------------------------------------

local function strip_target_tag(target)
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    if not scheme then
        return target
    end
    local untagged = string.match(rest, "^([^@]+)") or rest
    return scheme .. ":" .. untagged
end

local function latest_release_version(target)
    local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
    if scheme ~= "gh" and scheme ~= "gl" then
        return nil, "only gh: and gl: packages can be checked"
    end
    local user, name = string.match(rest, "^([^/@]+)/([^/@]+)")
    if not user then
        return nil, "expected user/repo after '" .. scheme .. ":'"
    end

    local release
    if scheme == "gh" then
        release = github_release_for(user, name, nil)
        if not release then
            return nil, "no GitHub release found for " .. user .. "/" .. name
        end
    else
        release = gitlab_release_for(user, name, nil)
        if not release then
            return nil, "no GitLab release found for " .. user .. "/" .. name
        end
    end
    local version = release.tag_name or release.name
    if not version or version == "" then
        return nil, "release metadata has no version"
    end
    return tostring(version)
end

function klua.commands.outdated(args)
    local targets, status = {}, 0
    if #args > 0 then
        for _, arg in ipairs(args) do
            if string.find(arg, ":", 1, true) then
                targets[#targets + 1] = strip_target_tag(arg)
            else
                local resolved, err, candidates = resolve_alias(arg)
                if not resolved then
                    local suggestion = closest_match(arg, candidates or {})
                    if suggestion then
                        klua.warn("did you mean '" .. suggestion .. "'?")
                    end
                    klua.error(err)
                    status = 1
                else
                    targets[#targets + 1] = strip_target_tag(resolved)
                end
            end
        end
    else
        local seen = {}
        for _, package in ipairs(installed_packages()) do
            if (package.provider == "gh" or package.provider == "gl")
                and not seen[package.target] then
                seen[package.target] = true
                targets[#targets + 1] = package.target
            end
        end
        if #targets == 0 then
            klua.info("outdated: no installed gh/gl packages to check")
            return 0
        end
    end

    local found = 0
    for _, target in ipairs(targets) do
        local installed = current_version(target)
        if not installed then
            klua.warn("outdated: " .. target .. " is not installed")
        else
            local latest, err = latest_release_version(target)
            if not latest then
                klua.warn("outdated: could not check " .. target .. ": " .. err)
                status = 1
            elseif latest ~= installed and natural_version_less(installed, latest) then
                found = found + 1
                klua.info("outdated: " .. target .. " " .. installed .. " -> " .. latest)
            end
        end
    end

    if status == 0 then
        if found > 0 then
            klua.info("outdated: " .. found .. " package(s) can be upgraded")
        else
            klua.info("outdated: all checked packages are up to date")
        end
    end
    return status
end

function klua.commands.tap(args)
    local action = args[1]
    if action == "list" then
        local taps = load_taps()
        if #taps == 0 then
            klua.info("no taps configured")
        else
            for _, url in ipairs(taps) do
                klua.info(url)
            end
        end
        return 0
    elseif action == "add" or action == "remove" then
        local url = args[2]
        if not url or url == "" then
            klua.error("usage: klua tap " .. action .. " <url>")
            return 1
        end
        if not valid_text(url) and not force_enabled() then
            guardrail_skip(url)
            return 0
        end
        url = strip_trailing_slash(url)
        snapshot_state("tap " .. action .. ": " .. url)
        local taps = load_taps()
        if action == "add" then
            taps[#taps + 1] = url
            taps = dedupe(taps)
            if not save_taps(taps) then
                return 1
            end
            klua.info("added tap " .. url)
        else
            local kept = {}
            for _, existing in ipairs(taps) do
                if existing ~= url then
                    kept[#kept + 1] = existing
                end
            end
            if not save_taps(kept) then
                return 1
            end
            klua.info("removed tap " .. url)
        end
        return 0
    end

    klua.error("usage: klua tap <add|remove|list> [url]")
    return 1
end

function klua.commands.list(args)
    local packages = installed_packages()
    if #packages == 0 then
        klua.info("no packages installed")
        return 0
    end
    for _, package in ipairs(packages) do
        if package.system then
            klua.info("sys:" .. package.repo .. " (" .. package.manager .. ")")
        else
            klua.info(package.provider .. ":" .. package.user .. "/" .. package.repo
                .. "  " .. package.version)
        end
    end
    return 0
end

-- ---------------------------------------------------------------------------
-- init-manifest: generate a starter klua.yaml in the current directory.
-- ---------------------------------------------------------------------------

local STARTER_MANIFEST = [[
# klua.yaml -- package manifest for this repository.
# klua reads this file from the repo root before falling back to heuristics.

# Optional: explicit release asset patterns (first match wins, * and ?).
# assets:
#   - "mytool-*-linux-*.tar.gz"

# Optional: binaries to link into ~/.local/bin (paths relative to the
# extracted archive / store root). Omit for auto-detection.
# bins:
#   - mytool

# Optional: config files to install (src relative to the store root; dest
# may use ~, and a trailing / means "copy into this directory").
# configs:
#   - src: config.example.toml
#     dest: ~/.config/mytool/config.toml

# Optional: build from source when no suitable release asset exists.
# Steps run in the cloned repository root.
# build:
#   steps:
#     - cargo build --release
]]

klua.commands["init-manifest"] = function(args)
    local force = args[1] == "--force"
    local path = klua.cwd() .. "/klua.yaml"
    if klua.file_exists(path) and not force then
        klua.error("klua.yaml already exists here; use --force to overwrite")
        return 1
    end
    local ok, err = klua.write_file(path, STARTER_MANIFEST)
    if not ok then
        klua.error("could not write klua.yaml: " .. tostring(err))
        return 1
    end
    klua.info("created " .. path)
    return 0
end

-- ---------------------------------------------------------------------------
-- Compact rollback history (~/.local/share/klua/history.yaml)
--
-- Snapshots store metadata, lock/config state and the exact ~/.local/bin link
-- pairs. Store payloads stay under the content-addressed store, so history
-- remains small and never duplicates downloaded archives.
-- ---------------------------------------------------------------------------

do -- history, pins and shell integration locals stay scoped
    local function load_history()
        local doc = { version = 1, snapshots = {} }
        if not klua.file_exists(klua.paths.history) then
            return doc
        end
        local body = klua.read_file(klua.paths.history) or ""
        local parsed, err = klua.yaml_parse(body)
        if err or type(parsed) ~= "table" then
            klua.warn("ignoring unreadable history file: " .. tostring(err or "expected a mapping"))
            return doc
        end
        if type(parsed.snapshots) == "table" then
            for key, entry in pairs(parsed.snapshots) do
                if type(key) == "string" and type(entry) == "table" then
                    doc.snapshots[key] = entry
                end
            end
        end
        return doc
    end

    local function save_history(doc)
        local keys = {}
        for key in pairs(doc.snapshots) do
            keys[#keys + 1] = key
        end
        table.sort(keys)
        local lines = { "# Generated by klua rollback; do not edit by hand.", "version: 1", "snapshots:" }
        for _, key in ipairs(keys) do
            local entry = doc.snapshots[key]
            lines[#lines + 1] = "  " .. yaml_quote(key) .. ":"
            lines[#lines + 1] = "    key: " .. yaml_quote(tostring(entry.key or key))
            lines[#lines + 1] = "    time: " .. yaml_quote(tostring(entry.time or ""))
            lines[#lines + 1] = "    label: " .. yaml_quote(tostring(entry.label or ""))
            lines[#lines + 1] = "    target: " .. yaml_quote(tostring(entry.target or ""))
            lines[#lines + 1] = "    packages: " .. yaml_quote(tostring(entry.packages or ""))
            lines[#lines + 1] = "    lock: " .. yaml_quote(tostring(entry.lock or ""))
            if type(entry.links) == "table" and next(entry.links) then
                lines[#lines + 1] = "    links:"
                local names = {}
                for name in pairs(entry.links) do
                    names[#names + 1] = name
                end
                table.sort(names)
                for _, name in ipairs(names) do
                    lines[#lines + 1] = "      " .. yaml_quote(name) .. ": "
                        .. yaml_quote(tostring(entry.links[name]))
                end
            end
        end
        local ok, err = klua.write_file(klua.paths.history, table.concat(lines, "\n") .. "\n")
        if not ok then
            klua.error("could not write history: " .. tostring(err))
            return 1
        end
        return 0
    end

    snapshot_state = function(label)
        if dry_run() then
            return 0
        end
        local doc = load_history()
        local existing = 0
        for _ in pairs(doc.snapshots) do
            existing = existing + 1
        end
        local now = tostring(os.time())
        local sequence = existing + 1
        local key = now .. "-" .. tostring(sequence)
        while doc.snapshots[key] ~= nil do
            sequence = sequence + 1
            key = now .. "-" .. tostring(sequence)
        end
        local links = {}
        for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
            if not entry.is_dir then
                local target = klua.readlink(entry.path)
                if target and is_under_store(target) then
                    links[entry.name] = target
                end
            end
        end
        doc.snapshots[key] = {
            key = key,
            time = os.date("!%Y-%m-%dT%H:%M:%SZ"),
            label = label or "",
            target = (klua.install_opts or {})._current_target or "",
            packages = klua.read_file(klua.paths.packages) or "",
            lock = klua.read_file(klua.paths.lock) or "",
            links = links,
        }
        local keys = {}
        for snapshot_key in pairs(doc.snapshots) do
            keys[#keys + 1] = snapshot_key
        end
        table.sort(keys)
        while #keys > 20 do
            doc.snapshots[table.remove(keys, 1)] = nil
        end
        return save_history(doc)
    end

    local function restore_snapshot(entry)
        if dry_run() then
            dry_run_notice("would restore snapshot " .. tostring(entry.key or ""))
            return 0
        end
        if type(entry.packages) == "string" then
            if not klua.write_file(klua.paths.packages, entry.packages) then
                klua.error("could not restore packages.yaml from history")
                return 1
            end
        end
        if type(entry.lock) == "string" then
            if not klua.write_file(klua.paths.lock, entry.lock) then
                klua.error("could not restore packages.lock.yaml from history")
                return 1
            end
        end
        klua.lockfile.loaded = nil

        for _, bin in ipairs(klua.list_dir(klua.paths.bin)) do
            if not bin.is_dir then
                local target = klua.readlink(bin.path)
                if target and is_under_store(target) then
                    local ok, err = klua.remove(bin.path)
                    if not ok then
                        klua.error(tostring(err))
                        return 1
                    end
                end
            end
        end
        if type(entry.links) == "table" then
            for name, target in pairs(entry.links) do
                if klua.file_exists(target) or klua.is_dir(target) then
                    local ok, err = klua.symlink(target, klua.paths.bin .. "/" .. name)
                    if not ok then
                        klua.error(tostring(err))
                        return 1
                    end
                else
                    klua.warn("history link target is gone: " .. tostring(target))
                end
            end
        end
        return 0
    end

    function klua.commands.pin(args)
        local target = args[1]
        if not target then
            klua.error("usage: klua pin <target> [version]")
            return 1
        end
        if not check_target(target) then
            return 0
        end
        local resolved = target
        if not string.match(target, "^[%w][%w+_-]*:") then
            local alias, err = resolve_versioned_alias(target)
            if not alias then
                klua.error(err or ("could not resolve '" .. target .. "'"))
                return 1
            end
            resolved = alias
        end
        local base = split_at_tag(resolved)
        local version = args[2] or current_version(base) or last_install_version
        if not version or version == "" then
            klua.error("pin: no version supplied and '" .. base .. "' is not installed")
            return 1
        end
        local includes, packages, pins = load_packages_file()
        local found = false
        for _, existing in ipairs(packages) do
            if existing == base then
                found = true
                break
            end
        end
        if not found then
            packages[#packages + 1] = base
        end
        pins[base] = { pin = true, version = version }
        snapshot_state("pin: " .. base)
        if not save_packages_file(includes, packages, pins) then
            return 1
        end
        klua.info("pinned " .. base .. " -> " .. version)
        return 0
    end

    function klua.commands.unpin(args)
        local target = args[1]
        if not target then
            klua.error("usage: klua unpin <target>")
            return 1
        end
        if not check_target(target) then
            return 0
        end
        local resolved = target
        if not string.match(target, "^[%w][%w+_-]*:") then
            local alias, err = resolve_versioned_alias(target)
            if not alias then
                klua.error(err or ("could not resolve '" .. target .. "'"))
                return 1
            end
            resolved = alias
        end
        local base = split_at_tag(resolved)
        local includes, packages, pins = load_packages_file()
        if not pins[base] then
            klua.info("no pin found for " .. base)
            return 0
        end
        pins[base] = nil
        snapshot_state("unpin: " .. base)
        if not save_packages_file(includes, packages, pins) then
            return 1
        end
        klua.info("unpinned " .. base)
        return 0
    end

    function klua.commands.rollback(args)
        if args[1] and not valid_text(args[1]) and not force_enabled() then
            guardrail_skip(args[1])
            return 0
        end
        local doc = load_history()
        local keys = {}
        for key in pairs(doc.snapshots) do
            keys[#keys + 1] = key
        end
        table.sort(keys)
        local selected
        for index = #keys, 1, -1 do
            local entry = doc.snapshots[keys[index]]
            if not args[1] or entry.target == args[1] or entry.label == args[1] then
                selected = keys[index]
                break
            end
        end
        if not selected then
            klua.error("rollback: no matching snapshot found")
            return 1
        end
        local entry = doc.snapshots[selected]
        local flags = klua.cli_flags or {}
        if not flags.yes and not flags.force
            and not klua.confirm("rollback to snapshot " .. selected .. "? [y/N] ") then
            klua.error("rollback cancelled")
            return 1
        end
        klua.info("restoring snapshot " .. selected)
        if restore_snapshot(entry) ~= 0 then
            return 1
        end
        doc.snapshots[selected] = nil
        if save_history(doc) ~= 0 then
            return 1
        end
        klua.info("rollback complete")
        return 0
    end

    -- ---------------------------------------------------------------------------
    -- completion / hook / env
    -- ---------------------------------------------------------------------------

    local function completion_words()
        local commands = {}
        for name in pairs(klua.commands) do
            commands[#commands + 1] = name
        end
        for _, alias in ipairs({ "i", "rm", "uninstall" }) do
            commands[#commands + 1] = alias
        end
        table.sort(commands)
        commands = dedupe(commands)

        local flags = {
            "--force", "--yes", "-y", "--purge", "--dry-run", "--as", "--select",
            "--locked", "--lock", "--no-cache", "--skip-checksum", "--latest",
            "--upgrade", "--diff", "--help", "--version",
        }
        local packages = {}
        for _, package in ipairs(installed_packages()) do
            packages[#packages + 1] = package.target
        end
        local _, declared = load_packages_file()
        for _, target in ipairs(declared) do
            packages[#packages + 1] = target
        end
        packages = dedupe(packages)
        return commands, flags, packages
    end

    local function quoted_words(words)
        local result = {}
        for _, word in ipairs(words) do
            result[#result + 1] = shq(word)
        end
        return table.concat(result, " ")
    end

    function klua.commands.completion(args)
        local shell = args[1]
        local commands, flags, packages = completion_words()
        local all = {}
        for _, word in ipairs(commands) do
            all[#all + 1] = word
        end
        for _, word in ipairs(flags) do
            all[#all + 1] = word
        end
        for _, word in ipairs(packages) do
            all[#all + 1] = word
        end

        if shell == "bash" then
            klua.info("# klua bash completion -- add to ~/.bashrc")
            klua.info("_klua_completion() {")
            klua.info("  local cur=\"${COMP_WORDS[COMP_CWORD]}\"")
            klua.info("  local words=(" .. quoted_words(all) .. ")")
            klua.info("  COMPREPLY=( $(compgen -W \"${words[*]}\" -- \"$cur\") )")
            klua.info("}")
            klua.info("complete -F _klua_completion klua")
        elseif shell == "zsh" then
            klua.info("#compdef klua")
            klua.info("# klua zsh completion -- add to ~/.zshrc")
            klua.info("_klua_completion() {")
            klua.info("  local -a words")
            klua.info("  words=(" .. quoted_words(all) .. ")")
            klua.info("  _describe 'klua' words")
            klua.info("}")
            klua.info("compdef _klua_completion klua")
        elseif shell == "fish" then
            klua.info("# klua fish completion -- add to ~/.config/fish/completions/klua.fish")
            klua.info("complete -c klua -f")
            klua.info("complete -c klua -n '__fish_use_subcommand' -a " .. shq(table.concat(commands, " ")))
            klua.info("complete -c klua -n '__fish_seen_subcommand_from " .. table.concat(commands, " ")
                .. "' -a " .. shq(table.concat(flags, " ")))
            klua.info("complete -c klua -n '__fish_seen_subcommand_from install add remove sync upgrade' -a "
                .. shq(table.concat(packages, " ")))
        else
            klua.error("usage: klua completion <bash|zsh|fish>")
            return 1
        end
        return 0
    end

    function klua.commands.hook(args)
        local shell = args[1]
        if shell == "bash" then
            klua.info([[ # Add to ~/.bashrc:
klua_hook() { eval "$(klua env)"; }
PROMPT_COMMAND="klua_hook${PROMPT_COMMAND:+;$PROMPT_COMMAND}" ]])
        elseif shell == "zsh" then
            klua.info([[ # Add to ~/.zshrc:
autoload -Uz add-zsh-hook
klua_hook() { eval "$(klua env)"; }
add-zsh-hook chpwd klua_hook ]])
        elseif shell == "fish" then
            klua.info([[ # Add to ~/.config/fish/config.fish:
function __klua_env_hook --on-event fish_prompt
    eval (command klua env)
end ]])
        else
            klua.error("usage: klua hook <bash|zsh|fish>")
            return 1
        end
        return 0
    end

    local function find_project_root()
        local directory = normalize_dir(klua.cwd())
        while true do
            if klua.file_exists(directory .. "/.klua-version")
                or klua.file_exists(directory .. "/klua.yaml") then
                return directory
            end
            local parent = dirname(directory)
            if not parent or parent == directory or parent == "" then
                return nil
            end
            directory = normalize_dir(parent)
        end
    end

    local function version_dir_for(base, version)
        if not base or not version then
            return nil
        end
        for _, entry in ipairs(sorted_versions(klua.list_dir(base))) do
            if entry.name == version or string.match(entry.name, "^[vV]?(.+)$") == string.match(version, "^[vV]?(.+)$") then
                return entry.path
            end
        end
        return nil
    end

    local function project_env()
        local root = find_project_root()
        if not root then
            return nil, nil, nil
        end
        local target, version
        local version_file = klua.read_file(root .. "/.klua-version")
        if version_file then
            target, version = string.match(version_file, "^%s*([^%s@]+)@([^%s]+)")
            if not target then
                target = string.match(version_file, "^%s*([^%s]+)")
            end
        end
        local store_dir
        if target then
            local resolved = target
            if not string.match(target, "^[%w][%w+_-]*:") then
                local alias, err = resolve_versioned_alias(target)
                if alias then
                    resolved = alias
                end
            end
            local scheme, rest = string.match(resolved, "^([%w][%w+_-]*):(.+)$")
            if scheme then
                local base = store_path_for(scheme, rest)
                store_dir = version_dir_for(base, version)
                    or package_dir_for(scheme, rest)
            end
        end

        local env = {}
        local manifest_file = klua.read_file(root .. "/klua.yaml")
        if manifest_file then
            local doc, err = klua.yaml_parse(manifest_file)
            if not err and type(doc) == "table" and type(doc.env) == "table" then
                for name, value in pairs(doc.env) do
                    if type(name) == "string" and type(value) == "string" then
                        env[name] = value
                    end
                end
            end
        end
        return env, store_dir, root
    end

    local function expand_env_value(value, store_dir)
        local result = value
        if store_dir then
            result = string.gsub(result, "${KLUA_PKG_DIR}", store_dir)
            result = string.gsub(result, "$KLUA_PKG_DIR", store_dir)
        end
        return expand_home(result)
    end

    function klua.commands.env(args)
        local env, store_dir = project_env()
        local shell = basename(klua.env("KLUA_SHELL") or klua.env("SHELL") or "")
        local names = {}
        for name in pairs(env or {}) do
            names[#names + 1] = name
        end
        table.sort(names)

        local previous = {}
        for name in string.gmatch(klua.env("KLUA_ENV_VARS") or "", "%S+") do
            previous[name] = true
        end
        for name in pairs(previous) do
            if not (env and env[name]) then
                if shell == "fish" then
                    klua.info("set -e " .. name .. " 2>/dev/null; or true")
                else
                    klua.info("unset " .. name .. " 2>/dev/null || true")
                end
            end
        end

        local current = table.concat(names, " ")
        if shell == "fish" then
            if current == "" then
                klua.info("set -e KLUA_ENV_VARS 2>/dev/null; or true")
            else
                klua.info("set -gx KLUA_ENV_VARS " .. shq(current))
            end
            for _, name in ipairs(names) do
                klua.info("set -gx " .. name .. " " .. shq(expand_env_value(env[name], store_dir)))
            end
            return 0
        end

        if current == "" then
            klua.info("unset KLUA_ENV_VARS 2>/dev/null || true")
        else
            klua.info("export KLUA_ENV_VARS=" .. shq(current))
        end
        for _, name in ipairs(names) do
            klua.info("export " .. name .. "=" .. shq(expand_env_value(env[name], store_dir)))
        end
        return 0
    end
end -- history/pin/shell integration scope

-- ---------------------------------------------------------------------------
-- autoremove: drop automatic dependencies no explicit package still requires
-- ---------------------------------------------------------------------------

local function required_targets()
    local required = {}
    for _, package in ipairs(installed_packages()) do
        if not package.system then
            local scheme, rest = string.match(package.target, "^([%w][%w+_-]*):(.+)$")
            local store_dir = scheme and package_dir_for(scheme, rest) or nil
            local manifest = store_dir and load_saved_manifest(store_dir) or nil
            for _, raw in ipairs(raw_dependency_items(manifest)) do
                local item = parse_dependency(raw)
                if not item.system and item.target then
                    local resolved = item.target
                    if not string.match(resolved, "^[%w][%w+_-]*:") then
                        local alias = resolve_alias(split_at_tag(resolved))
                        if alias then
                            resolved = alias
                        end
                    end
                    required[resolved] = true
                end
            end
        end
    end
    local _, declared = load_packages_file()
    for _, target in ipairs(declared) do
        required[target] = true
    end
    return required
end

function klua.commands.autoremove(args)
    if not load_lockfile() then
        return 1
    end
    local required = required_targets()
    local flags = klua.cli_flags or {}
    local candidates = {}
    for target, entry in pairs(klua.lockfile.metadata or {}) do
        if entry.auto_installed == true
            and (flags.force == true or not required[target]) then
            candidates[#candidates + 1] = target
        end
    end
    table.sort(candidates)
    if #candidates == 0 then
        klua.info("autoremove: nothing to remove")
        return 0
    end
    if not flags.yes and not flags.force
        and not klua.confirm("remove " .. #candidates .. " automatic package(s)? [y/N] ") then
        klua.error("autoremove cancelled")
        return 1
    end
    if dry_run() then
        for _, target in ipairs(candidates) do
            dry_run_notice("would remove automatic package " .. target)
        end
        return 0
    end
    snapshot_state("autoremove: " .. table.concat(candidates, " "))
    local status = 0
    for _, target in ipairs(candidates) do
        if klua.commands.remove({ target }) ~= 0 then
            status = 1
        end
    end
    if status == 0 then
        klua.info("autoremove: removed " .. #candidates .. " package(s)")
    end
    return status
end

-- ---------------------------------------------------------------------------
-- self-update: verified, atomic replacement of the running binary
-- ---------------------------------------------------------------------------

local function self_update_asset(release, platform)
    local names = {
        "klua-" .. platform.os .. "-" .. platform.arch .. ".tar.gz",
        "klua-" .. platform.os .. "-x86_64.tar.gz",
        "klua-" .. platform.os .. "-arm64.tar.gz",
    }
    for _, name in ipairs(names) do
        for _, asset in ipairs(release.assets or {}) do
            if asset.name == name then
                return asset
            end
        end
    end
    return nil
end

klua.commands["self-update"] = function(args)
    local flags = klua.cli_flags or {}
    local tag = args[1]
    local release = github_release_for("kiru0414", "klua", tag)
    if not release then
        klua.error("self-update: no release found for gh:kiru0414/klua")
        return 1
    end
    local version = release.tag_name or release.name or (tag and "requested tag")
    local platform = klua.platform()
    local asset = self_update_asset(release, platform)
    if not asset or not asset.browser_download_url then
        klua.error("self-update: no asset for " .. platform.os .. "/" .. platform.arch)
        return 1
    end
    local checksums = checksum_candidates(release.assets, asset.name)
    if #checksums == 0 and not flags.force then
        klua.error("self-update requires a published SHA-256 checksum for " .. asset.name)
        return 1
    end

    local exe, exe_err = klua.exe_path()
    if not exe or exe_err then
        klua.error("self-update: " .. tostring(exe_err or "could not find the running binary"))
        return 1
    end
    if dry_run() then
        dry_run_notice("would replace " .. exe .. " with " .. asset.name .. " (" .. tostring(version) .. ")")
        return 0
    end
    if not flags.yes and not flags.force
        and not klua.confirm("replace " .. exe .. " with klua " .. tostring(version) .. "? [y/N] ") then
        klua.error("self-update cancelled")
        return 1
    end

    local cache_dir = klua.paths.cache .. "/self-update"
    local ok, err = klua.mkdir(cache_dir)
    if not ok then
        klua.error(tostring(err))
        return 1
    end
    local payload = cache_dir .. "/" .. basename(asset.browser_download_url)
    ok, err = klua.download(asset.browser_download_url, payload)
    if not ok then
        klua.error("self-update download failed: " .. tostring(err))
        return 1
    end
    if verify_checksum(payload, asset.name, release.assets, "self-update") ~= 0 then
        return 1
    end

    -- mkstemp creates the staging path beside the running binary so the final
    -- rename is guaranteed to stay on the same filesystem.
    local staging, temp_err = klua.temp_path_near(exe)
    if not staging or temp_err then
        klua.error("self-update: " .. tostring(temp_err))
        return 1
    end
    if not klua.remove(staging) or not klua.mkdir(staging) then
        klua.error("self-update: could not prepare staging directory")
        return 1
    end
    ok, err = klua.extract(payload, staging)
    if not ok then
        klua.error("self-update extraction failed: " .. tostring(err))
        return 1
    end
    local candidates = klua.find_executables(staging)
    local binary
    for _, candidate in ipairs(candidates) do
        if basename(candidate) == "klua" then
            binary = candidate
            break
        end
    end
    binary = binary or (candidates[1] and pick_binary(candidates, "klua"))
    if not binary then
        klua.error("self-update: archive contains no executable")
        return 1
    end
    if not klua.chmod_exec(binary) then
        klua.error("self-update: could not mark the new binary executable")
        return 1
    end
    local renamed, rename_err = klua.rename(binary, exe)
    if not renamed then
        klua.error("self-update: " .. tostring(rename_err))
        return 1
    end
    klua.remove(staging)
    klua.info("self-update complete: " .. exe .. " -> " .. tostring(version))
    return 0
end

-- ---------------------------------------------------------------------------
-- export / import: portable offline bundles
--
-- The bundle is an ordinary tar.gz built with the system tar binary. Its
-- manifest.yaml lists every payload file with a SHA-256 digest; the digest of
-- manifest.yaml itself lives in manifest.sha256. Import verifies both before
-- copying anything, so a corrupted or tampered bundle is rejected offline.
-- ---------------------------------------------------------------------------

do -- bundle helpers and commands
    local function unique_temp(prefix)
        local base = klua.paths.cache .. "/" .. prefix .. "-" .. tostring(os.time())
        local candidate = base
        local suffix = 0
        while klua.file_exists(candidate) or klua.is_dir(candidate) do
            suffix = suffix + 1
            candidate = base .. "-" .. tostring(suffix)
        end
        return candidate
    end

    local function store_relative(path)
        local root = normalize_dir(klua.paths.store)
        local full = normalize_dir(path)
        if full == root then
            return ""
        end
        local prefix = root .. "/"
        if string.sub(full, 1, #prefix) == prefix then
            return string.sub(full, #prefix + 1)
        end
        return nil
    end

    local function copy_tree(src, dest, records, rel)
        if klua.is_dir(src) then
            local ok, err = klua.mkdir(dest)
            if not ok then
                return false, err
            end
            for _, entry in ipairs(klua.list_dir(src)) do
                local child_rel = rel .. "/" .. entry.name
                local child_ok, child_err = copy_tree(entry.path, dest .. "/" .. entry.name,
                    records, child_rel)
                if not child_ok then
                    return false, child_err
                end
            end
            return true
        end
        local parent = dirname(dest)
        if parent ~= "." then
            local ok, err = klua.mkdir(parent)
            if not ok then
                return false, err
            end
        end
        local ok, err = klua.copy(src, dest)
        if not ok then
            return false, err
        end
        local digest, digest_err = klua.sha256(dest)
        if not digest then
            return false, digest_err
        end
        records[#records + 1] = { path = rel, sha256 = string.lower(digest) }
        return true
    end

    local function write_bundle_yaml(path, files, links, configs, state)
        local lines = {
            "# Generated by klua export; verified by klua import.",
            "version: 1",
            "created: " .. yaml_quote(os.date("!%Y-%m-%dT%H:%M:%SZ")),
            "files:",
        }
        for _, entry in ipairs(files) do
            lines[#lines + 1] = "  - path: " .. yaml_quote(entry.path)
            lines[#lines + 1] = "    sha256: " .. yaml_quote(entry.sha256)
        end
        if #links > 0 then
            lines[#lines + 1] = "links:"
            for _, link in ipairs(links) do
                lines[#lines + 1] = "  - name: " .. yaml_quote(link.name)
                lines[#lines + 1] = "    target: " .. yaml_quote(link.target)
            end
        end
        if #configs > 0 then
            lines[#lines + 1] = "configs:"
            for _, config in ipairs(configs) do
                lines[#lines + 1] = "  - path: " .. yaml_quote(config.path)
                lines[#lines + 1] = "    dest: " .. yaml_quote(config.dest)
                lines[#lines + 1] = "    sha256: " .. yaml_quote(config.sha256)
            end
        end
        local state_keys = {}
        for key in pairs(state) do
            state_keys[#state_keys + 1] = key
        end
        table.sort(state_keys)
        if #state_keys > 0 then
            lines[#lines + 1] = "state:"
            for _, key in ipairs(state_keys) do
                lines[#lines + 1] = "  " .. key .. ": " .. yaml_quote(state[key])
            end
        end
        local body = table.concat(lines, "\n") .. "\n"
        if not klua.write_file(path, body) then
            return nil
        end
        return body
    end

    function klua.commands.export(args)
        local bundle = args[1]
        if not bundle or bundle == "" then
            klua.error("usage: klua export <bundle.tar.gz>")
            return 1
        end
        if not valid_text(bundle) and not force_enabled() then
            guardrail_skip(bundle)
            return 0
        end
        local flags = klua.cli_flags or {}
        local bundle_abs = bundle
        if string.sub(bundle_abs, 1, 1) ~= "/" then
            bundle_abs = normalize_dir(klua.cwd()) .. "/" .. bundle_abs
        end
        if klua.file_exists(bundle_abs) and not flags.force then
            klua.error("bundle already exists: " .. bundle_abs .. " (use --force to overwrite)")
            return 1
        end
        local temp = unique_temp("export")
        local ok, err = klua.mkdir(temp)
        if not ok then
            klua.error("export: " .. tostring(err))
            return 1
        end

        local files, links, configs, state = {}, {}, {}, {}
        local seen_base = {}
        for _, package in ipairs(installed_packages()) do
            if not package.system then
                local scheme, rest = string.match(package.target, "^([%w][%w+_-]*):(.+)$")
                local base = scheme and store_path_for(scheme, rest) or nil
                if base and klua.is_dir(base) and not seen_base[base] then
                    seen_base[base] = true
                    local rel = store_relative(base)
                    if rel and rel ~= "" then
                        local copied, copy_err = copy_tree(base, temp .. "/store/" .. rel,
                            files, "store/" .. rel)
                        if not copied then
                            klua.error("export: " .. tostring(copy_err))
                            klua.remove(temp)
                            return 1
                        end
                    end
                end
            end
        end

        -- State files are restored only with --force on import if they already
        -- exist; user-edited package lists are never silently replaced.
        local state_sources = {
            packages = klua.paths.packages,
            lock = klua.paths.lock,
            history = klua.paths.history,
        }
        for name, source in pairs(state_sources) do
            if klua.file_exists(source) then
                local rel = "state/" .. name .. ".yaml"
                local copied, copy_err = copy_tree(source, temp .. "/" .. rel, files, rel)
                if not copied then
                    klua.error("export: " .. tostring(copy_err))
                    klua.remove(temp)
                    return 1
                end
                state[name] = rel
            end
        end

        for _, entry in ipairs(klua.list_dir(klua.paths.bin)) do
            if not entry.is_dir then
                local target = klua.readlink(entry.path)
                local rel = target and store_relative(target) or nil
                if rel and rel ~= "" then
                    links[#links + 1] = { name = entry.name, target = "store/" .. rel }
                end
            end
        end

        if load_lockfile() then
            local index = 0
            for _, metadata in pairs(klua.lockfile.metadata or {}) do
                for dest, digest in pairs(metadata.configs or {}) do
                    if klua.file_exists(dest) and valid_text(dest) then
                        index = index + 1
                        local rel = "configs/" .. tostring(index)
                        local copied, copy_err = copy_tree(dest, temp .. "/" .. rel, files, rel)
                        if not copied then
                            klua.error("export: " .. tostring(copy_err))
                            klua.remove(temp)
                            return 1
                        end
                        configs[#configs + 1] = {
                            path = rel,
                            dest = dest,
                            sha256 = string.lower(tostring(digest)),
                        }
                    end
                end
            end
        end

        if not write_bundle_yaml(temp .. "/manifest.yaml", files, links, configs, state) then
            klua.error("export: could not write bundle manifest")
            klua.remove(temp)
            return 1
        end
        local digest, digest_err = klua.sha256(temp .. "/manifest.yaml")
        if not digest then
            klua.error("export: " .. tostring(digest_err))
            klua.remove(temp)
            return 1
        end
        klua.write_file(temp .. "/manifest.sha256", string.lower(digest) .. "\n")

        local parent = dirname(bundle_abs)
        if parent ~= "." then
            klua.mkdir(parent)
        end
        local code = klua.exec("tar -czf " .. shq(bundle_abs) .. " -C " .. shq(temp) .. " .")
        klua.remove(temp)
        if code ~= 0 then
            klua.error("export: tar failed (exit " .. tostring(code) .. ")")
            return 1
        end
        klua.info("exported " .. #files .. " file(s) to " .. bundle_abs)
        return 0
    end

    local function valid_bundle_doc(node)
        if type(node) == "string" then
            return valid_text(node)
        elseif type(node) == "number" or type(node) == "boolean" then
            return true
        elseif type(node) == "table" then
            for key, value in pairs(node) do
                if type(key) == "string" then
                    if not valid_text(key) then
                        return false
                    end
                elseif type(key) ~= "number" then
                    return false
                end
                if not valid_bundle_doc(value) then
                    return false
                end
            end
            return true
        end
        return node == nil
    end

    local function safe_bundle_relpath(value)
        if type(value) ~= "string" or value == "" or string.sub(value, 1, 1) == "/" then
            return nil
        end
        for segment in string.gmatch(value, "[^/]+") do
            if segment == ".." or segment == "." then
                return nil
            end
        end
        return value
    end

    function klua.commands.import(args)
        local bundle = args[1]
        if not bundle or bundle == "" then
            klua.error("usage: klua import <bundle.tar.gz>")
            return 1
        end
        if not valid_text(bundle) and not force_enabled() then
            guardrail_skip(bundle)
            return 0
        end
        local flags = klua.cli_flags or {}
        local bundle_abs = bundle
        if string.sub(bundle_abs, 1, 1) ~= "/" then
            bundle_abs = normalize_dir(klua.cwd()) .. "/" .. bundle_abs
        end
        if not klua.file_exists(bundle_abs) then
            klua.error("bundle not found: " .. bundle_abs)
            return 1
        end
        local temp = unique_temp("import")
        if not klua.mkdir(temp) then
            klua.error("import: could not create temporary directory")
            return 1
        end
        local code = klua.exec("tar -xzf " .. shq(bundle_abs) .. " -C " .. shq(temp))
        if code ~= 0 then
            klua.error("import: tar failed (exit " .. tostring(code) .. ")")
            klua.remove(temp)
            return 1
        end

        local manifest_path = temp .. "/manifest.yaml"
        local manifest_digest = klua.read_file(temp .. "/manifest.sha256")
        if not manifest_digest or manifest_digest == "" then
            klua.error("import: bundle manifest checksum is missing")
            klua.remove(temp)
            return 1
        end
        local actual_manifest, digest_err = klua.sha256(manifest_path)
        if not actual_manifest then
            klua.error("import: " .. tostring(digest_err))
            klua.remove(temp)
            return 1
        end
        manifest_digest = string.lower((string.gsub(manifest_digest, "%s+", "")))
        if string.lower(actual_manifest) ~= manifest_digest then
            klua.error("import: bundle manifest SHA-256 mismatch")
            klua.remove(temp)
            return 1
        end

        local doc, parse_err = klua.yaml_parse(klua.read_file(manifest_path) or "")
        if not doc or parse_err or type(doc) ~= "table" or not valid_bundle_doc(doc) then
            if not force_enabled() then
                guardrail_skip(bundle)
                klua.remove(temp)
                return 0
            end
            klua.error("import: invalid bundle manifest: " .. tostring(parse_err or "format"))
            klua.remove(temp)
            return 1
        end

        local verified = {}
        for _, entry in ipairs(doc.files or {}) do
            local rel = safe_bundle_relpath(entry.path)
            if not rel or not valid_sha256(tostring(entry.sha256 or "")) then
                klua.error("import: invalid file entry in bundle manifest")
                klua.remove(temp)
                return 1
            end
            local digest, file_err = klua.sha256(temp .. "/" .. rel)
            if not digest then
                klua.error("import: missing payload " .. rel .. ": " .. tostring(file_err))
                klua.remove(temp)
                return 1
            end
            if string.lower(digest) ~= string.lower(tostring(entry.sha256)) then
                klua.error("import: SHA-256 mismatch for " .. rel)
                klua.remove(temp)
                return 1
            end
            verified[rel] = true
        end

        if dry_run() then
            dry_run_notice("would import " .. #(doc.files or {}) .. " verified file(s) from "
                .. bundle_abs)
            klua.remove(temp)
            return 0
        end
        snapshot_state("import: " .. bundle_abs)

        local copied = 0
        for _, entry in ipairs(doc.files or {}) do
            local rel = safe_bundle_relpath(entry.path)
            if rel and string.sub(rel, 1, 6) == "store/" then
                local dest = klua.paths.store .. "/" .. string.sub(rel, 7)
                local ok, err = klua.copy(temp .. "/" .. rel, dest)
                if not ok then
                    klua.error("import: " .. tostring(err))
                    klua.remove(temp)
                    return 1
                end
                copied = copied + 1
            end
        end

        local restored_links = 0
        for _, link in ipairs(doc.links or {}) do
            local rel = safe_bundle_relpath(link.target)
            if rel and string.sub(rel, 1, 6) == "store/" then
                local name = tostring(link.name or "")
                local target = klua.paths.store .. "/" .. string.sub(rel, 7)
                if valid_text(name) and not string.find(name, "/") then
                    local link_path = klua.paths.bin .. "/" .. name
                    local existing = klua.readlink(link_path)
                    if (not klua.file_exists(link_path) and not existing)
                        or existing == target or flags.force then
                        local ok, err = klua.symlink(target, link_path)
                        if not ok then
                            klua.error("import: " .. tostring(err))
                            klua.remove(temp)
                            return 1
                        end
                        restored_links = restored_links + 1
                    else
                        klua.warn("import: skipping existing link " .. link_path
                            .. " (use --force to replace)")
                    end
                end
            end
        end

        local restored_configs = 0
        for _, config in ipairs(doc.configs or {}) do
            local rel = safe_bundle_relpath(config.path)
            local dest = config.dest
            if rel and valid_text(dest) then
                local expected = string.lower(tostring(config.sha256 or ""))
                local actual = klua.file_exists(dest) and select(1, klua.sha256(dest)) or nil
                if actual and actual ~= expected and not flags.force and not flags.purge then
                    klua.warn("config '" .. dest .. "' was modified; skipping (use --force to overwrite)")
                else
                    local ok, err = klua.copy(temp .. "/" .. rel, dest)
                    if not ok then
                        klua.error("import: " .. tostring(err))
                        klua.remove(temp)
                        return 1
                    end
                    restored_configs = restored_configs + 1
                end
            end
        end

        local restored_state = 0
        for _, name in ipairs({ "packages", "lock", "history" }) do
            local rel = safe_bundle_relpath(doc.state and doc.state[name] or "")
            if rel and verified[rel] then
                local target = name == "packages" and klua.paths.packages
                    or (name == "lock" and klua.paths.lock or klua.paths.history)
                if not klua.file_exists(target) or flags.force then
                    local body = klua.read_file(temp .. "/" .. rel)
                    if not body or not klua.write_file(target, body) then
                        klua.error("import: could not restore " .. target)
                        klua.remove(temp)
                        return 1
                    end
                    restored_state = restored_state + 1
                end
            end
        end
        klua.lockfile.loaded = nil
        klua.remove(temp)
        klua.info("imported " .. copied .. " payload file(s), " .. restored_links
            .. " link(s), " .. restored_configs .. " config(s), " .. restored_state .. " state file(s)")
        return 0
    end
end -- bundle scope

-- ---------------------------------------------------------------------------
-- services: systemd user units on Linux, LaunchAgents on macOS
-- ---------------------------------------------------------------------------

do -- service helpers and command
    local function service_items(manifest)
        local items = {}
        local value = manifest and manifest.services
        if type(value) == "string" then
            items[1] = { name = value }
        elseif type(value) == "table" then
            if value[1] ~= nil then
                for _, item in ipairs(value) do
                    if type(item) == "string" then
                        items[#items + 1] = { name = item }
                    elseif type(item) == "table" then
                        items[#items + 1] = item
                    end
                end
            else
                for key, item in pairs(value) do
                    if type(item) == "string" then
                        items[#items + 1] = { name = key, exec = item }
                    elseif type(item) == "table" then
                        local copy = {}
                        for k, v in pairs(item) do
                            copy[k] = v
                        end
                        copy.name = copy.name or key
                        items[#items + 1] = copy
                    end
                end
            end
        end
        return items
    end

    local function service_manifest_for(target)
        local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
        if not scheme then
            return nil
        end
        local store_dir = package_dir_for(scheme, rest)
        if not store_dir then
            return nil
        end
        return store_dir, load_saved_manifest(store_dir)
    end

    local function service_scope(label)
        return string.gsub(label, "[^%w_.-]", "-")
    end

    local function unit_name(label, name)
        return "klua-" .. service_scope(label) .. "-" .. service_scope(name) .. ".service"
    end

    local function expand_service_value(value, store_dir)
        local expanded = string.gsub(tostring(value), "${KLUA_PKG_DIR}", store_dir)
        return expand_home(expanded)
    end

    -- Quote one ExecStart= word using systemd's own escaping rules instead of
    -- POSIX shell single-quoting. Tokens with only safe characters stay unquoted.
    local function systemd_quote(value)
        local text = tostring(value)
        if text ~= "" and string.find(text, "^[%w_./:@+=,%-]+$") then
            return text
        end
        text = string.gsub(text, "%%", "%%%%")
        text = string.gsub(text, "%$", "$$")
        text = string.gsub(text, "\\", "\\\\")
        text = string.gsub(text, '"', '\\"')
        text = string.gsub(text, "\n", "\\n")
        text = string.gsub(text, "\t", "\\t")
        return '"' .. text .. '"'
    end

    local function write_systemd_unit(label, definition, store_dir)
        local name = unit_name(label, definition.name)
        local path = expand_home("~/.config/systemd/user/") .. name
        local exec = expand_service_value(definition.exec or definition.name, store_dir)
        local args = ""
        if type(definition.args) == "table" then
            local parts = {}
            for _, arg in ipairs(definition.args) do
                parts[#parts + 1] = systemd_quote(expand_service_value(arg, store_dir))
            end
            args = #parts > 0 and (" " .. table.concat(parts, " ")) or ""
        end
        local body = table.concat({
            "[Unit]",
            "Description=" .. tostring(definition.description or definition.name),
            "After=network.target",
            "",
            "[Service]",
            "Type=simple",
            "WorkingDirectory=" .. store_dir,
            "ExecStart=" .. systemd_quote(exec) .. args,
            "Restart=on-failure",
            "",
            "[Install]",
            "WantedBy=default.target",
            "",
        }, "\n")
        local ok, err = klua.write_file(path, body)
        if not ok then
            return nil, err
        end
        return path, name
    end

    local function xml_escape(value)
        local text = tostring(value)
        text = string.gsub(text, "&", "&amp;")
        text = string.gsub(text, "<", "&lt;")
        text = string.gsub(text, ">", "&gt;")
        text = string.gsub(text, '"', "&quot;")
        return text
    end

    local function write_launch_agent(label, definition, store_dir)
        local name = "klua-" .. service_scope(label) .. "-" .. service_scope(definition.name) .. ".plist"
        local path = expand_home("~/Library/LaunchAgents/") .. name
        local exec = expand_service_value(definition.exec or definition.name, store_dir)
        local parts = { exec }
        if type(definition.args) == "table" then
            for _, arg in ipairs(definition.args) do
                parts[#parts + 1] = expand_service_value(arg, store_dir)
            end
        end
        local command = { "<string>" .. xml_escape(parts[1]) .. "</string>" }
        for index = 2, #parts do
            command[#command + 1] = "<string>" .. xml_escape(parts[index]) .. "</string>"
        end
        local body = table.concat({
            '<?xml version="1.0" encoding="UTF-8"?>',
            '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
            .. '"http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
            '<plist version="1.0">',
            "<dict>",
            "<key>Label</key><string>" .. xml_escape("klua-" .. service_scope(label)
                .. "-" .. service_scope(definition.name)) .. "</string>",
            "<key>ProgramArguments</key><array>",
            table.concat(command, ""),
            "</array>",
            "<key>WorkingDirectory</key><string>" .. xml_escape(store_dir) .. "</string>",
            "<key>RunAtLoad</key><true/>",
            "</dict>",
            "</plist>",
            "",
        }, "\n")
        local ok, err = klua.write_file(path, body)
        if not ok then
            return nil, err
        end
        return path, name
    end

    local function service_definitions(package_filter)
        local definitions = {}
        local packages = installed_packages()
        for _, package in ipairs(packages) do
            if not package.system then
                if not package_filter or package.target == package_filter then
                    local store_dir, manifest = service_manifest_for(package.target)
                    if manifest then
                        for _, item in ipairs(service_items(manifest)) do
                            local name = item.name
                            if type(name) == "string" and valid_text(name)
                                and (not item.exec or valid_text(item.exec)) then
                                definitions[#definitions + 1] = {
                                    target = package.target,
                                    name = name,
                                    exec = item.exec,
                                    args = item.args,
                                    description = item.description,
                                    store_dir = store_dir,
                                }
                            else
                                guardrail_skip(package.target .. " service")
                            end
                        end
                    end
                end
            end
        end
        return definitions
    end

    local function run_service_command(def, action)
        local label = def.target
        local platform = klua.platform()
        local definition = {
            name = def.name,
            exec = def.exec,
            args = def.args,
            description = def.description
        }
        if not def.exec then
            -- A bare string service names an existing unit/label; klua only
            -- forwards the requested lifecycle action.
            if platform.os == "macos" then
                if action == "enable" then
                    return klua.exec("launchctl load -w " .. shq(def.name)), def.name
                elseif action == "disable" then
                    return klua.exec("launchctl unload -w " .. shq(def.name)), def.name
                elseif action == "restart" then
                    local stop = klua.exec("launchctl stop " .. shq(def.name))
                    local start = klua.exec("launchctl start " .. shq(def.name))
                    return stop ~= 0 and stop or start, def.name
                end
                return klua.exec("launchctl " .. action .. " " .. shq(def.name)), def.name
            end
            return klua.exec("systemctl --user " .. action .. " " .. shq(def.name)), def.name
        end
        if platform.os == "macos" then
            local path, name_or_err = write_launch_agent(label, definition, def.store_dir)
            if not path then
                return 1, name_or_err
            end
            local label_name = "klua-" .. service_scope(label) .. "-" .. service_scope(def.name)
            if action == "enable" then
                return klua.exec("launchctl load -w " .. shq(path)), label_name
            elseif action == "disable" then
                return klua.exec("launchctl unload -w " .. shq(path)), label_name
            elseif action == "start" then
                return klua.exec("launchctl start " .. shq(label_name)), label_name
            elseif action == "stop" then
                return klua.exec("launchctl stop " .. shq(label_name)), label_name
            else
                local stop = klua.exec("launchctl stop " .. shq(label_name))
                local start = klua.exec("launchctl start " .. shq(label_name))
                return stop ~= 0 and stop or start, label_name
            end
        end
        local name = unit_name(label, def.name)
        if action == "enable" or action == "start" or action == "restart" then
            local path, err = write_systemd_unit(label, definition, def.store_dir)
            if not path then
                return 1, err
            end
            klua.exec("systemctl --user daemon-reload")
        end
        if action == "enable" then
            return klua.exec("systemctl --user enable " .. shq(name)), name
        elseif action == "disable" then
            return klua.exec("systemctl --user disable " .. shq(name)), name
        elseif action == "restart" then
            return klua.exec("systemctl --user restart " .. shq(name)), name
        end
        return klua.exec("systemctl --user " .. action .. " " .. shq(name)), name
    end

    function klua.commands.services(args)
        local action = args[1]
        local valid_actions = {
            start = true,
            stop = true,
            restart = true,
            list = true,
            enable = true,
            disable = true
        }
        if not action then
            klua.error("usage: klua services <start|stop|restart|list|enable|disable> [package]")
            return 1
        end
        if not valid_actions[action] then
            if not valid_text(action) and not force_enabled() then
                guardrail_skip(action)
                return 0
            end
            klua.error("usage: klua services <start|stop|restart|list|enable|disable> [package]")
            return 1
        end
        local package_filter
        if args[2] then
            if not check_target(args[2]) then
                return 0
            end
            if not string.match(args[2], "^[%w][%w+_-]*:") then
                local alias, err = resolve_versioned_alias(args[2])
                if not alias then
                    klua.error(err or ("could not resolve '" .. args[2] .. "'"))
                    return 1
                end
                package_filter = alias
            else
                package_filter = args[2]
            end
        end
        local definitions = service_definitions(package_filter)
        if #definitions == 0 then
            klua.info("no services declared")
            return 0
        end
        if action == "list" then
            for _, def in ipairs(definitions) do
                local platform = klua.platform()
                local name = platform.os == "macos"
                    and ("klua-" .. service_scope(def.target) .. "-" .. service_scope(def.name))
                    or unit_name(def.target, def.name)
                klua.info(def.target .. " " .. def.name .. " (" .. name .. ")")
            end
            return 0
        end

        local flags = klua.cli_flags or {}
        snapshot_state("services " .. action .. (package_filter and (" " .. package_filter) or ""))
        local status = 0
        for _, def in ipairs(definitions) do
            if def.exec and not flags.yes and not flags.force then
                if not confirm_remote_commands(action .. " service", { def.exec }) then
                    status = 1
                    goto continue_service
                end
            end
            local code, unit_or_err = run_service_command(def, action)
            if code ~= 0 then
                klua.error("services " .. action .. " failed for " .. def.target
                    .. ": " .. tostring(unit_or_err))
                status = 1
            else
                klua.info(action .. " " .. def.target .. " " .. def.name
                    .. " (" .. tostring(unit_or_err) .. ")")
            end
            ::continue_service::
        end
        return status
    end
end -- service scope

-- ---------------------------------------------------------------------------
-- audit: OSV querybatch using a Lua-built JSON payload
-- ---------------------------------------------------------------------------

do -- audit helpers and command
    local function json_quote(value)
        local text = tostring(value or "")
        text = string.gsub(text, "\\", "\\\\")
        text = string.gsub(text, '"', '\\"')
        text = string.gsub(text, "[\1-\31]", function(char)
            return string.format("\\u%04x", string.byte(char))
        end)
        return '"' .. text .. '"'
    end

    local function audit_entry(target)
        local scheme, rest = string.match(target, "^([%w][%w+_-]*):(.+)$")
        if not scheme or scheme == "sys" or SYSTEM_SCHEMES[scheme] then
            return nil
        end
        local repo, tag = split_at_tag(rest)
        local user, name = string.match(repo, "^([^/]+)/([^/]+)$")
        if scheme == "url" then
            name = basename(repo)
            user = ""
        end
        if type(name) ~= "string" or name == "" then
            return nil
        end
        local version = tag or current_version(target)
        if type(version) ~= "string" or version == "" then
            return nil
        end
        return {
            target = target,
            name = (type(user) == "string" and user ~= "") and (user .. "/" .. name) or name,
            version = version,
        }
    end

    function klua.commands.audit(args)
        local targets = {}
        if #args > 0 then
            for _, raw in ipairs(args) do
                if not check_target(raw) then
                    goto continue_audit_target
                end
                local resolved = raw
                if not string.match(raw, "^[%w][%w+_-]*:") then
                    local alias, err = resolve_versioned_alias(raw)
                    if not alias then
                        klua.error(err or ("could not resolve '" .. raw .. "'"))
                        return 1
                    end
                    resolved = alias
                end
                targets[#targets + 1] = resolved
                ::continue_audit_target::
            end
        else
            for _, package in ipairs(installed_packages()) do
                if not package.system then
                    targets[#targets + 1] = package.target
                end
            end
        end
        if #targets == 0 then
            klua.info("audit: no installed packages to check")
            return 0
        end
        local entries = {}
        for _, target in ipairs(targets) do
            local entry = audit_entry(target)
            if entry then
                entries[#entries + 1] = entry
            end
        end
        if #entries == 0 then
            klua.info("audit: no versioned packages to check")
            return 0
        end
        local queries = {}
        for _, entry in ipairs(entries) do
            -- OSV has no generic "GitHub" ecosystem. Querying by package name and
            -- version without an ecosystem is valid and matches advisory data
            -- across ecosystems; the previous hard-coded value caused HTTP 400.
            queries[#queries + 1] = '{"package":{"name":' .. json_quote(entry.name)
                .. '},"version":' .. json_quote(entry.version) .. "}"
        end
        local payload = '{"queries":[' .. table.concat(queries, ",") .. "]}"
        local endpoint = strip_trailing_slash(klua.osv_api) .. "/querybatch"
        local body, status, err = klua.http_post(endpoint, payload, "application/json")
        if err then
            klua.error("audit: request failed: " .. tostring(err))
            return 1
        end
        if status ~= 200 then
            local detail = tostring(body or "")
            detail = string.gsub(detail, "%s+", " ")
            if #detail > 500 then
                detail = string.sub(detail, 1, 500) .. "..."
            end
            if detail == "" then
                detail = "(empty response body)"
            end
            klua.error("audit: OSV returned HTTP " .. tostring(status) .. ": " .. detail)
            return 1
        end
        local doc, parse_err = klua.json_parse(body)
        local responses = type(doc) == "table" and (doc.results or doc.responses) or nil
        if type(responses) ~= "table" then
            klua.error("audit: could not parse OSV response: " .. tostring(parse_err))
            return 1
        end
        local total = 0
        for index, entry in ipairs(entries) do
            local response = responses[index] or {}
            local vulns = type(response.vulns) == "table" and response.vulns or {}
            if #vulns == 0 then
                klua.info(entry.target .. ": no known vulnerabilities")
            else
                total = total + #vulns
                for _, vuln in ipairs(vulns) do
                    klua.info(entry.target .. ": " .. tostring(vuln.id or "unknown")
                        .. " " .. tostring(vuln.summary or ""))
                end
            end
        end
        klua.info("audit: " .. total .. " vulnerability record(s) across "
            .. #entries .. " package(s)")
        return 0
    end
end -- audit scope

-- ---------------------------------------------------------------------------
-- Plugins (~/.config/klua/plugins/conf.yaml + <name>/app.lua)
-- Registry shard path: /p1/<first_char>.yaml (mirrors /v1/<first_char>.yaml)
-- ---------------------------------------------------------------------------

local function plugins_dir()
    return klua.paths.config .. "/plugins"
end

local function plugins_conf_path()
    return plugins_dir() .. "/conf.yaml"
end

local function load_plugins_conf()
    local path = plugins_conf_path()
    if not klua.file_exists(path) then
        return {}
    end
    local body = klua.read_file(path)
    if not body or body == "" then
        return {}
    end
    local doc, err = klua.yaml_parse(body)
    if err or type(doc) ~= "table" or type(doc.plugins) ~= "table" then
        klua.warn("plugins: invalid conf.yaml: " .. tostring(err or "expected 'plugins:' map"))
        return {}
    end
    return doc.plugins
end

local function save_plugins_conf(plugins)
    local dir = plugins_dir()
    klua.mkdir(dir)
    local names = {}
    for name in pairs(plugins) do
        names[#names + 1] = name
    end
    table.sort(names)

    local lines = { "# Managed by klua plugin; do not edit by hand.", "plugins:" }
    for _, name in ipairs(names) do
        local cfg = plugins[name]
        lines[#lines + 1] = "  " .. yaml_quote(name) .. ":"
        lines[#lines + 1] = "    enabled: " .. ((cfg.enabled ~= false) and "true" or "false")
        if cfg.source and cfg.source ~= "" then
            lines[#lines + 1] = "    source: " .. yaml_quote(tostring(cfg.source))
        end
        if cfg.sha256 and cfg.sha256 ~= "" then
            lines[#lines + 1] = "    sha256: " .. yaml_quote(string.lower(tostring(cfg.sha256)))
        end
        if cfg.id and cfg.id ~= "" then
            lines[#lines + 1] = "    id: " .. yaml_quote(tostring(cfg.id))
        end
    end
    local ok, err = klua.write_file(plugins_conf_path(), table.concat(lines, "\n") .. "\n")
    if not ok then
        klua.error("plugins: could not write conf.yaml: " .. tostring(err))
        return false
    end

    return true
end

-- Resolve plugin alias from /p1/<first_char>.yaml
local function resolve_plugin_alias(target)
    local registries = all_registries()
    if #registries == 0 then
        return nil, "no registries configured for plugin alias '" .. target .. "'"
    end
    local shard = shard_char(target)
    for _, base in ipairs(registries) do
        local url = strip_trailing_slash(base) .. "/p1/" .. shard .. ".yaml"
        local body = fetch_shard(url)
        if body then
            local doc = klua.yaml_parse(body)
            if type(doc) == "table" then
                local entries = (type(doc.plugins) == "table") and doc.plugins or doc
                local resolved = entries[target]
                if type(resolved) == "string" and resolved ~= "" then
                    return resolved
                end
            end
        end
    end
    return nil, "plugin alias '" .. target .. "' not found in any configured registry (/p1/)"
end

-- load
klua.loaded_plugins = klua.loaded_plugins or {}

local function load_plugins()
    local dir = plugins_dir()
    if not klua.is_dir(dir) or not klua.file_exists(plugins_conf_path()) then
        return
    end
    local plugins = load_plugins_conf()
    local flags = klua.cli_flags or {}

    local names = {}
    for name in pairs(plugins) do
        if type(name) == "string" then
            names[#names + 1] = name
        end
    end
    table.sort(names)

    for _, name in ipairs(names) do
        local cfg = plugins[name]
        local entry = {
            name = name,
            enabled = (type(cfg) == "table" and cfg.enabled ~= false),
            status = "skipped",
        }
        if type(cfg) == "table" and cfg.enabled ~= false then
            local app_path = dir .. "/" .. name .. "/app.lua"
            if not klua.file_exists(app_path) then
                entry.status = "missing"
                klua.warn("plugins: missing entry point " .. app_path)
            else
                local ok_hash = true
                if type(cfg.sha256) == "string" and cfg.sha256 ~= "" then
                    local actual, hash_err = klua.sha256(app_path)
                    if not actual or hash_err then
                        entry.status = "hash-error"
                        klua.warn("plugins: could not hash '" .. name .. "': " .. tostring(hash_err))
                        ok_hash = false
                    elseif string.lower(actual) ~= string.lower(cfg.sha256) then
                        if flags.force then
                            klua.warn("plugins: sha256 mismatch for '" .. name .. "' (overridden by --force)")
                        else
                            entry.status = "mismatch"
                            klua.warn("plugins: skipping '" ..
                                name .. "' due to sha256 mismatch (use --force to override)")
                            ok_hash = false
                        end
                    end
                end

                if ok_hash then
                    local chunk, load_err = loadfile(app_path)
                    if not chunk then
                        entry.status = "load-error"
                        klua.warn("plugins: failed to load '" .. name .. "': " .. tostring(load_err))
                    else
                        local ok, mod = pcall(chunk)
                        if not ok then
                            entry.status = "runtime-error"
                            klua.warn("plugins: runtime error in '" .. name .. "': " .. tostring(mod))
                        else
                            if type(mod) == "table" then
                                entry.version = mod.version
                                if type(mod.setup) == "function" then
                                    local setup_ok, setup_err = pcall(mod.setup, cfg.opts or {})
                                    if not setup_ok then
                                        entry.status = "setup-error"
                                        klua.warn("plugins: setup() failed in '" .. name .. "': " .. tostring(setup_err))
                                    else
                                        entry.status = "loaded"
                                    end
                                else
                                    entry.status = "loaded"
                                end
                            else
                                entry.status = "loaded"
                            end
                        end
                    end
                end
            end
        else
            entry.status = "disabled"
        end
        klua.loaded_plugins[name] = entry
    end
end

function klua.commands.plugin(args)
    local action = args[1]
    local flags = klua.cli_flags or {}

    if action == "list" or action == "ls" then
        local plugins = load_plugins_conf()
        local names = {}
        for name in pairs(plugins) do
            names[#names + 1] = name
        end
        table.sort(names)
        if #names == 0 then
            klua.info("no plugins installed")
            return 0
        end
        for _, name in ipairs(names) do
            local cfg = plugins[name]
            local state = (cfg.enabled ~= false) and "enabled" or "disabled"
            local hash = (type(cfg.sha256) == "string" and #cfg.sha256 >= 8)
                and string.sub(cfg.sha256, 1, 8) or "unhashed"
            local id_str = (type(cfg.id) == "string" and cfg.id ~= "")
                and ("  id:" .. string.sub(cfg.id, 1, 8)) or ""
            klua.info(name .. "  [" .. state .. "]  sha256:" .. hash .. id_str)
        end
        return 0
    elseif action == "check" then
        local plugins = load_plugins_conf()
        local filter = args[2]
        local status = 0
        for name, cfg in pairs(plugins) do
            if not filter or name == filter then
                local app_path = plugins_dir() .. "/" .. name .. "/app.lua"
                if not klua.file_exists(app_path) then
                    klua.error("plugin check: " .. name .. " MISSING (" .. app_path .. ")")
                    status = 1
                elseif type(cfg.sha256) == "string" and cfg.sha256 ~= "" then
                    local actual, err = klua.sha256(app_path)
                    if not actual or err then
                        klua.error("plugin check: " .. name .. " HASH ERROR")
                        status = 1
                    elseif string.lower(actual) ~= string.lower(cfg.sha256) then
                        klua.error("plugin check: " .. name .. " MISMATCH (expected "
                            .. string.sub(cfg.sha256, 1, 8) .. ", got " .. string.sub(actual, 1, 8) .. ")")
                        status = 1
                    else
                        klua.info("plugin check: " .. name .. " OK (" .. string.sub(actual, 1, 8) .. ")")
                    end
                else
                    klua.warn("plugin check: " .. name .. " UNHASHED")
                end
            end
        end
        return status
    elseif action == "rm" or action == "remove" then
        local name = args[2]
        if not name or name == "" then
            klua.error("usage: klua plugin rm <name>")
            return 1
        end
        local plugins = load_plugins_conf()
        local dir = plugins_dir() .. "/" .. name
        if not plugins[name] and not klua.is_dir(dir) then
            klua.error("plugin not installed: " .. name)
            return 1
        end
        if klua.is_dir(dir) then
            klua.remove(dir)
        end
        plugins[name] = nil
        if not save_plugins_conf(plugins) then
            return 1
        end
        klua.info("removed plugin " .. name)
        return 0
    elseif action == "runtime" then
        local names = {}
        for name in pairs(klua.loaded_plugins or {}) do
            names[#names + 1] = name
        end
        table.sort(names)
        if #names == 0 then
            klua.info("runtime: no plugins loaded")
        else
            for _, name in ipairs(names) do
                local info = klua.loaded_plugins[name]
                local ver = info.version and (" v" .. tostring(info.version)) or ""
                klua.info(name .. ver .. "  ->  " .. tostring(info.status))
            end
        end
        return 0
    elseif action == "i" or action == "import" or action == "install" then
        local target = args[2]
        if not target or target == "" then
            klua.error("usage: klua plugin i <target>")
            return 1
        end
        local resolved = target
        if not string.match(target, "^[%w][%w+_-]*:") then
            local alias_target, err = resolve_plugin_alias(target)
            if not alias_target then
                klua.error(err)
                return 1
            end
            resolved = alias_target
            klua.info("resolved plugin '" .. target .. "' -> " .. resolved)
        end

        local scheme, rest = string.match(resolved, "^([%w][%w+_-]*):(.+)$")
        local name, app_url, gist_user, gist_id

        if scheme == "gh" then
            local repo, tag = split_at_tag(rest)
            local user, repo_name = string.match(repo, "^([%w_.-]+)/([%w_.-]+)$")
            if not user then
                klua.error("plugin: expected gh:user/repo[@tag], got '" .. resolved .. "'")
                return 1
            end
            name = repo_name
            app_url = klua.raw_github .. "/" .. user .. "/" .. repo_name
                .. "/" .. (tag or "HEAD") .. "/app.lua"
        elseif scheme == "gist" then
            local user, id = string.match(rest, "^([%w_.-]+)/([%x]+)$")
            if not user then
                klua.error("plugin: expected gist:user/id, got '" .. resolved .. "'")
                return 1
            end
            gist_user, gist_id = user, id
            app_url = "https://gist.githubusercontent.com/" .. user .. "/" .. id .. "/raw/app.lua"
        else
            klua.error("plugin: unsupported scheme '" ..
                tostring(scheme) .. "' (use gh:user/repo or gist:user/id or /p1/ alias)")
            return 1
        end

        local body, status, err = klua.http_get(app_url)
        if err or status ~= 200 then
            klua.error("plugin: could not fetch " .. app_url .. ": "
                .. tostring(err or ("HTTP " .. tostring(status))))
            return 1
        end

        -- gist の場合は app.lua の return テーブルから name を拾う（setup は呼ばない）
        if scheme == "gist" then
            if resolved ~= target then
                name = target
            else
                local meta_name
                local chunk = load(body, "@plugin_meta", "t", {})
                if chunk then
                    local ok, mod = pcall(chunk)
                    if ok and type(mod) == "table" and type(mod.name) == "string" and mod.name ~= "" then
                        meta_name = string.gsub(mod.name, "[^%w_.-]", "-")
                    end
                end
                name = gist_user .. "-" .. (meta_name or string.sub(gist_id, 1, 8))
            end
        end

        local dest_dir = plugins_dir() .. "/" .. name
        if klua.file_exists(dest_dir .. "/app.lua") and not flags.force then
            klua.error("plugin '" .. name .. "' already exists (use --force to overwrite)")
            return 1
        end
        klua.mkdir(dest_dir)
        local app_path = dest_dir .. "/app.lua"
        if not klua.write_file(app_path, body) then
            klua.error("plugin: could not write " .. app_path)
            return 1
        end
        local digest = klua.sha256(app_path)
        local plugins = load_plugins_conf()
        plugins[name] = {
            enabled = true,
            source = resolved,
            sha256 = digest,
            id = gist_id,
        }
        if not save_plugins_conf(plugins) then
            return 1
        end
        local id_info = gist_id and ("  id:" .. string.sub(gist_id, 1, 8)) or ""
        klua.info("installed plugin " .. name .. " -> " .. dest_dir
            .. " (sha256: " .. string.sub(digest or "", 1, 8) .. ")" .. id_info)
        return 0
    end

    klua.error("usage: klua plugin <i|import|list|rm|check|runtime> [args...]")
    return 1
end

load_plugins()
