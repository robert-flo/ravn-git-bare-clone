#!/usr/bin/env bash
# Rename-migrate helpers for ravn-wt clone: discover old bare/worktrees paths,
# confirm with gh when available, safe mv + gitdir rewrite, or die with remediation.
# Sourced by runtime/scripts/clone. Relies on presentation helpers (die, print_*).

if [[ ${_RENAME_MIGRATE_SOURCED:-0} -eq 1 ]]; then
  # shellcheck disable=SC2317
  return 0 2> /dev/null || exit 0
fi
readonly _RENAME_MIGRATE_SOURCED=1

# Normalize a clone URL / owner/repo / path to a comparable identity string.
# GitHub forms (github.com and common SSH host aliases) → owner/repo (lowercase).
# Local / file URLs → realpath of the repo.
normalize_remote_identity() {
  local raw=$1
  local cleaned=""

  cleaned="${raw%.git}"
  cleaned="${cleaned%/}"
  case "$cleaned" in
    git@github.com:* | git@github:*)
      cleaned="${cleaned#git@github.com:}"
      cleaned="${cleaned#git@github:}"
      printf '%s\n' "${cleaned,,}"
      return 0
      ;;
    # SSH host aliases commonly used in ~/.ssh/config (e.g. git@gh:owner/repo).
    git@gh:* | git@github.com-*:*)
      cleaned="${cleaned#git@}"
      cleaned="${cleaned#*:}"
      printf '%s\n' "${cleaned,,}"
      return 0
      ;;
    https://github.com/* | http://github.com/*)
      cleaned="${cleaned#https://github.com/}"
      cleaned="${cleaned#http://github.com/}"
      cleaned="${cleaned#github.com/}"
      printf '%s\n' "${cleaned,,}"
      return 0
      ;;
    ssh://git@github.com/*)
      cleaned="${cleaned#ssh://git@github.com/}"
      printf '%s\n' "${cleaned,,}"
      return 0
      ;;
  esac

  if [[ $cleaned == /* || $cleaned == ./* || $cleaned == ../* || $cleaned == file://* ]]; then
    cleaned="${cleaned#file://}"
    if [[ -e $cleaned || -e ${cleaned}.git ]]; then
      [[ -e $cleaned ]] || cleaned="${cleaned}.git"
      realpath -m -- "$cleaned"
      return 0
    fi
  fi

  # owner/repo without host
  if [[ $cleaned == */* && $cleaned != */*/* ]]; then
    printf '%s\n' "${cleaned,,}"
    return 0
  fi

  printf '%s\n' "$cleaned"
}

bare_remote_identity() {
  local bare_dir=$1
  local url=""

  url="$(git --git-dir="$bare_dir" config --get remote.origin.url 2> /dev/null || true)"
  [[ -n $url ]] || return 1
  normalize_remote_identity "$url"
}

# When the flat bare/worktrees name is already taken by a *different owner*,
# namespace the paths under the owner: <bare-base>/<owner>/<repo>.git and
# <worktrees-base>/<owner>/<repo>. Same-owner conflicts stay with the
# rename-migrate flow (they may be a genuine remote rename).
# Prints "<bare>\t<worktrees>" on a rescope; returns 1 when no rescope applies.
owner_scoped_paths() {
  local repository=$1
  local bare_dir=$2
  local worktrees_dir=$3
  local worktrees_base=$4
  local wanted=""
  local identity=""
  local conflict=""
  local owner=""
  local repo_name=""
  local gitfile=""
  local pointer=""

  wanted="$(normalize_remote_identity "$(normalize_repository "$repository")")"
  [[ $wanted == */* && $wanted != /* ]] || return 1
  owner="${wanted%%/*}"

  if [[ -d $bare_dir ]]; then
    identity="$(bare_remote_identity "$bare_dir" || true)"
    if [[ -n $identity && $identity != "$wanted" ]]; then
      conflict="$identity"
    fi
  fi

  # No bare, but the flat worktrees root already belongs to another identity.
  if [[ -z $conflict && -f $worktrees_dir/.git ]]; then
    gitfile="$(< "$worktrees_dir/.git")"
    gitfile="${gitfile//$'\r'/}"
    case $gitfile in
      "gitdir: "*)
        pointer="${gitfile#gitdir: }"
        pointer="${pointer%%/worktrees/*}"
        if [[ -d $pointer ]]; then
          identity="$(bare_remote_identity "$pointer" || true)"
          if [[ -n $identity && $identity != "$wanted" ]]; then
            conflict="$identity"
          fi
        fi
        ;;
    esac
  fi

  [[ -n $conflict ]] || return 1
  # Same owner: likely a rename, let maybe_migrate_renamed_repository handle it.
  [[ ${conflict%%/*} != "${owner,,}" ]] || return 1

  repo_name="$(basename "$bare_dir" .git)"
  printf '%s\t%s\n' "$(dirname "$bare_dir")/$owner/$repo_name.git" "$worktrees_base/$owner/$repo_name"
}

# Reuse an already-existing bare nested under BARE_HOME (e.g.
# <owner>/<repo>.git or <owner>-<repo>/<repo>.git) when its remote identity
# matches the requested repo and the flat bare does not exist. Flat names stay
# canonical; this only preserves explicit owner namespaces.
# Prints "<bare>\t<worktrees>" for a single match; returns 1 otherwise.
existing_nested_paths() {
  local repository=$1
  local bare_dir=$2
  local worktrees_base=$3
  local wanted=""
  local candidate=""
  local identity=""
  local rel=""
  local bare_home_abs=""
  local -a matches=()

  [[ -d $bare_dir ]] && return 1
  wanted="$(normalize_remote_identity "$(normalize_repository "$repository")")"
  [[ $wanted == */* && $wanted != /* ]] || return 1
  bare_home_abs="$(realpath -m -- "$BARE_HOME")"

  shopt -s globstar nullglob
  for candidate in "$BARE_HOME"/**/*.git; do
    candidate="$(realpath -m -- "$candidate")"
    [[ $candidate == "$bare_dir" ]] && continue
    [[ -d $candidate ]] || continue
    # Only nested candidates: skip the flat BARE_HOME/<repo>.git namespace.
    [[ $(dirname "$candidate") != "$bare_home_abs" ]] || continue
    identity="$(bare_remote_identity "$candidate" || true)"
    [[ $identity == "$wanted" ]] || continue
    matches+=("$candidate")
  done
  shopt -u globstar nullglob

  ((${#matches[@]} == 1)) || return 1
  rel="${matches[0]#"$bare_home_abs"/}"
  rel="${rel%.git}"
  printf '%s\t%s\n' "${matches[0]}" "$worktrees_base/$rel"
}

# Collect BARE_HOME/*.git (except new_bare) whose origin identity matches wanted.
# Prints absolute bare paths, one per line.
find_bares_matching_identity() {
  local wanted=$1
  local new_bare=$2
  local candidate=""
  local identity=""

  shopt -s nullglob
  for candidate in "$BARE_HOME"/*.git; do
    candidate="$(realpath -m -- "$candidate")"
    [[ $candidate == "$new_bare" ]] && continue
    [[ -d $candidate ]] || continue
    identity="$(bare_remote_identity "$candidate" || true)"
    [[ -n $identity && $identity == "$wanted" ]] || continue
    printf '%s\n' "$candidate"
  done
  shopt -u nullglob
}

# Find worktrees roots under worktrees_base (except new_wt) whose .git points at old_bare.
find_worktrees_pointing_at_bare() {
  local old_bare=$1
  local new_wt=$2
  local worktrees_base=$3
  local candidate=""
  local gitfile=""
  local current=""

  shopt -s nullglob
  for candidate in "$worktrees_base"/*/; do
    candidate="$(realpath -m -- "${candidate%/}")"
    [[ $candidate == "$new_wt" ]] && continue
    gitfile="$candidate/.git"
    [[ -f $gitfile ]] || continue
    current="$(< "$gitfile")"
    current="${current//$'\r'/}"
    case $current in
      "gitdir: $old_bare" | "gitdir: $old_bare"/*)
        printf '%s\n' "$candidate"
        ;;
    esac
  done
  shopt -u nullglob
}

# Also match worktrees folder named after the old bare basename.
find_worktrees_named_like_bare() {
  local old_bare=$1
  local new_wt=$2
  local worktrees_base=$3
  local old_name=""
  local candidate=""

  old_name="$(basename "$old_bare" .git)"
  candidate="$(realpath -m -- "$worktrees_base/$old_name")"
  [[ $candidate == "$new_wt" ]] && return 0
  [[ -e $candidate ]] || return 0
  printf '%s\n' "$candidate"
}

gh_available() {
  command_exists gh
}

# Classify old_name → new_name for owner via gh:
#   confirmed : GitHub confirms old_name was renamed to new_name
#   distinct  : GitHub confirms old_name still exists at owner/old_name (separate repo)
#   unknown   : gh unavailable, API error, or 404 (cannot prove distinct)
gh_classify_repo_rename() {
  local owner=$1
  local old_name=$2
  local new_name=$3
  local out=""
  local full=""

  if ! gh_available; then
    printf 'unknown\n'
    return 0
  fi

  out="$(gh api "repos/${owner}/${old_name}" 2> /dev/null || true)"
  if [[ -n $out ]]; then
    full="$(printf '%s' "$out" | jq -r '.full_name // .name // empty' 2> /dev/null || true)"
    full="${full,,}"
    if [[ $full == "${owner,,}/${new_name,,}" || $full == "${new_name,,}" ]]; then
      printf 'confirmed\n'
      return 0
    fi
    # Some stubs print: RENAMED_TO owner/new_name
    if printf '%s\n' "$out" | grep -Eiq "^RENAMED_TO[[:space:]]+${owner}/${new_name}$"; then
      printf 'confirmed\n'
      return 0
    fi
    if [[ $full == "${owner,,}/${old_name,,}" || $full == "${old_name,,}" ]]; then
      printf 'distinct\n'
      return 0
    fi
  fi

  # Fallback: new repo exists and reports previous name
  out="$(gh api "repos/${owner}/${new_name}" 2> /dev/null || true)"
  if [[ -n $out ]]; then
    if printf '%s\n' "$out" | grep -Eiq "\"(name|full_name)\"[[:space:]]*:[[:space:]]*\"(${new_name}|${owner}/${new_name})\""; then
      if printf '%s\n' "$out" | grep -Eiq "RENAMED_FROM[[:space:]]+${owner}/${old_name}|\"previous_name\"[[:space:]]*:[[:space:]]*\"${old_name}\""; then
        printf 'confirmed\n'
        return 0
      fi
    fi
  fi
  printf 'unknown\n'
}

# Confirm old_name → new_name for owner via gh. Exit 0 only when gh affirms the rename.
# Accepts real `gh api` JSON (`.full_name` / `.name`) and test stubs that print
# `RENAMED_TO owner/new` or include `"previous_name":"old"`.
gh_confirm_repo_rename() {
  [[ $(gh_classify_repo_rename "$1" "$2" "$3") == "confirmed" ]]
}

rewrite_file_gitdir_prefix() {
  local file=$1
  local old_bare=$2
  local new_bare=$3
  local content=""

  [[ -f $file ]] || return 0
  content="$(< "$file")"
  content="${content//$'\r'/}"
  case $content in
    "gitdir: $old_bare" | "gitdir: $old_bare"/*)
      printf '%s\n' "${content/"gitdir: $old_bare"/"gitdir: $new_bare"}" > "$file"
      ;;
  esac
}

rewrite_gitdirs_after_bare_mv() {
  local old_bare=$1
  local new_bare=$2
  local worktrees_dir=$3
  local child=""
  local admin=""

  rewrite_file_gitdir_prefix "$worktrees_dir/.git" "$old_bare" "$new_bare"

  shopt -s nullglob
  for child in "$worktrees_dir"/*/; do
    rewrite_file_gitdir_prefix "${child%/}/.git" "$old_bare" "$new_bare"
  done
  for admin in "$new_bare"/worktrees/*/gitdir; do
    [[ -f $admin ]] || continue
    # gitdir files inside bare admin point at checkout paths — leave unless they embed old bare
    if grep -Fq "$old_bare" "$admin" 2> /dev/null; then
      sed -i "s|$old_bare|$new_bare|g" "$admin"
    fi
  done
  shopt -u nullglob
}

die_rename_collision() {
  local dest=$1
  local detail=$2

  die "Rename migrate blocked: destination ${GRAY}$dest${NC} is occupied ($detail). Remediation: move or remove the conflicting bare/worktrees, or clone the new name into a free path; never overwrite."
}

die_rename_ambiguous() {
  local wanted=$1

  die "Rename migrate blocked: multiple local bares match ${GRAY}$wanted${NC} and gh is unavailable or did not confirm. Remediation: leave only one matching bare, install/auth gh so it can confirm old→new, or migrate paths manually."
}

die_rename_unconfirmed() {
  local old_name=$1
  local new_name=$2

  die "Rename migrate blocked: gh did not confirm ${GRAY}$old_name → $new_name${NC}. Remediation: verify the GitHub rename, fix gh auth, or migrate bare/worktrees manually."
}

# Bares whose remote identity is owner/<other> (same owner, different repo name).
# Used when the remote still has the pre-rename name; gh confirm happens later.
find_bares_same_owner_different_name() {
  local owner=$1
  local new_name=$2
  local new_bare=$3
  local candidate=""
  local identity=""
  local cand_owner=""
  local cand_repo=""

  shopt -s nullglob
  for candidate in "$BARE_HOME"/*.git; do
    candidate="$(realpath -m -- "$candidate")"
    [[ $candidate == "$new_bare" ]] && continue
    [[ -d $candidate ]] || continue
    identity="$(bare_remote_identity "$candidate" || true)"
    [[ $identity == */* && $identity != /* ]] || continue
    cand_owner="${identity%%/*}"
    cand_repo="${identity#*/}"
    [[ ${cand_owner,,} == "${owner,,}" ]] || continue
    [[ ${cand_repo,,} != "${new_name,,}" ]] || continue
    printf '%s\n' "$candidate"
  done
  shopt -u nullglob
}

# When remotes are not yet GitHub-shaped, gh can still point basename old→new.
find_bares_via_gh_basename() {
  local owner=$1
  local new_name=$2
  local new_bare=$3
  local candidate=""
  local old_name=""

  gh_available || return 0
  shopt -s nullglob
  for candidate in "$BARE_HOME"/*.git; do
    candidate="$(realpath -m -- "$candidate")"
    [[ $candidate == "$new_bare" ]] && continue
    [[ -d $candidate ]] || continue
    old_name="$(basename "$candidate" .git)"
    [[ ${old_name,,} == "${new_name,,}" ]] && continue
    if gh_confirm_repo_rename "$owner" "$old_name" "$new_name"; then
      printf '%s\n' "$candidate"
    fi
  done
  shopt -u nullglob
}

# Attempt migrate into new_bare / new_wt when the requested name is missing locally
# but an old bare with the same remote identity exists. No-op when nothing to do.
# Returns 0 always on success/no-op; dies on collision / ambiguity / unconfirmed.
maybe_migrate_renamed_repository() {
  local repository=$1
  local bare_dir=$2
  local worktrees_dir=$3
  local worktrees_base=$4
  # scoped=1: paths live under <owner>/ because the flat name is another owner's.
  # Skip same-owner rename discovery so unrelated flat bares are never moved.
  local scoped=${5:-0}
  local wanted=""
  local -a candidates=()
  local -a same_owner_bares=()
  local -a confirmed_candidates=()
  local -a unknown_candidates=()
  local cand=""
  local cand_name=""
  local cls=""
  local old_bare=""
  local old_wt=""
  local -a old_wts=()
  local owner=""
  local old_name=""
  local new_name=""
  local identity_line=""
  local same=0
  local is_github=0

  if [[ ${RAVN_WT_NO_RENAME_MIGRATE:-0} == "1" ]]; then
    return 0
  fi

  wanted="$(normalize_remote_identity "$(normalize_repository "$repository")")"
  new_name="$(basename "$bare_dir" .git)"

  # Destination bare exists: only collide when it is a *different* remote identity.
  if [[ -d $bare_dir ]]; then
    identity_line="$(bare_remote_identity "$bare_dir" || true)"
    if [[ -n $identity_line && $identity_line != "$wanted" ]]; then
      die_rename_collision "$bare_dir" "different remote identity $identity_line"
    fi
    # Same identity already at new path — heal-only / sync path handles the rest.
    return 0
  fi

  mapfile -t candidates < <(find_bares_matching_identity "$wanted" "$bare_dir")

  if [[ $wanted == */* && $wanted != /* ]]; then
    is_github=1
    owner="${wanted%%/*}"
  fi

  # Discovery: remotes still on the old name, or gh basename old→new.
  # Skipped for owner-scoped paths: the flat name belongs to another owner, so
  # its bares are not rename candidates for this repository.
  # Ignore same-owner bares that GitHub confirms still exist under their own name
  # (distinct repositories, not renames).
  if ((${#candidates[@]} == 0 && is_github == 1 && scoped == 0)); then
    mapfile -t same_owner_bares < <(find_bares_same_owner_different_name "$owner" "$new_name" "$bare_dir")
    if ((${#same_owner_bares[@]} > 0)); then
      for cand in "${same_owner_bares[@]}"; do
        cand_name="$(basename "$cand" .git)"
        cls="$(gh_classify_repo_rename "$owner" "$cand_name" "$new_name")"
        case "$cls" in
          confirmed) confirmed_candidates+=("$cand") ;;
          distinct) ;;
          *) unknown_candidates+=("$cand") ;;
        esac
      done
      if ((${#confirmed_candidates[@]} > 0)); then
        candidates=("${confirmed_candidates[@]}")
      elif ((${#unknown_candidates[@]} > 0)); then
        candidates=("${unknown_candidates[@]}")
      fi
    fi
    if ((${#candidates[@]} == 0 && ${#same_owner_bares[@]} == 0)); then
      mapfile -t candidates < <(find_bares_via_gh_basename "$owner" "$new_name" "$bare_dir")
    fi
  fi

  ((${#candidates[@]} == 0)) && return 0

  if ((${#candidates[@]} > 1)); then
    die_rename_ambiguous "$wanted"
  fi

  old_bare="${candidates[0]}"
  old_name="$(basename "$old_bare" .git)"
  identity_line="$(bare_remote_identity "$old_bare" || true)"

  mapfile -t old_wts < <(
    {
      find_worktrees_pointing_at_bare "$old_bare" "$worktrees_dir" "$worktrees_base"
      find_worktrees_named_like_bare "$old_bare" "$worktrees_dir" "$worktrees_base"
    } | awk 'NF' | sort -u
  )

  # Collision: new worktrees path exists and is not the old path we're moving
  if [[ -e $worktrees_dir ]]; then
    same=0
    for old_wt in "${old_wts[@]}"; do
      [[ $old_wt == "$worktrees_dir" ]] && same=1
    done
    if ((same == 0)); then
      die_rename_collision "$worktrees_dir" "path already exists"
    fi
  fi

  # gh guardrail only for risky mv: bare remote still names the old repo.
  # When origin identity already equals the requested repo, local trail is enough
  # (gh optional; a broken gh on PATH must not block unambiguous local migrate).
  if ((is_github == 1)) && [[ $identity_line != "$wanted" ]]; then
    if ! gh_available || ! gh_confirm_repo_rename "$owner" "$old_name" "$new_name"; then
      die_rename_unconfirmed "$old_name" "$new_name"
    fi
    print_info "gh confirmed rename ${GRAY}$owner/$old_name → $owner/$new_name${NC}"
  else
    print_info "Migrating unambiguous local bare ${GRAY}$old_bare → $bare_dir${NC}"
  fi

  print_warn "Moving bare ${GRAY}$old_bare → $bare_dir${NC}"
  mv -- "$old_bare" "$bare_dir"

  for old_wt in "${old_wts[@]}"; do
    if [[ $old_wt != "$worktrees_dir" && -e $old_wt ]]; then
      if [[ -e $worktrees_dir ]]; then
        die_rename_collision "$worktrees_dir" "cannot move $old_wt"
      fi
      print_warn "Moving worktrees ${GRAY}$old_wt → $worktrees_dir${NC}"
      mv -- "$old_wt" "$worktrees_dir"
    fi
  done

  if [[ -d $worktrees_dir ]]; then
    rewrite_gitdirs_after_bare_mv "$old_bare" "$bare_dir" "$worktrees_dir"
    print_success "Rewrote gitdir pointers for ${GRAY}$worktrees_dir${NC}"
  fi
}

# Migrate a local bare + worktrees after an O(1) match on GitHub numeric repo ID
# (`ravn.githubId`), without making any extra GitHub API calls.
# Returns 0 if migrated, 1 if skipped due to collision or invalid paths.
migrate_bare_by_github_id() {
  local old_bare=$1
  local new_bare=$2
  local new_worktrees_dir=$3
  local worktrees_base=$4
  local new_repo_url=$5
  local -a old_wts=()
  local old_wt=""
  local same=0
  local admin=""

  old_bare="$(realpath -m -- "$old_bare")"
  new_bare="$(realpath -m -- "$new_bare")"
  new_worktrees_dir="$(realpath -m -- "$new_worktrees_dir")"

  [[ -d $old_bare ]] || return 1
  [[ $old_bare == "$new_bare" ]] && return 1
  if [[ -e $new_bare ]]; then
    print_warn "O(1) rename skipped: destination bare already exists (${GRAY}$new_bare${NC})"
    return 1
  fi

  mapfile -t old_wts < <(
    {
      find_worktrees_pointing_at_bare "$old_bare" "$new_worktrees_dir" "$worktrees_base"
      find_worktrees_named_like_bare "$old_bare" "$new_worktrees_dir" "$worktrees_base"
    } | awk 'NF' | sort -u
  )

  if [[ -e $new_worktrees_dir ]]; then
    same=0
    for old_wt in "${old_wts[@]}"; do
      [[ $old_wt == "$new_worktrees_dir" ]] && same=1
    done
    if ((same == 0)); then
      print_warn "O(1) rename skipped: destination worktrees path already exists (${GRAY}$new_worktrees_dir${NC})"
      return 1
    fi
  fi

  mkdir -p "$(dirname "$new_bare")" "$(dirname "$new_worktrees_dir")"
  mv -- "$old_bare" "$new_bare"

  for old_wt in "${old_wts[@]}"; do
    if [[ $old_wt != "$new_worktrees_dir" && -e $old_wt ]]; then
      if [[ -e $new_worktrees_dir ]]; then
        print_warn "O(1) rename skipped moving worktree $old_wt: destination occupied"
        continue
      fi
      mv -- "$old_wt" "$new_worktrees_dir"
      shopt -s nullglob
      for admin in "$new_bare"/worktrees/*/gitdir; do
        [[ -f $admin ]] || continue
        if grep -Fq "$old_wt" "$admin" 2> /dev/null; then
          sed -i "s|$old_wt|$new_worktrees_dir|g" "$admin"
        fi
      done
      shopt -u nullglob
    fi
  done

  if [[ -d $new_worktrees_dir ]]; then
    rewrite_gitdirs_after_bare_mv "$old_bare" "$new_bare" "$new_worktrees_dir"
  fi
  if [[ -n $new_repo_url ]]; then
    git --git-dir="$new_bare" remote set-url origin "$new_repo_url" 2> /dev/null || true
  fi
  return 0
}
