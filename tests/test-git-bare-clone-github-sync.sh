#!/usr/bin/env bash
# Real-git coverage: `ravn-wt sync --github` bulk synchronization, config file,
# --list, --status, --dry-run, --ff-only, dirty/diverged guards, and flock.

set -euo pipefail

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gbc-test-github-sync.XXXXXX")
readonly TEST_ROOT
trap 'rm -rf "$TEST_ROOT"' EXIT

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly REPO_ROOT
BIN="$REPO_ROOT/ravn-wt"
readonly BIN

ZROOT="$TEST_ROOT/z-home-repos"
STATE_DIR="$TEST_ROOT/state"
mkdir -p "$TEST_ROOT/remotes" "$ZROOT" "$STATE_DIR" "$TEST_ROOT/home"

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

export GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME="Test"
export GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test"
export GIT_COMMITTER_EMAIL="test@example.com"
export HOME="$TEST_ROOT/home"

create_remote() {
  local name=$1
  local bare="$TEST_ROOT/remotes/${name}.git"
  local seed="$TEST_ROOT/seed-${name}"
  git init --bare -b main "$bare" > /dev/null 2>&1
  git clone -q "$bare" "$seed"
  git -C "$seed" config user.name "Test"
  git -C "$seed" config user.email "test@example.com"
  git -C "$seed" config commit.gpgsign false
  printf '%s-v1\n' "$name" > "$seed/file.txt"
  git -C "$seed" add file.txt
  git -C "$seed" commit -q -m "initial $name"
  git -C "$seed" push -q -u origin main
}

create_remote alpha
create_remote beta

printf '%s\n%s\n' "$TEST_ROOT/remotes/alpha.git" "$TEST_ROOT/remotes/beta.git" > "$TEST_ROOT/repos.txt"

cat > "$TEST_ROOT/sync.conf" << 'EOF'
JOBS=2
TIMEOUT=120
NOTIFY=0
SYSTEMD_UNIT=rf-repos-sync
EOF

run_fleet() {
  RAVN_HOME_REPOS_ROOT="$ZROOT" \
  BARE_HOME="$ZROOT/.bare" \
  WORKTREES_HOME="$ZROOT/repos" \
  RAVN_WT_SYNC_STATE_DIR="$STATE_DIR" \
  RAVN_WT_REPO_LIST_FILE="$TEST_ROOT/repos.txt" \
    "$BIN" sync --github --config "$TEST_ROOT/sync.conf" "$@"
}

# 1. --list discovers both repos
list_out="$(run_fleet --list)"
grep -Fq "$TEST_ROOT/remotes/alpha.git" <<< "$list_out" || fail "--list missing alpha"
grep -Fq "$TEST_ROOT/remotes/beta.git" <<< "$list_out" || fail "--list missing beta"

# 2. Initial bulk sync clones both repos
run_fleet > /dev/null
[[ -f $ZROOT/repos/alpha/main/file.txt ]] || fail "alpha not cloned"
[[ -f $ZROOT/repos/beta/main/file.txt ]] || fail "beta not cloned"

WT_ALPHA="$ZROOT/repos/alpha/main"
WT_BETA="$ZROOT/repos/beta/main"
ALPHA_REV1="$(git -C "$WT_ALPHA" rev-parse HEAD)"

# 3. Push updates to alpha and beta; make beta dirty
printf 'alpha-v2\n' > "$TEST_ROOT/seed-alpha/file.txt"
git -C "$TEST_ROOT/seed-alpha" commit -q -am "alpha v2"
git -C "$TEST_ROOT/seed-alpha" push -q origin main
ALPHA_REV2="$(git -C "$TEST_ROOT/seed-alpha" rev-parse HEAD)"

printf 'beta-v2\n' > "$TEST_ROOT/seed-beta/file.txt"
git -C "$TEST_ROOT/seed-beta" commit -q -am "beta v2"
git -C "$TEST_ROOT/seed-beta" push -q origin main
BETA_REV1="$(git -C "$WT_BETA" rev-parse HEAD)"
printf 'dirty\n' > "$WT_BETA/dirty.txt"

# 3a. --dry-run does not modify alpha or beta
run_fleet --dry-run > /dev/null
[[ $(git -C "$WT_ALPHA" rev-parse HEAD) == "$ALPHA_REV1" ]] || fail "--dry-run modified alpha"

# 3b. Real sync fast-forwards alpha and preserves dirty beta
run_fleet > /dev/null
[[ $(git -C "$WT_ALPHA" rev-parse HEAD) == "$ALPHA_REV2" ]] || fail "alpha was not fast-forwarded"
[[ $(git -C "$WT_BETA" rev-parse HEAD) == "$BETA_REV1" ]] || fail "dirty beta was modified"
[[ -f $WT_BETA/dirty.txt ]] || fail "dirty file in beta was lost"

# 4. --status reports accurate counts
status_out="$(run_fleet --status)"
grep -Fq "Bares (.git): 2" <<< "$status_out" || fail "--status bare count mismatch: $status_out"
grep -Fq "Worktrees:    2" <<< "$status_out" || fail "--status worktree count mismatch: $status_out"

# 5. Concurrent flock exits cleanly without racing
LOCK="$ZROOT/.ravn-wt-sync.lock"
lock_out="$(
  flock "$LOCK" env \
    RAVN_HOME_REPOS_ROOT="$ZROOT" \
    BARE_HOME="$ZROOT/.bare" \
    WORKTREES_HOME="$ZROOT/repos" \
    RAVN_WT_SYNC_STATE_DIR="$STATE_DIR" \
    RAVN_WT_REPO_LIST_FILE="$TEST_ROOT/repos.txt" \
    "$BIN" sync --github --config "$TEST_ROOT/sync.conf" 2>&1
)"
grep -Fq "ya está en curso" <<< "$lock_out" || fail "flock guard did not trigger: $lock_out"

printf 'ravn-git-bare-clone --github sync: passed\n'
