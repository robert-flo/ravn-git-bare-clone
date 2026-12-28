#!/usr/bin/env bash
# Real-git coverage: `ravn-wt sync --github` bulk synchronization, config file,
# --list, --status, --dry-run, --ff-only, dirty/diverged guards, pushed_at
# cache, O(1) ravn.githubId rename migration, shared cooldown, and flock.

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

printf '%s\t1001\t2026-12-16T01:00:00Z\n%s\t1002\t2026-12-16T01:00:00Z\n' \
  "$TEST_ROOT/remotes/alpha.git" "$TEST_ROOT/remotes/beta.git" > "$TEST_ROOT/repos.txt"

cat > "$TEST_ROOT/sync.conf" << 'EOF'
JOBS=2
TIMEOUT=120
NOTIFY=0
COOLDOWN_MINUTES=10
FULL_SWEEP_DAYS=7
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

# 1. --list discovers both repos (plain spec lines)
list_out="$(run_fleet --list)"
grep -Fqx "$TEST_ROOT/remotes/alpha.git" <<< "$list_out" || fail "--list missing alpha"
grep -Fqx "$TEST_ROOT/remotes/beta.git" <<< "$list_out" || fail "--list missing beta"

# 2. Initial bulk sync clones both repos, writes state JSON, and stamps ravn.githubId
run_fleet > /dev/null
[[ -f $ZROOT/repos/alpha/main/file.txt ]] || fail "alpha not cloned"
[[ -f $ZROOT/repos/beta/main/file.txt ]] || fail "beta not cloned"
[[ -f $ZROOT/.ravn-wt-sync.state.json ]] || fail "state JSON not created"
[[ $(git --git-dir="$ZROOT/.bare/alpha.git" config --get ravn.githubId) == "1001" ]] ||
  fail "alpha missing ravn.githubId=1001"
[[ $(git --git-dir="$ZROOT/.bare/beta.git" config --get ravn.githubId) == "1002" ]] ||
  fail "beta missing ravn.githubId=1002"

# 3. Shared cooldown skips immediately without --force
cd_out="$(run_fleet 2>&1)"
grep -Fq "Cooldown compartido activo" <<< "$cd_out" || fail "cooldown did not trigger: $cd_out"

# 4. Incremental pushed_at cache hit (with --cooldown 0): skips both repos
cache_out="$(run_fleet --cooldown 0 2>&1)"
grep -Fq "Caché (sin cambios): 2" <<< "$cache_out" || fail "pushed_at cache hit failed: $cache_out"

WT_ALPHA="$ZROOT/repos/alpha/main"
WT_BETA="$ZROOT/repos/beta/main"
ALPHA_REV1="$(git -C "$WT_ALPHA" rev-parse HEAD)"

# 5. Selective pushed_at invalidation + dirty protection + --dry-run
printf 'alpha-v2\n' > "$TEST_ROOT/seed-alpha/file.txt"
git -C "$TEST_ROOT/seed-alpha" commit -q -am "alpha v2"
git -C "$TEST_ROOT/seed-alpha" push -q origin main
ALPHA_REV2="$(git -C "$TEST_ROOT/seed-alpha" rev-parse HEAD)"

printf 'beta-v2\n' > "$TEST_ROOT/seed-beta/file.txt"
git -C "$TEST_ROOT/seed-beta" commit -q -am "beta v2"
git -C "$TEST_ROOT/seed-beta" push -q origin main
BETA_REV1="$(git -C "$WT_BETA" rev-parse HEAD)"
printf 'dirty\n' > "$WT_BETA/dirty.txt"

# Bump only alpha pushed_at first; beta stays cached
printf '%s\t1001\t2026-12-16T02:00:00Z\n%s\t1002\t2026-12-16T01:00:00Z\n' \
  "$TEST_ROOT/remotes/alpha.git" "$TEST_ROOT/remotes/beta.git" > "$TEST_ROOT/repos.txt"

# 5a. --dry-run does not modify alpha
run_fleet --dry-run > /dev/null
[[ $(git -C "$WT_ALPHA" rev-parse HEAD) == "$ALPHA_REV1" ]] || fail "--dry-run modified alpha"

# 5b. Incremental run fast-forwards alpha and keeps beta in cache
inc_out="$(run_fleet --cooldown 0 2>&1)"
[[ $(git -C "$WT_ALPHA" rev-parse HEAD) == "$ALPHA_REV2" ]] || fail "alpha was not fast-forwarded"
grep -Fq "Caché (sin cambios): 1" <<< "$inc_out" || fail "beta should have stayed cached: $inc_out"

# 5c. --force bypasses cache & cooldown, leaves dirty beta intact
force_out="$(run_fleet --force 2>&1)"
[[ $(git -C "$WT_BETA" rev-parse HEAD) == "$BETA_REV1" ]] || fail "dirty beta was modified"
[[ -f $WT_BETA/dirty.txt ]] || fail "dirty file in beta was lost"
grep -Fq "Sucios: 1" <<< "$force_out" || fail "dirty count missing on --force: $force_out"

# 6. O(1) rename migration via ravn.githubId (no gh API calls)
mv "$TEST_ROOT/remotes/alpha.git" "$TEST_ROOT/remotes/alpha-renamed.git"
git -C "$TEST_ROOT/seed-alpha" remote set-url origin "$TEST_ROOT/remotes/alpha-renamed.git"
printf 'alpha-v3\n' > "$TEST_ROOT/seed-alpha/file.txt"
git -C "$TEST_ROOT/seed-alpha" commit -q -am "alpha v3 after rename"
git -C "$TEST_ROOT/seed-alpha" push -q origin main
ALPHA_REV3="$(git -C "$TEST_ROOT/seed-alpha" rev-parse HEAD)"

printf '%s\t1001\t2026-12-16T03:00:00Z\n%s\t1002\t2026-12-16T01:00:00Z\n' \
  "$TEST_ROOT/remotes/alpha-renamed.git" "$TEST_ROOT/remotes/beta.git" > "$TEST_ROOT/repos.txt"

ren_out="$(run_fleet --cooldown 0 2>&1)"
grep -Fq "Renombrados: 1" <<< "$ren_out" || fail "O(1) rename count missing: $ren_out"
[[ ! -e $ZROOT/.bare/alpha.git && -d $ZROOT/.bare/alpha-renamed.git ]] || fail "bare was not migrated on rename"
[[ ! -e $ZROOT/repos/alpha && -d $ZROOT/repos/alpha-renamed/main ]] || fail "worktrees were not migrated on rename"
[[ $(git -C "$ZROOT/repos/alpha-renamed/main" rev-parse HEAD) == "$ALPHA_REV3" ]] || fail "renamed repo did not fast-forward to v3"
[[ $(git --git-dir="$ZROOT/.bare/alpha-renamed.git" config --get ravn.githubId) == "1001" ]] || fail "ravn.githubId lost after rename"

# 7. --status reports accurate counts and cache metadata
status_out="$(run_fleet --status)"
grep -Fq "Bares (.git): 2" <<< "$status_out" || fail "--status bare count mismatch: $status_out"
grep -Fq "Worktrees:    2" <<< "$status_out" || fail "--status worktree count mismatch: $status_out"
grep -Fq "Último sync:" <<< "$status_out" || fail "--status missing last sync info: $status_out"

# 8. Concurrent flock exits cleanly without racing
LOCK="$ZROOT/.ravn-wt-sync.lock"
lock_out="$(
  flock "$LOCK" env \
    RAVN_HOME_REPOS_ROOT="$ZROOT" \
    BARE_HOME="$ZROOT/.bare" \
    WORKTREES_HOME="$ZROOT/repos" \
    RAVN_WT_SYNC_STATE_DIR="$STATE_DIR" \
    RAVN_WT_REPO_LIST_FILE="$TEST_ROOT/repos.txt" \
    "$BIN" sync --github --config "$TEST_ROOT/sync.conf" --force 2>&1
)"
grep -Fq "ya está en curso" <<< "$lock_out" || fail "flock guard did not trigger: $lock_out"

# 9. Desktop notification lists affected repo names and respects RAVN_WT_NO_NOTIFY=1 over NOTIFY=1
mkdir -p "$TEST_ROOT/fake-bin" "$TEST_ROOT/z-notify" "$TEST_ROOT/state-notify"
cat > "$TEST_ROOT/fake-bin/notify-send" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${FAKE_NOTIFY_LOG:?}"
EOF
chmod +x "$TEST_ROOT/fake-bin/notify-send"

cat > "$TEST_ROOT/sync-notify.conf" << 'EOF'
JOBS=2
TIMEOUT=120
NOTIFY=1
COOLDOWN_MINUTES=0
FULL_SWEEP_DAYS=7
SYSTEMD_UNIT=rf-repos-sync
EOF

create_remote gamma
printf '%s\t2001\t2026-12-16T01:00:00Z\n' "$TEST_ROOT/remotes/gamma.git" > "$TEST_ROOT/repos-notify.txt"

# 9a. RAVN_WT_NO_NOTIFY=1 wins over NOTIFY=1 in sync.conf
rm -f "$TEST_ROOT/notify.log"
PATH="$TEST_ROOT/fake-bin:$PATH" \
  FAKE_NOTIFY_LOG="$TEST_ROOT/notify.log" \
  RAVN_WT_NO_NOTIFY=1 \
  RAVN_HOME_REPOS_ROOT="$TEST_ROOT/z-notify" \
  BARE_HOME="$TEST_ROOT/z-notify/.bare" \
  WORKTREES_HOME="$TEST_ROOT/z-notify/repos" \
  RAVN_WT_SYNC_STATE_DIR="$TEST_ROOT/state-notify" \
  RAVN_WT_REPO_LIST_FILE="$TEST_ROOT/repos-notify.txt" \
  "$BIN" sync --github --config "$TEST_ROOT/sync-notify.conf" > /dev/null
[[ ! -e $TEST_ROOT/notify.log ]] || fail "RAVN_WT_NO_NOTIFY=1 was overridden by sync.conf NOTIFY=1"

# 9b. With notifications enabled, cloned repo name appears in notification body
rm -rf "$TEST_ROOT/z-notify" "$TEST_ROOT/state-notify" "$TEST_ROOT/notify.log"
mkdir -p "$TEST_ROOT/z-notify" "$TEST_ROOT/state-notify"
PATH="$TEST_ROOT/fake-bin:$PATH" \
  FAKE_NOTIFY_LOG="$TEST_ROOT/notify.log" \
  RAVN_HOME_REPOS_ROOT="$TEST_ROOT/z-notify" \
  BARE_HOME="$TEST_ROOT/z-notify/.bare" \
  WORKTREES_HOME="$TEST_ROOT/z-notify/repos" \
  RAVN_WT_SYNC_STATE_DIR="$TEST_ROOT/state-notify" \
  RAVN_WT_REPO_LIST_FILE="$TEST_ROOT/repos-notify.txt" \
  "$BIN" sync --github --config "$TEST_ROOT/sync-notify.conf" > /dev/null
[[ -s $TEST_ROOT/notify.log ]] || fail "expected notify-send to be called on clone"
grep -Fq "Clonados: gamma" "$TEST_ROOT/notify.log" || fail "notification missing cloned repo name: $(cat "$TEST_ROOT/notify.log")"

# 9c. Fast-forward notification lists updated repo name
printf 'gamma-v2\n' > "$TEST_ROOT/seed-gamma/file.txt"
git -C "$TEST_ROOT/seed-gamma" commit -q -am "gamma v2"
git -C "$TEST_ROOT/seed-gamma" push -q origin main
printf '%s\t2001\t2026-12-16T02:00:00Z\n' "$TEST_ROOT/remotes/gamma.git" > "$TEST_ROOT/repos-notify.txt"
rm -f "$TEST_ROOT/notify.log"
PATH="$TEST_ROOT/fake-bin:$PATH" \
  FAKE_NOTIFY_LOG="$TEST_ROOT/notify.log" \
  RAVN_HOME_REPOS_ROOT="$TEST_ROOT/z-notify" \
  BARE_HOME="$TEST_ROOT/z-notify/.bare" \
  WORKTREES_HOME="$TEST_ROOT/z-notify/repos" \
  RAVN_WT_SYNC_STATE_DIR="$TEST_ROOT/state-notify" \
  RAVN_WT_REPO_LIST_FILE="$TEST_ROOT/repos-notify.txt" \
  "$BIN" sync --github --config "$TEST_ROOT/sync-notify.conf" > /dev/null
grep -Fq "Actualizados (ff): gamma" "$TEST_ROOT/notify.log" || fail "notification missing ff repo name: $(cat "$TEST_ROOT/notify.log")"

# 9d. Spec list formatting preserves owner/repo and caps at 5 with (+N más)
fmt_out="$(
  RUNTIME_DIR="$REPO_ROOT/runtime" bash -c '
    source "$RUNTIME_DIR/lib/github_sync.sh"
    _gs_format_spec_list 5 \
      "robert-flo/r1" "robert-flo/r2" "robert-flo/r3" \
      "robert-flo/r4" "robert-flo/r5" "robert-flo/r6" "robert-flo/r7"
  '
)"
[[ $fmt_out == "robert-flo/r1, robert-flo/r2, robert-flo/r3, robert-flo/r4, robert-flo/r5 (+2 más)" ]] ||
  fail "unexpected formatted spec list: $fmt_out"

# 10. Same githubId under two owner prefixes must not duplicate the bare
create_remote delta
git clone --bare "$TEST_ROOT/remotes/delta.git" "$ZROOT/.bare/delta.git" > /dev/null 2>&1
git --git-dir="$ZROOT/.bare/delta.git" remote set-url origin "git@github.com:old-owner/delta.git"
git --git-dir="$ZROOT/.bare/delta.git" config ravn.githubId 3001
printf '%s\t3001\t2026-12-16T01:00:00Z\n' "$TEST_ROOT/remotes/delta.git" > "$TEST_ROOT/repos.txt"
dup_out="$(run_fleet --cooldown 0 --force 2>&1)"
delta_bares="$(find "$ZROOT/.bare" -name 'delta.git' -prune -print | wc -l | tr -d ' ')"
[[ $delta_bares == 1 ]] || fail "same githubId cloned twice: $delta_bares ($dup_out)"
[[ -d $ZROOT/.bare/delta.git ]] || fail "delta bare missing after fleet reuse"
[[ $(git --git-dir="$ZROOT/.bare/delta.git" config --get ravn.githubId) == "3001" ]] ||
  fail "delta githubId lost on fleet reuse"

printf 'ravn-git-bare-clone --github sync (cache + githubId rename + cooldown + notify): passed\n'
