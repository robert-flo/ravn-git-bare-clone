#!/usr/bin/env bash
# Real-git coverage: ravn-wt clone heals a stale worktrees-root .git when the
# expected bare already exists, the pointed-to bare is missing, and children
# already use the new bare (half-migrated rename layout).

set -euo pipefail

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gbc-test-heal-stale-root.XXXXXX")
readonly TEST_ROOT
trap 'rm -rf "$TEST_ROOT"' EXIT

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
BIN="$REPO_ROOT/ravn-wt"
readonly BIN

ORIGIN="$TEST_ROOT/new-repo.git"
readonly ORIGIN
BARE_HOME="$TEST_ROOT/bare"
readonly BARE_HOME
WORK_HOME="$TEST_ROOT/work"
readonly WORK_HOME
SEED="$TEST_ROOT/seed"
readonly SEED

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

# Isolate git environment from developer global configs (e.g. gpg/ssh signing)
export GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME="Test"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test"
export GIT_COMMITTER_EMAIL="test@example.com"

git init --bare "$ORIGIN" > /dev/null
git clone "$ORIGIN" "$SEED" > /dev/null 2>&1
git -C "$SEED" config user.email "test@example.com"
git -C "$SEED" config user.name "Test"
git -C "$SEED" config commit.gpgsign false
printf 'master\n' > "$SEED/README"
git -C "$SEED" add README
git -C "$SEED" commit -m "init on master" > /dev/null
git -C "$SEED" branch -M master
git -C "$SEED" push -u origin master > /dev/null 2>&1

export BARE_HOME WORKTREES_HOME="$WORK_HOME"
export HOME="$TEST_ROOT/home"
mkdir -p "$HOME"

"$BIN" "$ORIGIN" > "$TEST_ROOT/first.out"

REPO_NAME="new-repo"
BARE_DIR="$(realpath "$BARE_HOME/$REPO_NAME.git")"
WORKTREES_DIR="$(realpath "$WORK_HOME/$REPO_NAME")"
EXPECTED="gitdir: $BARE_DIR"
OLD_BARE="$BARE_HOME/old-repo.git"
STALE="gitdir: $(realpath -m -- "$OLD_BARE")"

[[ -d $BARE_DIR ]] || fail "bare not created under $BARE_HOME"
[[ -d $WORKTREES_DIR/master ]] || fail "master worktree not created"
[[ $(< "$WORKTREES_DIR/.git") == "$EXPECTED" ]] ||
  fail "worktrees root .git does not point to expected bare after first clone"
[[ $(< "$WORKTREES_DIR/master/.git") == "gitdir: $BARE_DIR/worktrees/master" ]] ||
  fail "child worktree does not point into the new bare"
[[ ! -e $OLD_BARE ]] || fail "old bare path must not exist before corruption"

# Half-migrated rename: root still names the missing old bare; children stay on new
printf '%s\n' "$STALE" > "$WORKTREES_DIR/.git"
[[ $(< "$WORKTREES_DIR/.git") == "$STALE" ]] || fail "failed to plant stale root .git"

set +e
"$BIN" clone "$ORIGIN" > "$TEST_ROOT/heal.out" 2> "$TEST_ROOT/heal.err"
heal_rc=$?
set -e
cat "$TEST_ROOT/heal.err" >> "$TEST_ROOT/heal.out" || true

[[ $heal_rc -eq 0 ]] ||
  fail "clone with stale root .git must exit 0, got $heal_rc; output: $(cat "$TEST_ROOT/heal.out")"
[[ $(< "$WORKTREES_DIR/.git") == "$EXPECTED" ]] ||
  fail "worktrees root .git was not healed to expected bare"
[[ -d $WORKTREES_DIR/master ]] || fail "master worktree lost after heal"
[[ $(< "$WORKTREES_DIR/master/.git") == "gitdir: $BARE_DIR/worktrees/master" ]] ||
  fail "child worktree pointer rewritten unexpectedly"

# Idempotent: second clone after heal keeps worktrees and reports already present
"$BIN" "$ORIGIN" > "$TEST_ROOT/second.out"
[[ -d $WORKTREES_DIR/master ]] || fail "master worktree lost after second clone"
[[ $(< "$WORKTREES_DIR/.git") == "$EXPECTED" ]] ||
  fail "worktrees root .git drifted after second clone"
grep -Eiq 'No new worktrees needed|Already present' "$TEST_ROOT/second.out" ||
  fail "second clone should report no new worktrees needed"

printf 'ravn-git-bare-clone heal stale worktrees-root .git: passed\n'
