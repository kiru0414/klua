#!/usr/bin/env bash
# Milestone 4+ end-to-end tests for klua.
#
# Usage: bash tests/test_milestone4.sh
#
# Everything runs against a private HOME and a local HTTP server. No real
# package manager, network, systemctl or launchctl command is used.

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KLUA="$ROOT/build/klua"

if [ ! -x "$KLUA" ]; then
    echo "error: $KLUA not found; build first (cmake --build build)" >&2
    exit 1
fi

SANDBOX="$(mktemp -d)"
export HOME="$SANDBOX/home"
mkdir -p "$HOME"
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_CACHE_HOME

OUT="$SANDBOX/out.txt"
pass=0
fail=0

check() { # <name> <expected-exit> <actual-exit>
    if [ "$2" -eq "$3" ]; then
        echo "ok:   $1"
        pass=$((pass + 1))
    else
        echo "FAIL: $1 (expected exit $2, got $3)"
        fail=$((fail + 1))
    fi
}

expect_output() { # <name> <pattern>
    if grep -q -- "$2" "$OUT"; then
        echo "ok:   $1"
        pass=$((pass + 1))
    else
        echo "FAIL: $1 (missing pattern: $2)"
        fail=$((fail + 1))
    fi
}

reject_output() { # <name> <pattern>
    if grep -q -- "$2" "$OUT"; then
        echo "FAIL: $1 (unexpected pattern: $2)"
        fail=$((fail + 1))
    else
        echo "ok:   $1"
        pass=$((pass + 1))
    fi
}

run() { "$KLUA" "$@" >"$OUT" 2>&1; }

run_home() { # <home> <args...>
    local home="$1"
    shift
    HOME="$home" "$KLUA" "$@" >"$OUT" 2>&1
}

fake_package() { # <target> <version> [binary-name]
    local target="$1"
    local version="$2"
    local binary="${3:-$(basename "$target")}"
    local provider="${target%%:*}"
    local rest="${target#*:}"
    local dir="$HOME/.local/share/klua/store/$provider/$rest/$version"
    mkdir -p "$dir"
    printf '#!/bin/sh\necho "%s"\n' "$binary" > "$dir/$binary"
    chmod +x "$dir/$binary"
    echo "$dir"
}

# --- local HTTP server (OSV POST + self-update release metadata) -------------
PORT=8131
SRV="$SANDBOX/srv"
OSV_LOG="$SANDBOX/osv.log"
mkdir -p "$SRV/files" "$SRV/api/repos/kiru0414/klua/releases" \
         "$SRV/raw/testuser/goodrepo/HEAD" "$SRV/raw/testuser/badrepo/HEAD"

cat > "$SANDBOX/server.py" <<'PY'
import http.server
import os
import sys

root = sys.argv[1]
port = int(sys.argv[2])
osv_log = sys.argv[3]

class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=root, **kwargs)

    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != "/osv/v1/querybatch":
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        with open(osv_log, "wb") as handle:
            handle.write(body)
        data = (b'{"responses":[{"vulns":[{"id":"CVE-2099-0001",'
                b'"summary":"test vulnerability"}]}]}')
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
server.serve_forever()
PY

python3 "$SANDBOX/server.py" "$SRV" "$PORT" "$OSV_LOG" >/dev/null 2>&1 &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null; rm -rf "$SANDBOX"' EXIT

ready=0
for _ in $(seq 1 50); do
    if curl -fsS "http://127.0.0.1:$PORT/" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 0.1
done
if [ "$ready" -ne 1 ]; then
    echo "error: local server did not start" >&2
    exit 1
fi

# --- help coverage ------------------------------------------------------------
run --help
check "--help exits 0" 0 $?
for command in completion hook env pin unpin rollback autoremove self-update \
               export import services audit; do
    expect_output "help lists $command" "$command"
done

# --- non-English guardrail ----------------------------------------------------
run add 'パッケージ'
check "non-English add exits 0 (skipped)" 0 $?
expect_output "exact guardrail warning" \
    "Warning: skipping 'パッケージ' due to non-English or unexpected format. Use --force to override."
if [ -f "$HOME/.config/klua/packages.yaml" ] && grep -q 'パッケージ' "$HOME/.config/klua/packages.yaml"; then
    echo "FAIL: non-English target was written to packages.yaml"
    fail=$((fail + 1))
else
    echo "ok:   non-English target was not written"
    pass=$((pass + 1))
fi

# --- blocking flock -----------------------------------------------------------
mkdir -p "$HOME/.cache/klua"
if command -v flock >/dev/null 2>&1; then
    ( flock -x "$HOME/.cache/klua/klua.lock" -c 'sleep 1' ) &
    holder=$!
    sleep 0.2
    run add gh:test/lockpkg
    check "locked add exits 0" 0 $?
    expect_output "waiting for lock is reported" "Waiting for lock..."
    wait "$holder"
else
    echo "skip: flock is not installed"
fi

# --- pins and rollback --------------------------------------------------------
fake_package gh:test/tool 1.0.0 tool >/dev/null
run add gh:test/keep
check "add before pin exits 0" 0 $?
run pin gh:test/tool 1.0.0
check "pin exits 0" 0 $?
expect_output "pin is reported" "pinned gh:test/tool -> 1.0.0"
grep -q 'pin: true' "$HOME/.config/klua/packages.yaml"
check "pin is stored in packages.yaml" 0 $?
run add gh:test/temp
check "add before rollback exits 0" 0 $?
run rollback --yes
check "rollback exits 0" 0 $?
expect_output "rollback restores snapshot" "rollback complete"
grep -q 'gh:test/temp' "$HOME/.config/klua/packages.yaml"
if [ $? -eq 0 ]; then
    echo "FAIL: rollback did not remove the later package"
    fail=$((fail + 1))
else
    echo "ok:   rollback restored the earlier package list"
    pass=$((pass + 1))
fi
run unpin gh:test/tool
check "unpin exits 0" 0 $?
if grep -q 'pin: true' "$HOME/.config/klua/packages.yaml"; then
    echo "FAIL: unpin left a pin behind"
    fail=$((fail + 1))
else
    echo "ok:   unpin removed the pin"
    pass=$((pass + 1))
fi

# --- completion, hook and project env ----------------------------------------
PROJECT="$SANDBOX/project"
mkdir -p "$PROJECT"
printf 'gh:test/tool@1.0.0\n' > "$PROJECT/.klua-version"
cat > "$PROJECT/klua.yaml" <<'EOF'
env:
  TOOL_HOME: "${KLUA_PKG_DIR}"
  TOOL_EXTRA: "~/tool-extra"
EOF
(
    cd "$PROJECT" || exit 1
    SHELL=/bin/bash "$KLUA" env >"$OUT" 2>&1
)
check "env exits 0" 0 $?
expect_output "env exports KLUA_PKG_DIR expansion" "export TOOL_HOME='$HOME/.local/share/klua/store/gh/test/tool/1.0.0'"
expect_output "env expands ~" "export TOOL_EXTRA='$HOME/tool-extra'"
run completion bash
check "completion exits 0" 0 $?
expect_output "completion defines function" "_klua_completion"
expect_output "completion includes installed package" "gh:test/tool"
run hook zsh
check "hook exits 0" 0 $?
expect_output "zsh hook uses add-zsh-hook" "add-zsh-hook"

# --- lifecycle hooks on remove ------------------------------------------------
HOOK_DIR="$(fake_package gh:test/hookpkg 1.0.0 hookpkg)"
cat > "$HOOK_DIR/.klua-manifest.yaml" <<'EOF'
hooks:
  pre_remove: printf pre > "$HOME/pre-marker"
  post_remove: printf post > "$HOME/post-marker"
EOF
rm -f "$HOME/pre-marker" "$HOME/post-marker"
run remove --yes gh:test/hookpkg
check "remove with lifecycle exits 0" 0 $?
expect_output "pre_remove hook ran" "pre_remove:"
expect_output "post_remove hook ran" "post_remove:"
[ -f "$HOME/pre-marker" ] && [ -f "$HOME/post-marker" ]
check "lifecycle markers were written" 0 $?

# --- Lua dependency resolver (injected versions; no network) ------------------
cat > "$HOME/.config/klua/init.lua" <<'EOF'
local result, err = klua.dependencies.resolve({
    depends = {
        { target = "gh:test/a", constraint = "^1.0.0", depends = {
            { target = "gh:test/b", constraint = ">=2.0.0" },
        } },
        { target = "gh:test/c", constraint = "^3.0.0" },
    },
}, {
    versions = {
        ["gh:test/a"] = { "1.0.0", "1.2.0", "2.0.0" },
        ["gh:test/b"] = { "2.0.0", "2.1.0" },
        ["gh:test/c"] = { "3.0.0", "3.1.0" },
    },
})
local path = klua.env("HOME") .. "/resolve.txt"
if result then
    klua.write_file(path, table.concat(result.order, ",") .. "\n"
        .. tostring(result.selected["gh:test/a"]) .. ","
        .. tostring(result.selected["gh:test/b"]) .. ","
        .. tostring(result.selected["gh:test/c"]) .. "\n")
else
    klua.write_file(path, "ERR:" .. tostring(err) .. "\n")
end

local cycle, cycle_err = klua.dependencies.resolve({
    depends = {
        { target = "gh:test/a", depends = {
            { target = "gh:test/b", depends = {
                { target = "gh:test/a" },
            } },
        } },
    },
}, { versions = { ["gh:test/a"] = { "1.0.0" }, ["gh:test/b"] = { "1.0.0" } } })
local cycle_path = klua.env("HOME") .. "/cycle.txt"
klua.write_file(cycle_path, cycle and "NO_CYCLE" or tostring(cycle_err))
EOF
run list
check "resolver init.lua loads" 0 $?
grep -q '^gh:test/b,gh:test/a,gh:test/c$' "$HOME/resolve.txt"
check "topological order places dependencies first" 0 $?
grep -q '1.2.0,2.1.0,3.1.0' "$HOME/resolve.txt"
check "greedy resolver selects compatible newest versions" 0 $?
grep -q 'cycle' "$HOME/cycle.txt"
check "dependency cycle is detected" 0 $?
rm -f "$HOME/.config/klua/init.lua"

# --- services (stubbed systemctl) --------------------------------------------
SERVICE_DIR="$(fake_package gh:test/svc 1.0.0 svc)"
cat > "$SERVICE_DIR/.klua-manifest.yaml" <<'EOF'
services:
  - name: svc
    exec: "${KLUA_PKG_DIR}/svc"
    description: test service
EOF
mkdir -p "$SANDBOX/stubbin"
cat > "$SANDBOX/stubbin/systemctl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$HOME/systemctl.log"
exit 0
EOF
chmod +x "$SANDBOX/stubbin/systemctl"
PATH="$SANDBOX/stubbin:$PATH" "$KLUA" services enable gh:test/svc --yes >"$OUT" 2>&1
check "services enable exits 0" 0 $?
expect_output "services enable is reported" "enable gh:test/svc svc"
[ -f "$HOME/.config/systemd/user/klua-gh-test-svc-svc.service" ]
check "systemd user unit was generated" 0 $?
grep -q 'enable' "$HOME/systemctl.log"
check "systemctl was invoked" 0 $?
run services list
check "services list exits 0" 0 $?
expect_output "services list shows declaration" "gh:test/svc svc"

# --- OSV audit ----------------------------------------------------------------
cat > "$HOME/.config/klua/init.lua" <<EOF
klua.osv_api = "http://127.0.0.1:$PORT/osv/v1"
EOF
run audit gh:test/tool
check "audit exits 0" 0 $?
expect_output "audit reports OSV vulnerability" "CVE-2099-0001"
expect_output "audit summary counts records" "1 vulnerability record(s)"
grep -q 'test/tool' "$OSV_LOG"
check "audit sent the package name" 0 $?
grep -q '1.0.0' "$OSV_LOG"
check "audit sent the package version" 0 $?
rm -f "$HOME/.config/klua/init.lua"

# --- export / import ----------------------------------------------------------
mkdir -p "$HOME/.local/bin"
ln -sfn "$HOME/.local/share/klua/store/gh/test/tool/1.0.0/tool" "$HOME/.local/bin/tool"
BUNDLE="$SANDBOX/bundle.tar.gz"
run export "$BUNDLE" --force
check "export exits 0" 0 $?
expect_output "export reports payloads" "exported"
[ -f "$BUNDLE" ]
check "bundle was created" 0 $?

OTHER="$SANDBOX/other-home"
mkdir -p "$OTHER"
run_home "$OTHER" import "$BUNDLE"
check "import exits 0" 0 $?
expect_output "import reports restored files" "imported"
[ -f "$OTHER/.local/share/klua/store/gh/test/tool/1.0.0/tool" ]
check "import restored the store payload" 0 $?
[ -L "$OTHER/.local/bin/tool" ]
check "import recreated the bin symlink" 0 $?

TAMPER="$SANDBOX/tamper"
mkdir -p "$TAMPER"
tar -xzf "$BUNDLE" -C "$TAMPER"
printf '\n# tampered\n' >> "$TAMPER/manifest.yaml"
tar -czf "$SANDBOX/tampered.tar.gz" -C "$TAMPER" .
run_home "$OTHER" import "$SANDBOX/tampered.tar.gz"
check "tampered bundle is rejected" 1 $?
expect_output "tampered bundle reports checksum failure" "SHA-256 mismatch"

# --- self-update dry-run ------------------------------------------------------
printf '#!/bin/sh\necho future-klua\n' > "$SANDBOX/klua"
chmod +x "$SANDBOX/klua"
tar -czf "$SRV/files/klua-linux-x86_64.tar.gz" -C "$SANDBOX" klua
sha256sum "$SRV/files/klua-linux-x86_64.tar.gz" | awk '{print $1}' > "$SRV/files/klua-linux-x86_64.tar.gz.sha256"
cat > "$SRV/api/repos/kiru0414/klua/releases/latest" <<EOF
{"tag_name":"v9.9.9","assets":[
  {"name":"klua-linux-x86_64.tar.gz","browser_download_url":"http://127.0.0.1:$PORT/files/klua-linux-x86_64.tar.gz"},
  {"name":"klua-linux-x86_64.tar.gz.sha256","browser_download_url":"http://127.0.0.1:$PORT/files/klua-linux-x86_64.tar.gz.sha256"}
]}
EOF
cat > "$HOME/.config/klua/init.lua" <<EOF
klua.github_api = "http://127.0.0.1:$PORT/api"
klua.github_web = "http://127.0.0.1:$PORT/missing"
EOF
run self-update --dry-run
check "self-update dry-run exits 0" 0 $?
expect_output "self-update plans an atomic replacement" "would replace"
rm -f "$HOME/.config/klua/init.lua"

# --- summary ------------------------------------------------------------------
echo
echo "passed: $pass, failed: $fail"
[ "$fail" -eq 0 ]
