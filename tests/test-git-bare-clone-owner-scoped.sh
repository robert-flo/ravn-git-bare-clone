#!/usr/bin/env bash
# Real-git coverage: when the flat bare name is already taken by another owner,
# ravn-wt clone namespaces bare/worktrees under <owner>/ instead of aborting.

set -euo pipefail

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gbc-test-owner-scoped.XXXXXX")
readonly TEST_ROOT
trap 'rm -rf "$TEST_ROOT"' EXIT

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
BIN="$REPO_ROOT/ravn-wt"
readonly BIN

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

export GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME="Test"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test"
export GIT_COMMITTER_EMAIL="test@example.com"

seed_origin() {
  local origin=$1
  local seed=$2

  git init --bare "$origin" > /dev/null
  git clone "$origin" "$seed" > /dev/null 2>&1
  git -C "$seed" config user.email "test@example.com"
  git -C "$seed" config user.name "Test"
  git -C "$seed" config commit.gpgsign false
  printf 'master\n' > "$seed/README"
  git -C "$seed" add README
  git -C "$seed" commit -m "init" > /dev/null
  git -C "$seed" branch -M master
  git -C "$seed" push -u origin master > /dev/null 2>&1
}

CASE="$TEST_ROOT/case"
mkdir -p "$CASE/home" "$CASE/bin" "$CASE/bare" "$CASE/work"

# Offline gh: the scoped path must not need gh.
printf '#!/usr/bin/env bash\nexit 127\n' > "$CASE/bin/gh"
chmod +x "$CASE/bin/gh"

ORIGIN="$CASE/acme-repo.git"
seed_origin "$ORIGIN" "$CASE/seed"

# Flat name occupied by a different owner.
git clone --bare "$ORIGIN" "$CASE/bare/repo.git" > /dev/null 2>&1
git --git-dir="$CASE/bare/repo.git" remote set-url origin "git@github.com:other-owner/repo.git"

export BARE_HOME="$CASE/bare" WORKTREES_HOME="$CASE/work" HOME="$CASE/home"
export PATH="$CASE/bin:/usr/bin:/bin"

# Keep the GitHub identity (acme/repo) but move bytes from the local origin.
export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="url.${ORIGIN}.insteadOf"
export GIT_CONFIG_VALUE_0="git@github.com:acme/repo.git"

"$BIN" clone acme/repo > "$CASE/first.out" 2> "$CASE/first.err" ||
  fail "scoped clone should exit 0; stderr=$(tr '\n' ' ' < "$CASE/first.err")"

SCOPED_BARE="$BARE_HOME/acme/repo.git"
SCOPED_WT="$WORKTREES_HOME/acme/repo"
[[ -d $SCOPED_BARE ]] || fail "bare not at owner-scoped path $SCOPED_BARE"
[[ -d $SCOPED_WT/master ]] || fail "master worktree not at owner-scoped path"
[[ -d $BARE_HOME/repo.git ]] || fail "flat bare disappeared"
FLAT_ID="$(git --git-dir="$BARE_HOME/repo.git" config --get remote.origin.url)"
[[ $FLAT_ID == "git@github.com:other-owner/repo.git" ]] ||
  fail "flat bare was modified (origin=$FLAT_ID)"
grep -q 'por dueño' "$CASE/first.out" || fail "expected owner-scoped warning"
git -C "$SCOPED_WT/master" rev-parse HEAD > /dev/null || fail "scoped worktree not usable"

"$BIN" clone acme/repo > "$CASE/second.out" 2> "$CASE/second.err" ||
  fail "second scoped clone should exit 0; stderr=$(tr '\n' ' ' < "$CASE/second.err")"
grep -Eiq 'No new worktrees needed|Already present' "$CASE/second.out" ||
  fail "second scoped clone should be idempotent"

# ── Case 2: existing nested bare is reused, not treated as a rename ──────────
CASE2="$TEST_ROOT/nested"
mkdir -p "$CASE2/home" "$CASE2/bare/acme" "$CASE2/work"
export BARE_HOME="$CASE2/bare" WORKTREES_HOME="$CASE2/work" HOME="$CASE2/home"
export PATH="$CASE/bin:/usr/bin:/bin"

git clone --bare "$ORIGIN" "$CASE2/bare/acme/repo.git" > /dev/null 2>&1
git --git-dir="$CASE2/bare/acme/repo.git" remote set-url origin "git@github.com:acme/repo.git"

"$BIN" clone acme/repo > "$CASE2/out" 2> "$CASE2/err" ||
  fail "nested reuse should exit 0; stderr=$(tr '\n' ' ' < "$CASE2/err")"
[[ ! -e $BARE_HOME/repo.git ]] || fail "nested reuse must not create a flat duplicate"
[[ -d $WORKTREES_HOME/acme/repo/master ]] || fail "worktrees not derived from nested bare path"
grep -q 'anidado' "$CASE2/out" || fail "expected nested-reuse message"

printf 'ravn-git-bare-clone owner-scoped paths: passed\n'
