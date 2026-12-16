#!/usr/bin/env bash
# Real-git coverage: ravn-wt clone migrates renamed bare/worktrees (mv + gitdir
# rewrite), dies on destination collision, uses fake gh as guardrail, and
# without gh only migrates unambiguous local cases.

set -euo pipefail

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/gbc-test-rename-migrate.XXXXXX")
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

# ── Case 1: unambiguous local migrate (no gh) ─────────────────────────────────
CASE1="$TEST_ROOT/case1"
mkdir -p "$CASE1/home" "$CASE1/bin"
# Shadow real gh so this case is offline.
printf '#!/usr/bin/env bash\nexit 127\n' > "$CASE1/bin/gh"
chmod +x "$CASE1/bin/gh"
ORIGIN1="$CASE1/new-repo.git"
seed_origin "$ORIGIN1" "$CASE1/seed"
export BARE_HOME="$CASE1/bare" WORKTREES_HOME="$CASE1/work" HOME="$CASE1/home"
export PATH="$CASE1/bin:$PATH"

"$BIN" clone "$ORIGIN1" > "$CASE1/first.out"
NEW_BARE="$(realpath "$BARE_HOME/new-repo.git")"
NEW_WT="$(realpath "$WORKTREES_HOME/new-repo")"
[[ -d $NEW_BARE/worktrees/master ]] || fail "case1: master admin missing after clone"
[[ -d $NEW_WT/master ]] || fail "case1: master worktree missing"

# Simulate rename left paths on old names while remote already points at new origin.
mv -- "$NEW_BARE" "$BARE_HOME/old-repo.git"
mv -- "$NEW_WT" "$WORKTREES_HOME/old-repo"
# Point root + child gitdirs at the moved bare (as after a bare-path rename).
OLD_BARE="$(realpath "$BARE_HOME/old-repo.git")"
OLD_WT="$(realpath "$WORKTREES_HOME/old-repo")"
printf 'gitdir: %s\n' "$OLD_BARE" > "$OLD_WT/.git"
# Child pointer still uses worktrees admin under old bare path — rewrite via sed like post-mv state
if [[ -f $OLD_WT/master/.git ]]; then
  sed -i "s|$NEW_BARE|$OLD_BARE|g" "$OLD_WT/master/.git"
fi

"$BIN" clone "$ORIGIN1" > "$CASE1/migrate.out" 2> "$CASE1/migrate.err" ||
  fail "case1: migrate should exit 0; stderr=$(tr '\n' ' ' < "$CASE1/migrate.err")"

[[ -d $BARE_HOME/new-repo.git ]] || fail "case1: bare not moved to new-repo.git"
[[ ! -e $BARE_HOME/old-repo.git ]] || fail "case1: old bare path still present"
[[ -d $WORKTREES_HOME/new-repo/master ]] || fail "case1: worktrees not at new-repo/master"
[[ ! -e $WORKTREES_HOME/old-repo ]] || fail "case1: old worktrees path still present"
EXPECTED_BARE="$(realpath "$BARE_HOME/new-repo.git")"
[[ $(< "$WORKTREES_HOME/new-repo/.git") == "gitdir: $EXPECTED_BARE" ]] ||
  fail "case1: root .git not rewritten (got $(< "$WORKTREES_HOME/new-repo/.git"))"
git -C "$WORKTREES_HOME/new-repo/master" rev-parse HEAD > /dev/null ||
  fail "case1: master worktree not usable after migrate"
"$BIN" clone "$ORIGIN1" > "$CASE1/second.out"
grep -Eiq 'No new worktrees needed|Already present' "$CASE1/second.out" ||
  fail "case1: second clone should be idempotent"

# ── Case 2: destination occupied by another bare → die, no overwrite ───────────
CASE2="$TEST_ROOT/case2"
mkdir -p "$CASE2/home" "$CASE2/bin"
printf '#!/usr/bin/env bash\nexit 127\n' > "$CASE2/bin/gh"
chmod +x "$CASE2/bin/gh"
ORIGIN2A="$CASE2/new-repo.git"
ORIGIN2B="$CASE2/other.git"
seed_origin "$ORIGIN2A" "$CASE2/seed-a"
seed_origin "$ORIGIN2B" "$CASE2/seed-b"
export BARE_HOME="$CASE2/bare" WORKTREES_HOME="$CASE2/work" HOME="$CASE2/home"
export PATH="$CASE2/bin:/usr/bin:/bin"

"$BIN" clone "$ORIGIN2A" > "$CASE2/clone-a.out"
mv -- "$BARE_HOME/new-repo.git" "$BARE_HOME/old-repo.git"
mv -- "$WORKTREES_HOME/new-repo" "$WORKTREES_HOME/old-repo"
# Occupy new-repo.git with a different remote
"$BIN" clone "$ORIGIN2B" > "$CASE2/clone-b.out"
# Force other bare into the new-repo name slot
rm -rf "$BARE_HOME/new-repo.git" "$WORKTREES_HOME/new-repo"
mv -- "$BARE_HOME/other.git" "$BARE_HOME/new-repo.git"
# Keep old-repo bare with origin pointing at ORIGIN2A
git --git-dir="$BARE_HOME/old-repo.git" remote set-url origin "$ORIGIN2A"

set +e
"$BIN" clone "$ORIGIN2A" > "$CASE2/collide.out" 2> "$CASE2/collide.err"
rc2=$?
set -e
[[ $rc2 -ne 0 ]] || fail "case2: expected non-zero exit on collision"
grep -Eiq 'blocked|occupied|Remediation|different remote' "$CASE2/collide.err" "$CASE2/collide.out" ||
  fail "case2: expected remediation message"
# old bare must remain (no silent overwrite of dest)
[[ -d $BARE_HOME/old-repo.git ]] || fail "case2: old bare was removed"
[[ -d $BARE_HOME/new-repo.git ]] || fail "case2: dest bare missing after collision"
other_id="$(git --git-dir="$BARE_HOME/new-repo.git" config --get remote.origin.url)"
[[ $other_id == "$ORIGIN2B" || $other_id == "$(realpath "$ORIGIN2B")" ]] ||
  fail "case2: dest bare was overwritten (origin=$other_id)"

# ── Case 3: gh confirms old→new (GitHub identity) ──────────────────────────────
CASE3="$TEST_ROOT/case3"
mkdir -p "$CASE3/home" "$CASE3/bin" "$CASE3/bare" "$CASE3/work"
cat > "$CASE3/bin/gh" << 'EOF_GH'
#!/usr/bin/env bash
# Confirm rename: api repos/acme/old-repo → RENAMED_TO acme/new-repo
if [[ $1 == api && $2 == repos/acme/old-repo ]]; then
  printf '%s\n' 'RENAMED_TO acme/new-repo'
  exit 0
fi
if [[ $1 == api && $2 == repos/acme/new-repo ]]; then
  printf '%s\n' '{"full_name":"acme/new-repo","previous_name":"old-repo"}'
  exit 0
fi
exit 1
EOF_GH
chmod +x "$CASE3/bin/gh"
ORIGIN3="$CASE3/upstream.git"
seed_origin "$ORIGIN3" "$CASE3/seed"
export BARE_HOME="$CASE3/bare" WORKTREES_HOME="$CASE3/work" HOME="$CASE3/home"
export PATH="$CASE3/bin:/usr/bin:/bin"

"$BIN" clone "$ORIGIN3" > "$CASE3/first.out"
# Paths still use the old name; origin stays local so post-migrate fetch works.
# Request acme/new-repo → identity mismatch → gh discovery confirms old-repo→new-repo.
mv -- "$BARE_HOME/upstream.git" "$BARE_HOME/old-repo.git"
mv -- "$WORKTREES_HOME/upstream" "$WORKTREES_HOME/old-repo"
printf 'gitdir: %s\n' "$(realpath "$BARE_HOME/old-repo.git")" > "$WORKTREES_HOME/old-repo/.git"
if [[ -f $WORKTREES_HOME/old-repo/master/.git ]]; then
  sed -i "s|upstream\.git|old-repo.git|g" "$WORKTREES_HOME/old-repo/master/.git"
fi

"$BIN" clone "acme/new-repo" > "$CASE3/migrate.out" 2> "$CASE3/migrate.err" ||
  fail "case3: gh-confirmed migrate should exit 0; stderr=$(tr '\n' ' ' < "$CASE3/migrate.err")"
[[ -d $BARE_HOME/new-repo.git ]] || fail "case3: bare not at new-repo.git"
[[ -d $WORKTREES_HOME/new-repo ]] || fail "case3: worktrees not at new-repo"
grep -Eiq 'gh confirmed rename' "$CASE3/migrate.out" ||
  fail "case3: expected gh confirmed log"
# Keep origin local for usability after migrate
git --git-dir="$BARE_HOME/new-repo.git" remote get-url origin > /dev/null

# ── Case 4: gh rejects → no mv ─────────────────────────────────────────────────
CASE4="$TEST_ROOT/case4"
mkdir -p "$CASE4/home" "$CASE4/bin" "$CASE4/bare" "$CASE4/work"
cat > "$CASE4/bin/gh" << 'EOF_GH'
#!/usr/bin/env bash
exit 1
EOF_GH
chmod +x "$CASE4/bin/gh"
ORIGIN4="$CASE4/upstream.git"
seed_origin "$ORIGIN4" "$CASE4/seed"
export BARE_HOME="$CASE4/bare" WORKTREES_HOME="$CASE4/work" HOME="$CASE4/home"
export PATH="$CASE4/bin:/usr/bin:/bin"

"$BIN" clone "$ORIGIN4" > "$CASE4/first.out"
mv -- "$BARE_HOME/upstream.git" "$BARE_HOME/old-repo.git"
mv -- "$WORKTREES_HOME/upstream" "$WORKTREES_HOME/old-repo"
# Risky path: remote still on old GitHub name; gh on PATH rejects confirm → die, no mv.
git --git-dir="$BARE_HOME/old-repo.git" remote set-url origin "git@github.com:acme/old-repo.git"
printf 'gitdir: %s\n' "$(realpath "$BARE_HOME/old-repo.git")" > "$WORKTREES_HOME/old-repo/.git"

set +e
"$BIN" clone "acme/new-repo" > "$CASE4/out" 2> "$CASE4/err"
rc4=$?
set -e
[[ $rc4 -ne 0 ]] || fail "case4: gh reject should fail"
[[ -d $BARE_HOME/old-repo.git ]] || fail "case4: old bare should remain"
[[ ! -e $BARE_HOME/new-repo.git ]] || fail "case4: must not create/move to new-repo.git"
grep -Eiq 'did not confirm|blocked|Remediation' "$CASE4/err" "$CASE4/out" ||
  fail "case4: expected unconfirmed remediation"

# ── Case 5: no gh + ambiguous (two matching bares) → die ───────────────────────
CASE5="$TEST_ROOT/case5"
mkdir -p "$CASE5/home" "$CASE5/bin"
printf '#!/usr/bin/env bash\nexit 127\n' > "$CASE5/bin/gh"
chmod +x "$CASE5/bin/gh"
ORIGIN5="$CASE5/new-repo.git"
seed_origin "$ORIGIN5" "$CASE5/seed"
export BARE_HOME="$CASE5/bare" WORKTREES_HOME="$CASE5/work" HOME="$CASE5/home"
export PATH="$CASE5/bin:/usr/bin:/bin"

"$BIN" clone "$ORIGIN5" > "$CASE5/first.out"
cp -a "$BARE_HOME/new-repo.git" "$BARE_HOME/old-a.git"
cp -a "$BARE_HOME/new-repo.git" "$BARE_HOME/old-b.git"
rm -rf "$BARE_HOME/new-repo.git" "$WORKTREES_HOME/new-repo"

set +e
"$BIN" clone "$ORIGIN5" > "$CASE5/out" 2> "$CASE5/err"
rc5=$?
set -e
[[ $rc5 -ne 0 ]] || fail "case5: ambiguous should die"
grep -Eiq 'multiple local bares|ambiguous|Remediation' "$CASE5/err" "$CASE5/out" ||
  fail "case5: expected ambiguous remediation"
[[ -d $BARE_HOME/old-a.git && -d $BARE_HOME/old-b.git ]] || fail "case5: candidates should remain"
[[ ! -e $BARE_HOME/new-repo.git ]] || fail "case5: must not migrate when ambiguous"

# ── Case 6: distinct live same-owner repos do not block cloning a new repo ─────
CASE6="$TEST_ROOT/case6"
mkdir -p "$CASE6/home" "$CASE6/bin" "$CASE6/bare" "$CASE6/work" "$CASE6/remotes"
cat > "$CASE6/bin/gh" << 'EOF_GH'
#!/usr/bin/env bash
if [[ $1 == api && $2 == repos/acme/repo-a ]]; then
  printf '%s\n' '{"full_name":"acme/repo-a"}'
  exit 0
fi
if [[ $1 == api && $2 == repos/acme/repo-b ]]; then
  printf '%s\n' '{"full_name":"acme/repo-b"}'
  exit 0
fi
if [[ $1 == api && $2 == repos/acme/repo-c ]]; then
  printf '%s\n' '{"full_name":"acme/repo-c"}'
  exit 0
fi
exit 1
EOF_GH
chmod +x "$CASE6/bin/gh"
seed_origin "$CASE6/remotes/repo-a.git" "$CASE6/seed-a"
seed_origin "$CASE6/remotes/repo-b.git" "$CASE6/seed-b"
seed_origin "$CASE6/remotes/repo-c.git" "$CASE6/seed-c"
export BARE_HOME="$CASE6/bare" WORKTREES_HOME="$CASE6/work" HOME="$CASE6/home"
export PATH="$CASE6/bin:/usr/bin:/bin"

GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE6/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/" \
  "$BIN" clone "acme/repo-a" > "$CASE6/a.out" 2> "$CASE6/a.err" ||
  fail "case6: repo-a clone failed: $(tr '\n' ' ' < "$CASE6/a.err")"
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE6/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/" \
  "$BIN" clone "acme/repo-b" > "$CASE6/b.out" 2> "$CASE6/b.err" ||
  fail "case6: repo-b clone failed with existing same-owner repo-a: $(tr '\n' ' ' < "$CASE6/b.err")"
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE6/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/" \
  "$BIN" clone "acme/repo-c" > "$CASE6/c.out" 2> "$CASE6/c.err" ||
  fail "case6: repo-c clone failed with 2 existing same-owner repos: $(tr '\n' ' ' < "$CASE6/c.err")"
[[ -d $BARE_HOME/repo-a.git && -d $BARE_HOME/repo-b.git && -d $BARE_HOME/repo-c.git ]] ||
  fail "case6: all three same-owner bares must coexist"

# ── Case 7: --no-rename-migrate skips discovery (0 gh calls) ──────────────────
CASE7="$TEST_ROOT/case7"
mkdir -p "$CASE7/home" "$CASE7/bin" "$CASE7/bare" "$CASE7/work" "$CASE7/remotes"
cat > "$CASE7/bin/gh" << 'EOF_GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
exit 1
EOF_GH
chmod +x "$CASE7/bin/gh"
seed_origin "$CASE7/remotes/repo-a.git" "$CASE7/seed-a"
seed_origin "$CASE7/remotes/repo-b.git" "$CASE7/seed-b"
export BARE_HOME="$CASE7/bare" WORKTREES_HOME="$CASE7/work" HOME="$CASE7/home"
export PATH="$CASE7/bin:/usr/bin:/bin"
: > "$CASE7/gh.log"

GH_LOG="$CASE7/gh.log" \
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE7/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/" \
  "$BIN" clone --no-rename-migrate "acme/repo-a" > "$CASE7/a.out" 2> "$CASE7/a.err" ||
  fail "case7: repo-a clone failed"
GH_LOG="$CASE7/gh.log" \
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE7/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/" \
  "$BIN" clone --no-rename-migrate "acme/repo-b" > "$CASE7/b.out" 2> "$CASE7/b.err" ||
  fail "case7: --no-rename-migrate should clone second same-owner repo even with broken gh: $(tr '\n' ' ' < "$CASE7/b.err")"
[[ ! -s $CASE7/gh.log ]] || fail "case7: --no-rename-migrate must not call gh (called: $(cat "$CASE7/gh.log"))"
[[ -d $BARE_HOME/repo-a.git && -d $BARE_HOME/repo-b.git ]] ||
  fail "case7: both bares must exist"

printf 'ravn-git-bare-clone rename migrate: passed\n'
