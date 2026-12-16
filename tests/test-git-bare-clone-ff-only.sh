#!/usr/bin/env bash
# Real-git coverage: `ravn-wt sync --ff-only` fast-forwards clean worktrees
# with a backup ref, supports --dry-run, and leaves dirty/diverged worktrees intact.

set -euo pipefail

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gbc-test-ff-only.XXXXXX")
readonly TEST_ROOT
trap 'rm -rf "$TEST_ROOT"' EXIT

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
BIN="$REPO_ROOT/ravn-wt"
readonly BIN

ORIGIN="$TEST_ROOT/origin.git"
BARE_HOME="$TEST_ROOT/bare"
WORK_HOME="$TEST_ROOT/work"
SEED="$TEST_ROOT/seed"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

export GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME="Test"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test"
export GIT_COMMITTER_EMAIL="test@example.com"
export BARE_HOME WORKTREES_HOME="$WORK_HOME"
export HOME="$TEST_ROOT/home"
mkdir -p "$HOME"

git init --bare -b main "$ORIGIN" > /dev/null 2>&1
git clone -q "$ORIGIN" "$SEED"
git -C "$SEED" config user.name "Test"
git -C "$SEED" config user.email "test@example.com"
git -C "$SEED" config commit.gpgsign false
printf 'v1\n' > "$SEED/file.txt"
git -C "$SEED" add file.txt
git -C "$SEED" commit -q -m "v1"
git -C "$SEED" push -q -u origin main

"$BIN" clone "$ORIGIN" > /dev/null
WT="$WORK_HOME/origin/main"
REV1="$(git -C "$WT" rev-parse HEAD)"

# Push v2 to origin
printf 'v2\n' > "$SEED/file.txt"
git -C "$SEED" commit -q -am "v2"
git -C "$SEED" push -q origin main
REV2="$(git -C "$SEED" rev-parse HEAD)"

# 1. --dry-run must not mutate HEAD
"$BIN" sync --ff-only --dry-run "$ORIGIN" > /dev/null
[[ $(git -C "$WT" rev-parse HEAD) == "$REV1" ]] || fail "--dry-run modified HEAD"

# 2. Real --ff-only fast-forwards to REV2 and writes backup ref pointing to REV1
"$BIN" sync --ff-only "$ORIGIN" > /dev/null
[[ $(git -C "$WT" rev-parse HEAD) == "$REV2" ]] || fail "--ff-only did not advance HEAD to REV2"
git --git-dir="$BARE_HOME/origin.git" for-each-ref refs/ravn-wt/backup/main/ | grep -q "$REV1" ||
  fail "missing backup ref for REV1"

# 3. Dirty worktree must be skipped intact
printf 'v3\n' > "$SEED/file.txt"
git -C "$SEED" commit -q -am "v3"
git -C "$SEED" push -q origin main
printf 'untracked\n' > "$WT/dirty.txt"

"$BIN" sync --ff-only "$ORIGIN" > /dev/null
[[ $(git -C "$WT" rev-parse HEAD) == "$REV2" ]] || fail "dirty worktree HEAD was modified"
[[ -f $WT/dirty.txt ]] || fail "dirty untracked file was lost"
rm -f "$WT/dirty.txt"

# 4. Diverged worktree must be skipped intact (never reset --hard)
git -C "$WT" config commit.gpgsign false
printf 'local\n' > "$WT/local.txt"
git -C "$WT" add local.txt
git -C "$WT" commit -q -m "local commit"
LOCAL_REV="$(git -C "$WT" rev-parse HEAD)"

"$BIN" sync --ff-only "$ORIGIN" > /dev/null
[[ $(git -C "$WT" rev-parse HEAD) == "$LOCAL_REV" ]] || fail "diverged worktree HEAD was modified"

printf 'ravn-git-bare-clone --ff-only: passed\n'
