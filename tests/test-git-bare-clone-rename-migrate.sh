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
# Same numeric id confirms old-repo → new-repo (GitHub redirect).
if [[ $1 == api && $2 == repos/acme/old-repo ]]; then
  printf '%s\n' '{"id":42,"full_name":"acme/new-repo"}'
  exit 0
fi
if [[ $1 == api && $2 == repos/acme/new-repo ]]; then
  printf '%s\n' '{"id":42,"full_name":"acme/new-repo"}'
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
grep -Eiq 'githubId=42|mismo githubId' "$CASE3/migrate.out" ||
  fail "case3: expected githubId confirmation log (got $(tr '\n' ' ' < "$CASE3/migrate.out"))"
# Keep origin local for usability after migrate
git --git-dir="$BARE_HOME/new-repo.git" remote get-url origin > /dev/null

# ── Case 4: gh unknown must not block cloning a distinct repo (no move) ────────
CASE4="$TEST_ROOT/case4"
mkdir -p "$CASE4/home" "$CASE4/bin" "$CASE4/bare" "$CASE4/work" "$CASE4/remotes"
cat > "$CASE4/bin/gh" << 'EOF_GH'
#!/usr/bin/env bash
exit 1
EOF_GH
chmod +x "$CASE4/bin/gh"
seed_origin "$CASE4/remotes/old-repo.git" "$CASE4/seed-old"
seed_origin "$CASE4/remotes/new-repo.git" "$CASE4/seed-new"
export BARE_HOME="$CASE4/bare" WORKTREES_HOME="$CASE4/work" HOME="$CASE4/home"
export PATH="$CASE4/bin:/usr/bin:/bin"

GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE4/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/" \
  "$BIN" clone "acme/old-repo" > "$CASE4/first.out" 2> "$CASE4/first.err" ||
  fail "case4: old-repo clone failed: $(tr '\n' ' ' < "$CASE4/first.err")"

GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE4/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/" \
  "$BIN" clone "acme/new-repo" > "$CASE4/out" 2> "$CASE4/err" ||
  fail "case4: unknown gh must still clone a distinct repo; stderr=$(tr '\n' ' ' < "$CASE4/err")"
[[ -d $BARE_HOME/old-repo.git ]] || fail "case4: old bare should remain"
[[ -d $BARE_HOME/new-repo.git ]] || fail "case4: new-repo should be cloned without moving old"
[[ $(git --git-dir="$BARE_HOME/old-repo.git" config --get remote.origin.url) == *old-repo* ]] ||
  fail "case4: old origin was rewritten"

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
[[ -d $BARE_HOME/repo-a.git && -d $BARE_HOME/repo-b.git ]] ||
  fail "case7: both bares must exist"

write_gh_map() {
  local dest=$1
  local map="${dest}.map"
  shift
  : > "$map"
  local pair
  for pair in "$@"; do
    printf '%s\n' "$pair" >> "$map"
  done
  cat > "$dest" << EOF
#!/usr/bin/env bash
spec=""
if [[ \$1 == api && \$2 == repos/* ]]; then
  spec="\${2#repos/}"
fi
map=$(printf '%q' "$map")
if [[ -n \$spec && -f \$map ]]; then
  while IFS= read -r line || [[ -n \$line ]]; do
    key="\${line%%=*}"
    json="\${line#*=}"
    if [[ \$key == "\$spec" ]]; then
      printf '%s\\n' "\$json"
      exit 0
    fi
  done < "\$map"
fi
printf '%s\\n' '{"message":"Not Found"}'
exit 1
EOF
  chmod +x "$dest"
}

# ── Case 8: today's bug — other-org redirect must not block a distinct clone ──
CASE8="$TEST_ROOT/case8"
mkdir -p "$CASE8/home" "$CASE8/bin" "$CASE8/bare" "$CASE8/work" "$CASE8/remotes"
write_gh_map "$CASE8/bin/gh" \
  'robert-flo/kaku-board-data={"id":111,"full_name":"other-org/kaku-board-data"}' \
  'other-org/kaku-board-data={"id":111,"full_name":"other-org/kaku-board-data"}' \
  'robert-flo/cursor-config={"id":222,"full_name":"robert-flo/cursor-config"}'
seed_origin "$CASE8/remotes/kaku-board-data.git" "$CASE8/seed-kaku"
seed_origin "$CASE8/remotes/cursor-config.git" "$CASE8/seed-cc"
export BARE_HOME="$CASE8/bare" WORKTREES_HOME="$CASE8/work" HOME="$CASE8/home"
export PATH="$CASE8/bin:/usr/bin:/bin"

GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE8/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:robert-flo/" \
  "$BIN" clone "robert-flo/kaku-board-data" > "$CASE8/kaku.out" 2> "$CASE8/kaku.err" ||
  fail "case8: kaku clone failed: $(tr '\n' ' ' < "$CASE8/kaku.err")"
[[ $(git --git-dir="$BARE_HOME/kaku-board-data.git" config --get ravn.githubId) == "111" ]] ||
  fail "case8: loose clone should stamp ravn.githubId"

GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE8/remotes/.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:robert-flo/" \
  "$BIN" clone "robert-flo/cursor-config" > "$CASE8/cc.out" 2> "$CASE8/cc.err" ||
  fail "case8: cursor-config clone blocked: $(tr '\n' ' ' < "$CASE8/cc.err")"
[[ -d $BARE_HOME/kaku-board-data.git ]] || fail "case8: kaku bare was touched/removed"
[[ -d $BARE_HOME/cursor-config.git ]] || fail "case8: cursor-config was not cloned"
[[ $(git --git-dir="$BARE_HOME/kaku-board-data.git" config --get ravn.githubId) == "111" ]] ||
  fail "case8: kaku id changed"
[[ $(git --git-dir="$BARE_HOME/cursor-config.git" config --get ravn.githubId) == "222" ]] ||
  fail "case8: cursor-config missing stamp"

# ── Case 9: owner-only transfers both directions, several orgs, same basename ──
CASE9="$TEST_ROOT/case9"
mkdir -p "$CASE9/home" "$CASE9/bin" "$CASE9/bare" "$CASE9/work" "$CASE9/remotes"
write_gh_map "$CASE9/bin/gh" \
  'robert-flo/alpha={"id":9001,"full_name":"org-one/alpha"}' \
  'org-one/alpha={"id":9001,"full_name":"org-one/alpha"}' \
  'org-two/alpha={"id":9001,"full_name":"org-two/alpha"}'
seed_origin "$CASE9/remotes/alpha.git" "$CASE9/seed-alpha"
export BARE_HOME="$CASE9/bare" WORKTREES_HOME="$CASE9/work" HOME="$CASE9/home"
export PATH="$CASE9/bin:/usr/bin:/bin"
# Personal → org-one
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE9/remotes/alpha.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:robert-flo/alpha.git" \
  "$BIN" clone "robert-flo/alpha" > "$CASE9/a.out" 2> "$CASE9/a.err" ||
  fail "case9: initial clone failed"
git --git-dir="$BARE_HOME/alpha.git" remote set-url origin "git@github.com:robert-flo/alpha.git"
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE9/remotes/alpha.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:org-one/alpha.git" \
  "$BIN" clone "org-one/alpha" > "$CASE9/t1.out" 2> "$CASE9/t1.err" ||
  fail "case9: transfer to org-one failed: $(tr '\n' ' ' < "$CASE9/t1.err")"
[[ -d $BARE_HOME/alpha.git ]] || fail "case9: bare should stay at alpha.git"
[[ ! -e $BARE_HOME/org-one/alpha.git ]] || fail "case9: must not create owner-scoped duplicate"
grep -Eiq 'se conserva|alineado|dueño' "$CASE9/t1.out" ||
  fail "case9: expected owner-transfer message"
[[ $(git --git-dir="$BARE_HOME/alpha.git" config --get remote.origin.url) == *org-one/alpha* ]] ||
  fail "case9: origin not aligned to org-one"
# org-one → org-two
write_gh_map "$CASE9/bin/gh" \
  'org-one/alpha={"id":9001,"full_name":"org-two/alpha"}' \
  'org-two/alpha={"id":9001,"full_name":"org-two/alpha"}' \
  'robert-flo/alpha={"id":9001,"full_name":"org-two/alpha"}'
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE9/remotes/alpha.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:org-two/alpha.git" \
  "$BIN" clone "org-two/alpha" > "$CASE9/t2.out" 2> "$CASE9/t2.err" ||
  fail "case9: transfer to org-two failed: $(tr '\n' ' ' < "$CASE9/t2.err")"
[[ $(git --git-dir="$BARE_HOME/alpha.git" config --get remote.origin.url) == *org-two/alpha* ]] ||
  fail "case9: origin not aligned to org-two"
# org → personal
write_gh_map "$CASE9/bin/gh" \
  'org-two/alpha={"id":9001,"full_name":"robert-flo/alpha"}' \
  'robert-flo/alpha={"id":9001,"full_name":"robert-flo/alpha"}'
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE9/remotes/alpha.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:robert-flo/alpha.git" \
  "$BIN" clone "robert-flo/alpha" > "$CASE9/t3.out" 2> "$CASE9/t3.err" ||
  fail "case9: transfer back to personal failed: $(tr '\n' ' ' < "$CASE9/t3.err")"
[[ $(git --git-dir="$BARE_HOME/alpha.git" config --get remote.origin.url) == *robert-flo/alpha* ]] ||
  fail "case9: origin not aligned back to robert-flo"
bare_count="$(find "$BARE_HOME" -name '*.git' -prune -print | wc -l | tr -d ' ')"
[[ $bare_count == 1 ]] || fail "case9: expected a single bare, got $bare_count"

# ── Case 10: rename + transfer (id match, dest free) ──────────────────────────
CASE10="$TEST_ROOT/case10"
mkdir -p "$CASE10/home" "$CASE10/bin" "$CASE10/bare" "$CASE10/work" "$CASE10/remotes"
write_gh_map "$CASE10/bin/gh" \
  'robert-flo/old-name={"id":77,"full_name":"org-one/new-name"}' \
  'org-one/new-name={"id":77,"full_name":"org-one/new-name"}'
seed_origin "$CASE10/remotes/new-name.git" "$CASE10/seed"
export BARE_HOME="$CASE10/bare" WORKTREES_HOME="$CASE10/work" HOME="$CASE10/home"
export PATH="$CASE10/bin:/usr/bin:/bin"
git clone --bare "$CASE10/remotes/new-name.git" "$BARE_HOME/old-name.git" > /dev/null 2>&1
git --git-dir="$BARE_HOME/old-name.git" remote set-url origin "git@github.com:robert-flo/old-name.git"
git --git-dir="$BARE_HOME/old-name.git" config ravn.githubId 77
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE10/remotes/new-name.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:org-one/new-name.git" \
  "$BIN" clone "org-one/new-name" > "$CASE10/out" 2> "$CASE10/err" ||
  fail "case10: rename+transfer failed: $(tr '\n' ' ' < "$CASE10/err")"
[[ -d $BARE_HOME/new-name.git ]] || fail "case10: bare not moved to new-name.git"
[[ ! -e $BARE_HOME/old-name.git ]] || fail "case10: old bare path still present"
[[ $(git --git-dir="$BARE_HOME/new-name.git" config --get ravn.githubId) == "77" ]] ||
  fail "case10: githubId lost"
[[ $(git --git-dir="$BARE_HOME/new-name.git" config --get remote.origin.url) == *org-one/new-name* ]] ||
  fail "case10: origin not canonical"

# ── Case 11: collision — dest occupied by another checkout ────────────────────
CASE11="$TEST_ROOT/case11"
mkdir -p "$CASE11/home" "$CASE11/bin" "$CASE11/bare" "$CASE11/work" "$CASE11/remotes"
write_gh_map "$CASE11/bin/gh" \
  'acme/old-repo={"id":1,"full_name":"acme/new-repo"}' \
  'acme/new-repo={"id":1,"full_name":"acme/new-repo"}' \
  'other/new-repo={"id":9,"full_name":"other/new-repo"}'
seed_origin "$CASE11/remotes/old.git" "$CASE11/seed-old"
seed_origin "$CASE11/remotes/other.git" "$CASE11/seed-other"
export BARE_HOME="$CASE11/bare" WORKTREES_HOME="$CASE11/work" HOME="$CASE11/home"
export PATH="$CASE11/bin:/usr/bin:/bin"
git clone --bare "$CASE11/remotes/old.git" "$BARE_HOME/old-repo.git" > /dev/null 2>&1
git --git-dir="$BARE_HOME/old-repo.git" remote set-url origin "git@github.com:acme/old-repo.git"
git --git-dir="$BARE_HOME/old-repo.git" config ravn.githubId 1
git clone --bare "$CASE11/remotes/other.git" "$BARE_HOME/new-repo.git" > /dev/null 2>&1
git --git-dir="$BARE_HOME/new-repo.git" remote set-url origin "git@github.com:other/new-repo.git"
git --git-dir="$BARE_HOME/new-repo.git" config ravn.githubId 9
set +e
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE11/remotes/old.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/new-repo.git" \
  "$BIN" clone "acme/new-repo" > "$CASE11/out" 2> "$CASE11/err"
rc11=$?
set -e
[[ $rc11 -ne 0 ]] || fail "case11: expected collision"
[[ -d $BARE_HOME/old-repo.git ]] || fail "case11: old bare removed"
[[ $(git --git-dir="$BARE_HOME/new-repo.git" config --get ravn.githubId) == "9" ]] ||
  fail "case11: dest was overwritten"

# ── Case 12: two local bares with the same githubId → ambiguous ────────────────
CASE12="$TEST_ROOT/case12"
mkdir -p "$CASE12/home" "$CASE12/bin" "$CASE12/bare" "$CASE12/work"
write_gh_map "$CASE12/bin/gh" \
  'acme/new-repo={"id":5,"full_name":"acme/new-repo"}'
seed_origin "$CASE12/upstream.git" "$CASE12/seed"
export BARE_HOME="$CASE12/bare" WORKTREES_HOME="$CASE12/work" HOME="$CASE12/home"
export PATH="$CASE12/bin:/usr/bin:/bin"
git clone --bare "$CASE12/upstream.git" "$BARE_HOME/a.git" > /dev/null 2>&1
git clone --bare "$CASE12/upstream.git" "$BARE_HOME/b.git" > /dev/null 2>&1
git --git-dir="$BARE_HOME/a.git" remote set-url origin "git@github.com:acme/old-a.git"
git --git-dir="$BARE_HOME/b.git" remote set-url origin "git@github.com:acme/old-b.git"
git --git-dir="$BARE_HOME/a.git" config ravn.githubId 5
git --git-dir="$BARE_HOME/b.git" config ravn.githubId 5
set +e
"$BIN" clone "acme/new-repo" > "$CASE12/out" 2> "$CASE12/err"
rc12=$?
set -e
[[ $rc12 -ne 0 ]] || fail "case12: expected ambiguous"
grep -Eiq 'multiple local bares|ambiguous' "$CASE12/err" "$CASE12/out" ||
  fail "case12: expected ambiguous message"
[[ -d $BARE_HOME/a.git && -d $BARE_HOME/b.git ]] || fail "case12: candidates should remain"
[[ ! -e $BARE_HOME/new-repo.git ]] || fail "case12: must not migrate when ambiguous"

# ── Case 13: 404 — warn, do not delete local bare/worktrees ────────────────────
CASE13="$TEST_ROOT/case13"
mkdir -p "$CASE13/home" "$CASE13/bin" "$CASE13/bare" "$CASE13/work"
write_gh_map "$CASE13/bin/gh"
seed_origin "$CASE13/upstream.git" "$CASE13/seed"
export BARE_HOME="$CASE13/bare" WORKTREES_HOME="$CASE13/work" HOME="$CASE13/home"
export PATH="$CASE13/bin:/usr/bin:/bin"
"$BIN" clone "$CASE13/upstream.git" > "$CASE13/first.out"
mv -- "$BARE_HOME/upstream.git" "$BARE_HOME/gone.git"
mv -- "$WORKTREES_HOME/upstream" "$WORKTREES_HOME/gone"
printf 'gitdir: %s\n' "$(realpath "$BARE_HOME/gone.git")" > "$WORKTREES_HOME/gone/.git"
git --git-dir="$BARE_HOME/gone.git" remote set-url origin "git@github.com:acme/gone.git"
git --git-dir="$BARE_HOME/gone.git" config ravn.githubId 4041
set +e
"$BIN" clone "acme/gone" > "$CASE13/out" 2> "$CASE13/err"
set -e
[[ -d $BARE_HOME/gone.git ]] || fail "case13: 404 deleted the local bare"
[[ -d $WORKTREES_HOME/gone ]] || fail "case13: 404 deleted worktrees"
grep -Eiq '404' "$CASE13/out" "$CASE13/err" || fail "case13: expected 404 warning"

# ── Case 14: name reused — old id must not bind to the new repo ────────────────
CASE14="$TEST_ROOT/case14"
mkdir -p "$CASE14/home" "$CASE14/bin" "$CASE14/bare" "$CASE14/work" "$CASE14/remotes"
write_gh_map "$CASE14/bin/gh" \
  'acme/widget={"id":2002,"full_name":"acme/widget"}'
seed_origin "$CASE14/remotes/widget.git" "$CASE14/seed-new"
export BARE_HOME="$CASE14/bare" WORKTREES_HOME="$CASE14/work" HOME="$CASE14/home"
export PATH="$CASE14/bin:/usr/bin:/bin"
git clone --bare "$CASE14/remotes/widget.git" "$BARE_HOME/widget.git" > /dev/null 2>&1
git --git-dir="$BARE_HOME/widget.git" remote set-url origin "git@github.com:acme/widget.git"
git --git-dir="$BARE_HOME/widget.git" config ravn.githubId 2001
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE14/remotes/widget.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:acme/widget.git" \
  "$BIN" clone "acme/widget" > "$CASE14/out" 2> "$CASE14/err" ||
  fail "case14: reused name should clone beside the old id: $(tr '\n' ' ' < "$CASE14/err")"
[[ -d $BARE_HOME/widget.git ]] || fail "case14: old bare missing"
[[ $(git --git-dir="$BARE_HOME/widget.git" config --get ravn.githubId) == "2001" ]] ||
  fail "case14: old id was overwritten"
[[ -d $BARE_HOME/acme/widget.git ]] || fail "case14: new repo should be owner-scoped"
[[ $(git --git-dir="$BARE_HOME/acme/widget.git" config --get ravn.githubId) == "2002" ]] ||
  fail "case14: new clone missing new id"

# ── Case 15: --no-rename-migrate reuses stamped id, aligns URL, no duplicate ──
CASE15="$TEST_ROOT/case15"
mkdir -p "$CASE15/home" "$CASE15/bin" "$CASE15/bare" "$CASE15/work" "$CASE15/remotes"
cat > "$CASE15/bin/gh" << 'EOF_GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
exit 1
EOF_GH
chmod +x "$CASE15/bin/gh"
seed_origin "$CASE15/remotes/alpha.git" "$CASE15/seed"
export BARE_HOME="$CASE15/bare" WORKTREES_HOME="$CASE15/work" HOME="$CASE15/home"
export PATH="$CASE15/bin:/usr/bin:/bin"
: > "$CASE15/gh.log"
git clone --bare "$CASE15/remotes/alpha.git" "$BARE_HOME/alpha.git" > /dev/null 2>&1
git --git-dir="$BARE_HOME/alpha.git" remote set-url origin "git@github.com:old-owner/alpha.git"
git --git-dir="$BARE_HOME/alpha.git" config ravn.githubId 55
GH_LOG="$CASE15/gh.log" \
RAVN_WT_GITHUB_ID=55 \
GIT_CONFIG_COUNT=1 \
GIT_CONFIG_KEY_0="url.$CASE15/remotes/alpha.git.insteadOf" \
GIT_CONFIG_VALUE_0="git@github.com:new-owner/alpha.git" \
  "$BIN" clone --no-rename-migrate "new-owner/alpha" > "$CASE15/out" 2> "$CASE15/err" ||
  fail "case15: --no-rename-migrate reuse failed: $(tr '\n' ' ' < "$CASE15/err")"
[[ ! -e $BARE_HOME/new-owner/alpha.git ]] || fail "case15: duplicated under owner-scoped path"
bare_count="$(find "$BARE_HOME" -name '*.git' -prune -print | wc -l | tr -d ' ')"
[[ $bare_count == 1 ]] || fail "case15: expected one bare, got $bare_count"
[[ $(git --git-dir="$BARE_HOME/alpha.git" config --get remote.origin.url) == *new-owner/alpha* ]] ||
  fail "case15: origin not aligned"

printf 'ravn-git-bare-clone rename migrate: passed\n'
