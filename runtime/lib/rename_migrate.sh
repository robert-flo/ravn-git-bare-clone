#!/usr/bin/env bash
# Identity + rename-migrate helpers for ravn-wt clone/sync.
# Canonical identity is GitHub repos.id (ravn.githubId). owner/name is a label.
# Sourced by runtime/scripts/clone and runtime/lib/github_sync.sh.

if [[ ${_RENAME_MIGRATE_SOURCED:-0} -eq 1 ]]; then
  # shellcheck disable=SC2317
  return 0 2> /dev/null || exit 0
fi
readonly _RENAME_MIGRATE_SOURCED=1

declare -A _RAVN_GH_LOOKUP_CACHE=()
# Set by adopt_github_id_layout for the clone caller (must not run in a subshell).
export ADOPT_LAYOUT_BARE=""
export ADOPT_LAYOUT_WT=""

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

is_github_owner_repo() {
  local ident=$1
  [[ $ident == */* && $ident != /* && $ident != */*/* ]]
}

gh_available() {
  command_exists gh
}

# Look up GitHub repos.id + canonical full_name for owner/name (follows transfers).
# Prints: ok<TAB>id<TAB>full_name | missing | unknown
gh_lookup_repo() {
  local spec=$1
  local ident=""
  local cache_key=""
  local out=""
  local id=""
  local full=""
  local msg=""

  ident="$(normalize_remote_identity "$spec")"
  if ! is_github_owner_repo "$ident"; then
    printf 'unknown\n'
    return 0
  fi
  cache_key="${ident,,}"
  if [[ -n ${_RAVN_GH_LOOKUP_CACHE[$cache_key]+x} ]]; then
    printf '%s\n' "${_RAVN_GH_LOOKUP_CACHE[$cache_key]}"
    return 0
  fi

  if ! gh_available; then
    _RAVN_GH_LOOKUP_CACHE[$cache_key]="unknown"
    printf 'unknown\n'
    return 0
  fi

  out="$(gh api "repos/${ident}" 2> /dev/null || true)"
  if [[ -z $out ]]; then
    _RAVN_GH_LOOKUP_CACHE[$cache_key]="unknown"
    printf 'unknown\n'
    return 0
  fi

  msg="$(printf '%s' "$out" | jq -r '.message // empty' 2> /dev/null || true)"
  if [[ ${msg,,} == "not found" ]]; then
    _RAVN_GH_LOOKUP_CACHE[$cache_key]="missing"
    printf 'missing\n'
    return 0
  fi

  id="$(printf '%s' "$out" | jq -r '.id // empty' 2> /dev/null || true)"
  full="$(printf '%s' "$out" | jq -r '.full_name // empty' 2> /dev/null || true)"
  if [[ -n $id && $id != "null" && -n $full && $full != "null" ]]; then
    _RAVN_GH_LOOKUP_CACHE[$cache_key]=$(printf 'ok\t%s\t%s' "$id" "${full,,}")
    printf 'ok\t%s\t%s\n' "$id" "${full,,}"
    return 0
  fi

  _RAVN_GH_LOOKUP_CACHE[$cache_key]="unknown"
  printf 'unknown\n'
}

# Classify old_name → new_name for owner via numeric id (not owner/name heuristics):
#   confirmed : both names resolve to the same repos.id
#   distinct  : both resolve to ids and they differ
#   missing   : old or new is 404
#   unknown   : gh unavailable, error, or missing id
gh_classify_repo_rename() {
  local owner=$1
  local old_name=$2
  local new_name=$3
  local old_lookup=""
  local new_lookup=""
  local old_status=""
  local new_status=""
  local old_id=""
  local new_id=""
  local _full=""

  old_lookup="$(gh_lookup_repo "${owner}/${old_name}")"
  new_lookup="$(gh_lookup_repo "${owner}/${new_name}")"
  IFS=$'\t' read -r old_status old_id _full <<< "$old_lookup"
  IFS=$'\t' read -r new_status new_id _full <<< "$new_lookup"

  if [[ $old_status == "ok" && $new_status == "ok" && -n $old_id && -n $new_id ]]; then
    if [[ $old_id == "$new_id" ]]; then
      printf 'confirmed\n'
    else
      printf 'distinct\n'
    fi
    return 0
  fi
  if [[ $old_status == "missing" || $new_status == "missing" ]]; then
    printf 'missing\n'
    return 0
  fi
  printf 'unknown\n'
}

gh_confirm_repo_rename() {
  [[ $(gh_classify_repo_rename "$1" "$2" "$3") == "confirmed" ]]
}

iter_local_bare_dirs() {
  local exclude=${1:-}
  local candidate=""

  [[ -d ${BARE_HOME:-} ]] || return 0
  while IFS= read -r -d '' candidate; do
    candidate="$(realpath -m -- "$candidate")"
    [[ -n $exclude && $candidate == "$exclude" ]] && continue
    printf '%s\n' "$candidate"
  done < <(find "$BARE_HOME" \( -type d -o -type l \) -name '*.git' -prune -print0 2> /dev/null)
}

worktrees_dir_for_bare() {
  local bare=$1
  local worktrees_base=$2
  local bare_home_abs=""
  local rel=""

  bare="$(realpath -m -- "$bare")"
  bare_home_abs="$(realpath -m -- "$BARE_HOME")"
  rel="${bare#"$bare_home_abs"/}"
  rel="${rel%.git}"
  printf '%s\n' "$(realpath -m -- "$worktrees_base/$rel")"
}

stamped_bare_github_id() {
  git --git-dir="$1" config --get ravn.githubId 2> /dev/null || true
}

# Stamped id, or GitHub lookup of a GitHub-shaped origin (follows transfers).
resolve_bare_github_id() {
  local bare=$1
  local stamped=""
  local ident=""
  local lookup=""
  local status=""
  local id=""
  local _full=""

  stamped="$(stamped_bare_github_id "$bare")"
  if [[ -n $stamped ]]; then
    printf '%s\n' "$stamped"
    return 0
  fi
  ident="$(bare_remote_identity "$bare" || true)"
  is_github_owner_repo "$ident" || return 1
  lookup="$(gh_lookup_repo "$ident")"
  IFS=$'\t' read -r status id _full <<< "$lookup"
  [[ $status == "ok" && -n $id ]] || return 1
  printf '%s\n' "$id"
}

find_bares_with_stamped_github_id() {
  local wanted_id=$1
  local exclude=${2:-}
  local cand=""
  local bid=""

  [[ -n $wanted_id ]] || return 0
  while IFS= read -r cand; do
    [[ -n $cand ]] || continue
    bid="$(stamped_bare_github_id "$cand")"
    [[ $bid == "$wanted_id" ]] || continue
    printf '%s\n' "$cand"
  done < <(iter_local_bare_dirs "$exclude")
}

find_bares_with_github_id() {
  local wanted_id=$1
  local exclude=${2:-}
  local cand=""
  local bid=""

  [[ -n $wanted_id ]] || return 0
  while IFS= read -r cand; do
    [[ -n $cand ]] || continue
    bid="$(resolve_bare_github_id "$cand" || true)"
    [[ $bid == "$wanted_id" ]] || continue
    printf '%s\n' "$cand"
  done < <(iter_local_bare_dirs "$exclude")
}

stamp_bare_github_id() {
  local bare=$1
  local id=$2
  local existing=""

  [[ -n $id && -d $bare ]] || return 0
  existing="$(stamped_bare_github_id "$bare")"
  if [[ -n $existing && $existing != "$id" ]]; then
    print_warn "ravn.githubId ${GRAY}$existing${NC} no coincide con ${GRAY}$id${NC}; no se sobrescribe"
    return 0
  fi
  git --git-dir="$bare" config ravn.githubId "$id" 2> /dev/null || true
}

# Point origin at the canonical owner/name while preserving URL scheme/host.
align_bare_origin_full_name() {
  local bare=$1
  local full_name=$2
  local cur=""
  local new_url=""
  local cur_ident=""
  local host=""

  [[ -n $full_name && -d $bare ]] || return 0
  full_name="${full_name%.git}"
  cur="$(git --git-dir="$bare" config --get remote.origin.url 2> /dev/null || true)"
  [[ -n $cur ]] || return 0
  cur_ident="$(normalize_remote_identity "$cur")"
  [[ ${cur_ident,,} != "${full_name,,}" ]] || return 0

  case "$cur" in
    https://github.com/* | http://github.com/*)
      new_url="https://github.com/${full_name}.git"
      ;;
    git@*:*)
      host="${cur%%:*}"
      new_url="${host}:${full_name}.git"
      ;;
    ssh://git@github.com/*)
      new_url="ssh://git@github.com/${full_name}.git"
      ;;
    *)
      if is_github_owner_repo "$cur_ident"; then
        new_url="$(normalize_repository "$full_name")"
      else
        return 0
      fi
      ;;
  esac

  git --git-dir="$bare" remote set-url origin "$new_url" 2> /dev/null || true
  print_warn "Remote origin alineado a ${GRAY}$full_name${NC} (mismo id de GitHub; no se mueve el bare)"
}

# When the flat bare/worktrees name is already taken by a *different GitHub id*
# (or, without ids, a different owner/name), namespace under <owner>/<repo>.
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
  local wanted_id=""
  local dest_id=""
  local lookup=""
  local status=""
  local _full=""

  wanted="$(normalize_remote_identity "$(normalize_repository "$repository")")"
  [[ $wanted == */* && $wanted != /* ]] || return 1
  owner="${wanted%%/*}"

  if [[ -d $bare_dir || -f ${worktrees_dir}/.git ]]; then
    if [[ -n ${RAVN_WT_GITHUB_ID:-} ]]; then
      wanted_id="$RAVN_WT_GITHUB_ID"
    elif is_github_owner_repo "$wanted"; then
      lookup="$(gh_lookup_repo "$wanted")"
      IFS=$'\t' read -r status wanted_id _full <<< "$lookup"
      [[ $status == "ok" ]] || wanted_id=""
    fi
  fi

  if [[ -d $bare_dir ]]; then
    dest_id="$(resolve_bare_github_id "$bare_dir" || true)"
    if [[ -n $wanted_id && -n $dest_id ]]; then
      if [[ $wanted_id != "$dest_id" ]]; then
        conflict="githubId:$dest_id"
      fi
    else
      identity="$(bare_remote_identity "$bare_dir" || true)"
      if [[ -n $identity && $identity != "$wanted" ]]; then
        conflict="$identity"
      fi
    fi
  fi

  if [[ -z $conflict && -f $worktrees_dir/.git ]]; then
    gitfile="$(< "$worktrees_dir/.git")"
    gitfile="${gitfile//$'\r'/}"
    case $gitfile in
      "gitdir: "*)
        pointer="${gitfile#gitdir: }"
        pointer="${pointer%%/worktrees/*}"
        if [[ -d $pointer ]]; then
          dest_id="$(resolve_bare_github_id "$pointer" || true)"
          identity="$(bare_remote_identity "$pointer" || true)"
          if [[ -n $wanted_id && -n $dest_id && $wanted_id != "$dest_id" ]]; then
            conflict="githubId:$dest_id"
          elif [[ -z $wanted_id || -z $dest_id ]] && [[ -n $identity && $identity != "$wanted" ]]; then
            conflict="$identity"
          fi
        fi
        ;;
    esac
  fi

  [[ -n $conflict ]] || return 1
  # Same owner without ids: leave the dest for identity-based local migrate.
  if [[ $conflict != githubId:* && ${conflict%%/*} == "${owner,,}" ]]; then
    return 1
  fi

  repo_name="$(basename "$bare_dir" .git)"
  printf '%s\t%s\n' "$(dirname "$bare_dir")/$owner/$repo_name.git" "$worktrees_base/$owner/$repo_name"
}

# Reuse an already-existing nested bare when identity or github id matches.
# Prints "<bare>\t<worktrees>" for a single match; returns 1 otherwise.
existing_nested_paths() {
  local repository=$1
  local bare_dir=$2
  local worktrees_base=$3
  local wanted=""
  local wanted_id=""
  local lookup=""
  local status=""
  local _full=""
  local candidate=""
  local identity=""
  local cand_id=""
  local rel=""
  local bare_home_abs=""
  local -a matches=()

  [[ -d $bare_dir ]] && return 1
  wanted="$(normalize_remote_identity "$(normalize_repository "$repository")")"
  [[ $wanted == */* && $wanted != /* ]] || return 1
  if [[ -n ${RAVN_WT_GITHUB_ID:-} ]]; then
    wanted_id="$RAVN_WT_GITHUB_ID"
  fi
  bare_home_abs="$(realpath -m -- "$BARE_HOME")"

  while IFS= read -r candidate; do
    [[ -n $candidate ]] || continue
    [[ $candidate == "$bare_dir" ]] && continue
    [[ $(dirname "$candidate") != "$bare_home_abs" ]] || continue
    identity="$(bare_remote_identity "$candidate" || true)"
    cand_id="$(resolve_bare_github_id "$candidate" || true)"
    if [[ $identity == "$wanted" ]] || [[ -n $wanted_id && $cand_id == "$wanted_id" ]]; then
      matches+=("$candidate")
    fi
  done < <(iter_local_bare_dirs)

  ((${#matches[@]} == 1)) || return 1
  rel="${matches[0]#"$bare_home_abs"/}"
  rel="${rel%.git}"
  printf '%s\t%s\n' "${matches[0]}" "$worktrees_base/$rel"
}

# Collect bares (flat + nested) whose origin identity matches wanted.
find_bares_matching_identity() {
  local wanted=$1
  local new_bare=$2
  local candidate=""
  local identity=""

  while IFS= read -r candidate; do
    [[ -n $candidate ]] || continue
    [[ $candidate == "$new_bare" ]] && continue
    identity="$(bare_remote_identity "$candidate" || true)"
    [[ -n $identity && $identity == "$wanted" ]] || continue
    printf '%s\n' "$candidate"
  done < <(iter_local_bare_dirs "$new_bare")
}

# Find worktrees roots under worktrees_base whose .git points at old_bare.
find_worktrees_pointing_at_bare() {
  local old_bare=$1
  local new_wt=$2
  local worktrees_base=$3
  local candidate=""
  local gitfile=""
  local current=""

  old_bare="$(realpath -m -- "$old_bare")"
  shopt -s nullglob
  for candidate in "$worktrees_base"/*/ "$worktrees_base"/*/*/; do
    candidate="$(realpath -m -- "${candidate%/}")"
    [[ $candidate == "$new_wt" ]] && continue
    gitfile="$candidate/.git"
    [[ -f $gitfile ]] || continue
    current="$(< "$gitfile")"
    current="${current//$'\r'/}"
    if [[ $current == "gitdir: $old_bare" ]]; then
      printf '%s\n' "$candidate"
    fi
  done
  shopt -u nullglob
}

# Also match worktrees folder named after the old bare basename (flat or owner-scoped).
find_worktrees_named_like_bare() {
  local old_bare=$1
  local new_wt=$2
  local worktrees_base=$3
  local old_name=""
  local candidate=""

  old_name="$(basename "$old_bare" .git)"
  shopt -s nullglob
  for candidate in "$worktrees_base/$old_name" "$worktrees_base"/*/"$old_name"; do
    [[ -e $candidate ]] || continue
    candidate="$(realpath -m -- "$candidate")"
    [[ $candidate == "$new_wt" ]] && continue
    printf '%s\n' "$candidate"
  done
  shopt -u nullglob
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

  die "Rename migrate blocked: multiple local bares match ${GRAY}$wanted${NC}. Remediation: leave only one matching bare (same GitHub id), or migrate paths manually."
}

collect_old_worktrees() {
  local old_bare=$1
  local worktrees_dir=$2
  local worktrees_base=$3

  {
    find_worktrees_pointing_at_bare "$old_bare" "$worktrees_dir" "$worktrees_base"
    find_worktrees_named_like_bare "$old_bare" "$worktrees_dir" "$worktrees_base"
  } | awk 'NF' | sort -u
}

move_bare_and_worktrees() {
  local old_bare=$1
  local bare_dir=$2
  local worktrees_dir=$3
  local worktrees_base=$4
  local -a old_wts=()
  local old_wt=""
  local same=0

  mapfile -t old_wts < <(collect_old_worktrees "$old_bare" "$worktrees_dir" "$worktrees_base")

  if [[ -e $worktrees_dir ]]; then
    same=0
    for old_wt in "${old_wts[@]}"; do
      [[ $old_wt == "$worktrees_dir" ]] && same=1
    done
    if ((same == 0)); then
      die_rename_collision "$worktrees_dir" "path already exists"
    fi
  fi

  print_warn "Moving bare ${GRAY}$old_bare → $bare_dir${NC}"
  mkdir -p "$(dirname "$bare_dir")"
  mv -- "$old_bare" "$bare_dir"

  for old_wt in "${old_wts[@]}"; do
    if [[ $old_wt != "$worktrees_dir" && -e $old_wt ]]; then
      if [[ -e $worktrees_dir ]]; then
        die_rename_collision "$worktrees_dir" "cannot move $old_wt"
      fi
      print_warn "Moving worktrees ${GRAY}$old_wt → $worktrees_dir${NC}"
      mkdir -p "$(dirname "$worktrees_dir")"
      mv -- "$old_wt" "$worktrees_dir"
    fi
  done

  if [[ -d $worktrees_dir ]]; then
    rewrite_gitdirs_after_bare_mv "$old_bare" "$bare_dir" "$worktrees_dir"
    print_success "Rewrote gitdir pointers for ${GRAY}$worktrees_dir${NC}"
  fi
}

# Adopt an existing checkout of the same GitHub id: reuse, align URL, or mv on rename.
# On success sets ADOPT_LAYOUT_BARE and ADOPT_LAYOUT_WT (not a subshell — die must abort clone).
# Returns 1 when there is no id match (caller continues with identity/fresh clone).
# Dies on ambiguous id or dest occupied by another checkout.
adopt_github_id_layout() {
  local repository=$1
  local bare_dir=$2
  local worktrees_dir=$3
  local worktrees_base=$4
  local no_move=${5:-0}
  local wanted=""
  local lookup=""
  local status=""
  local req_id=""
  local req_full=""
  local -a matches=()
  local old_bare=""
  local old_name=""
  local new_name=""
  local old_wt=""
  local dest_id=""
  local id_or_empty=""
  local full_or_empty=""

  wanted="$(normalize_remote_identity "$(normalize_repository "$repository")")"
  is_github_owner_repo "$wanted" || return 1
  new_name="$(basename "$bare_dir" .git)"

  # --no-rename-migrate: no GitHub API, no moves. Reuse by stamped id + env id only.
  if [[ $no_move == "1" ]]; then
    [[ -n ${RAVN_WT_GITHUB_ID:-} ]] || return 1
    req_id="$RAVN_WT_GITHUB_ID"
    req_full="$wanted"
    mapfile -t matches < <(find_bares_with_stamped_github_id "$req_id")
    if ((${#matches[@]} == 0)); then
      return 1
    fi
    if ((${#matches[@]} > 1)); then
      die_rename_ambiguous "githubId=$req_id ($wanted)"
    fi
    old_bare="${matches[0]}"
    align_bare_origin_full_name "$old_bare" "$req_full"
    stamp_bare_github_id "$old_bare" "$req_id"
    print_info "Rename migrate desactivado; reutilizo ${GRAY}$old_bare${NC} (githubId=${GRAY}$req_id${NC})"
    ADOPT_LAYOUT_BARE="$old_bare"
    ADOPT_LAYOUT_WT="$(worktrees_dir_for_bare "$old_bare" "$worktrees_base")"
    return 0
  fi

  if [[ -n ${RAVN_WT_GITHUB_ID:-} ]]; then
    req_id="$RAVN_WT_GITHUB_ID"
    req_full="$wanted"
  fi
  lookup="$(gh_lookup_repo "$wanted")"
  IFS=$'\t' read -r status id_or_empty full_or_empty <<< "$lookup"
  case "$status" in
    missing)
      print_warn "GitHub 404 para ${GRAY}$wanted${NC}: no se borra ningún bare ni worktree local"
      return 1
      ;;
    ok)
      if [[ -n $req_id && $req_id != "$id_or_empty" ]]; then
        print_warn "RAVN_WT_GITHUB_ID=${GRAY}$req_id${NC} no coincide con GitHub id ${GRAY}$id_or_empty${NC}; uso el id de GitHub"
      fi
      req_id="$id_or_empty"
      req_full="$full_or_empty"
      ;;
    *)
      [[ -n $req_id ]] || return 1
      ;;
  esac

  mapfile -t matches < <(find_bares_with_github_id "$req_id")
  if ((${#matches[@]} == 0)); then
    # Unstamped local/file remotes: confirm owner/<bare-basename> resolves to the same id.
    # Never used for GitHub-shaped origins (those already went through resolve_bare_github_id).
    local cand="" cand_ident="" bname="" blookup="" bstatus="" bid="" _bfull=""
    local owner="${wanted%%/*}"
    while IFS= read -r cand; do
      [[ -n $cand ]] || continue
      [[ -n $(stamped_bare_github_id "$cand") ]] && continue
      cand_ident="$(bare_remote_identity "$cand" || true)"
      is_github_owner_repo "$cand_ident" && continue
      bname="$(basename "$cand" .git)"
      [[ ${bname,,} == "${new_name,,}" ]] && continue
      blookup="$(gh_lookup_repo "${owner}/${bname}")"
      IFS=$'\t' read -r bstatus bid _bfull <<< "$blookup"
      [[ $bstatus == "ok" && $bid == "$req_id" ]] || continue
      matches+=("$cand")
    done < <(iter_local_bare_dirs)
  fi
  if ((${#matches[@]} == 0)); then
    return 1
  fi
  if ((${#matches[@]} > 1)); then
    die_rename_ambiguous "githubId=$req_id ($wanted)"
  fi

  old_bare="${matches[0]}"
  old_name="$(basename "$old_bare" .git)"
  old_wt="$(worktrees_dir_for_bare "$old_bare" "$worktrees_base")"

  if [[ -d $bare_dir ]]; then
    dest_id="$(resolve_bare_github_id "$bare_dir" || true)"
    if [[ $(realpath -m -- "$bare_dir") == "$old_bare" || $dest_id == "$req_id" ]]; then
      align_bare_origin_full_name "$old_bare" "$req_full"
      stamp_bare_github_id "$old_bare" "$req_id"
      ADOPT_LAYOUT_BARE="$old_bare"
      ADOPT_LAYOUT_WT="$(worktrees_dir_for_bare "$old_bare" "$worktrees_base")"
      return 0
    fi
    die_rename_collision "$bare_dir" "different GitHub id ${dest_id:-unknown}"
  fi

  # Owner-only transfer (same basename): keep path, update remote.
  if [[ ${old_name,,} == "${new_name,,}" ]]; then
    align_bare_origin_full_name "$old_bare" "$req_full"
    stamp_bare_github_id "$old_bare" "$req_id"
    print_info "Mismo repositorio (githubId=${GRAY}$req_id${NC}); cambió el dueño/etiqueta, se conserva ${GRAY}$old_bare${NC}"
    ADOPT_LAYOUT_BARE="$old_bare"
    ADOPT_LAYOUT_WT="$old_wt"
    return 0
  fi

  if [[ $no_move == "1" ]]; then
    align_bare_origin_full_name "$old_bare" "$req_full"
    stamp_bare_github_id "$old_bare" "$req_id"
    print_info "Rename migrate desactivado; reutilizo ${GRAY}$old_bare${NC} (githubId=${GRAY}$req_id${NC})"
    ADOPT_LAYOUT_BARE="$old_bare"
    ADOPT_LAYOUT_WT="$old_wt"
    return 0
  fi

  print_info "gh confirmó el mismo githubId=${GRAY}$req_id${NC} (${GRAY}$old_name → $new_name${NC})"
  move_bare_and_worktrees "$old_bare" "$bare_dir" "$worktrees_dir" "$worktrees_base"
  align_bare_origin_full_name "$bare_dir" "$req_full"
  stamp_bare_github_id "$bare_dir" "$req_id"
  ADOPT_LAYOUT_BARE="$bare_dir"
  ADOPT_LAYOUT_WT="$worktrees_dir"
  return 0
}

# Identity-only migrate for local/file remotes (same origin URL, different basename).
# Never treats same-owner/different-name GitHub bares as rename candidates.
maybe_migrate_renamed_repository() {
  local repository=$1
  local bare_dir=$2
  local worktrees_dir=$3
  local worktrees_base=$4
  local identity_line=""
  local wanted=""
  local -a candidates=()

  if [[ ${RAVN_WT_NO_RENAME_MIGRATE:-0} == "1" ]]; then
    return 0
  fi

  wanted="$(normalize_remote_identity "$(normalize_repository "$repository")")"

  if [[ -d $bare_dir ]]; then
    identity_line="$(bare_remote_identity "$bare_dir" || true)"
    if [[ -n $identity_line && $identity_line != "$wanted" ]]; then
      die_rename_collision "$bare_dir" "different remote identity $identity_line"
    fi
    return 0
  fi

  mapfile -t candidates < <(find_bares_matching_identity "$wanted" "$bare_dir")
  if is_github_owner_repo "$wanted"; then
    local wanted_lookup="" wanted_status="" wanted_id="" _wf="" cand="" cand_id=""
    local -a id_ok=()
    wanted_lookup="$(gh_lookup_repo "$wanted")"
    IFS=$'\t' read -r wanted_status wanted_id _wf <<< "$wanted_lookup"
    for cand in "${candidates[@]}"; do
      cand_id="$(stamped_bare_github_id "$cand")"
      if [[ $wanted_status == "ok" && -n $cand_id && $cand_id != "$wanted_id" ]]; then
        continue
      fi
      id_ok+=("$cand")
    done
    candidates=("${id_ok[@]}")
  fi
  ((${#candidates[@]} == 0)) && return 0
  if ((${#candidates[@]} > 1)); then
    die_rename_ambiguous "$wanted"
  fi

  print_info "Migrating unambiguous local bare ${GRAY}${candidates[0]} → $bare_dir${NC}"
  move_bare_and_worktrees "${candidates[0]}" "$bare_dir" "$worktrees_dir" "$worktrees_base"
}

# Migrate a local bare + worktrees after an O(1) match on GitHub numeric repo ID.
# Returns 0 if migrated, 1 if skipped due to collision or invalid paths.
# Same basename (owner transfer): updates origin and returns 0 without moving.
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
  local old_name=""
  local new_name=""
  local full_name=""

  old_bare="$(realpath -m -- "$old_bare")"
  new_bare="$(realpath -m -- "$new_bare")"
  new_worktrees_dir="$(realpath -m -- "$new_worktrees_dir")"

  [[ -d $old_bare ]] || return 1
  old_name="$(basename "$old_bare" .git)"
  new_name="$(basename "$new_bare" .git)"

  if [[ -n $new_repo_url ]]; then
    full_name="$(normalize_remote_identity "$new_repo_url")"
    if is_github_owner_repo "$full_name"; then
      align_bare_origin_full_name "$old_bare" "$full_name"
    else
      git --git-dir="$old_bare" remote set-url origin "$new_repo_url" 2> /dev/null || true
    fi
  fi

  if [[ $old_bare == "$new_bare" || ${old_name,,} == "${new_name,,}" ]]; then
    return 0
  fi

  if [[ -e $new_bare ]]; then
    print_warn "O(1) rename skipped: destination bare already exists (${GRAY}$new_bare${NC})"
    return 1
  fi

  mapfile -t old_wts < <(collect_old_worktrees "$old_bare" "$new_worktrees_dir" "$worktrees_base")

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
