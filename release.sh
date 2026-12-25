#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# klua release / version-bump helper script
#
# Usage:
#   ./scripts/release.sh <version> [options]
#
# Examples:
#   ./scripts/release.sh 1.0.3             # bump, build, test, commit, tag, push
#   ./scripts/release.sh 1.0.3 --no-tag    # bump, build, test, commit (no tag/push)
#   ./scripts/release.sh 1.0.3 --update    # alias for --no-tag
#   ./scripts/release.sh 1.0.3 --no-push   # commit & create tag locally, do not push
#   ./scripts/release.sh 1.0.3 --dry-run   # preview actions without changing files
# ---------------------------------------------------------------------------

NEW_VER=""
DO_TAG=1
DO_PUSH=1
DO_COMMIT=1
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: ./scripts/release.sh <version> [options]

Options:
  --no-tag, --update   Update versions, build, verify (skip git tag & push)
  --no-push            Commit and tag locally, do not push to origin
  --no-commit          Only update files, build, and verify
  --dry-run            Show what would be done without modifying files
  -h, --help           Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-tag|--update)
            DO_TAG=0
            DO_PUSH=0
            shift
            ;;
        --no-push)
            DO_PUSH=0
            shift
            ;;
        --no-commit)
            DO_COMMIT=0
            DO_TAG=0
            DO_PUSH=0
            shift
            ;;
        --dry-run)
            DRY_RUN=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "error: unknown option '$1'" >&2
            usage >&2
            exit 1
            ;;
        *)
            if [[ -n "$NEW_VER" ]]; then
                echo "error: unexpected extra argument '$1'" >&2
                exit 1
            fi
            NEW_VER="${1#v}"
            shift
            ;;
    esac
done

if [[ -z "$NEW_VER" ]]; then
    usage >&2
    exit 1
fi

if ! [[ "$NEW_VER" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: version must match X.Y.Z (got: $NEW_VER)" >&2
    exit 1
fi
TAG="v${NEW_VER}"

# Ensure we are at repo root
if [[ ! -f CMakeLists.txt ]]; then
    echo "error: run this script from the repository root" >&2
    exit 1
fi

# Check tag conflict only when we actually plan to create a tag
if [[ $DO_TAG -eq 1 ]] && git rev-parse "$TAG" >/dev/null 2>&1; then
    echo "error: git tag '$TAG' already exists" >&2
    exit 1
fi

echo "==> Target version: ${NEW_VER} (tag=${DO_TAG}, commit=${DO_COMMIT}, push=${DO_PUSH}, dry_run=${DRY_RUN})"

if [[ $DRY_RUN -eq 1 ]]; then
    echo "[dry-run] would update CMakeLists.txt -> ${NEW_VER}"
    echo "[dry-run] would update tests/test_*.sh -> klua ${NEW_VER}"
    echo "[dry-run] would run: cmake --build build -j 4"
    echo "[dry-run] would run: ./build/klua --version"
    if [[ $DO_COMMIT -eq 1 ]]; then
        echo "[dry-run] would commit CMakeLists.txt and tests/"
    fi
    if [[ $DO_TAG -eq 1 ]]; then
        echo "[dry-run] would create tag ${TAG}"
    fi
    if [[ $DO_PUSH -eq 1 ]]; then
        echo "[dry-run] would push HEAD and ${TAG} to origin"
    fi
    exit 0
fi

# 1. Update CMakeLists.txt project version
if grep -Eq 'project\(klua VERSION [0-9]+\.[0-9]+\.[0-9]+' CMakeLists.txt; then
    sed -i -E "s/(project\(klua VERSION )[0-9]+\.[0-9]+\.[0-9]+/\1${NEW_VER}/" CMakeLists.txt
    echo "ok:   updated CMakeLists.txt -> ${NEW_VER}"
else
    echo "warn: could not find 'project(klua VERSION ...)' in CMakeLists.txt"
fi

# 2. Update hardcoded version strings in tests/
if ls tests/test_*.sh >/dev/null 2>&1; then
    sed -i -E "s/klua [0-9]+\.[0-9]+\.[0-9]+/klua ${NEW_VER}/g" tests/test_*.sh
    echo "ok:   updated tests/test_*.sh -> klua ${NEW_VER}"
fi

# 3. Rebuild
echo "==> Building klua..."
cmake --build build -j 4

# 4. Run quick version verification
echo "==> Verifying binary version..."
./build/klua --version

# 5. Show git status summary
echo ""
echo "==> Changed files:"
git status -s
echo ""

if [[ $DO_COMMIT -eq 0 ]]; then
    echo "done: files updated and built (skipped commit/tag/push)."
    exit 0
fi

PROMPT="Commit"
if [[ $DO_TAG -eq 1 ]]; then
    PROMPT="${PROMPT}, tag '${TAG}'"
fi
if [[ $DO_PUSH -eq 1 ]]; then
    PROMPT="${PROMPT}, and push to origin"
fi
read -r -p "${PROMPT}? [y/N] " ans
if [[ ! "$ans" =~ ^[Yy]$ ]]; then
    echo "aborted before commit/tag/push (files remain modified locally)."
    exit 0
fi

git add CMakeLists.txt tests/
if [[ $DO_TAG -eq 1 ]]; then
    git commit -m "chore: release ${TAG}"
    git tag -a "$TAG" -m "Release ${TAG}"
else
    git commit -m "chore: bump version to ${NEW_VER}"
fi

if [[ $DO_PUSH -eq 1 ]]; then
    git push origin HEAD
    if [[ $DO_TAG -eq 1 ]]; then
        git push origin "$TAG"
    fi
    echo "==> Release ${TAG} pushed successfully!"
else
    echo "==> Done locally (no push)."
fi