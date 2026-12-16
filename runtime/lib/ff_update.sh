#!/usr/bin/env bash
# Safe fast-forward updates for existing worktrees in a bare repository.
# Only updates clean worktrees with ahead == 0 and behind > 0, recording a
# backup ref before merging and never running git reset --hard.

if [[ ${_FF_UPDATE_SOURCED:-0} -eq 1 ]]; then
  # shellcheck disable=SC2317
  return 0 2> /dev/null || exit 0
fi
readonly _FF_UPDATE_SOURCED=1

ff_update_worktrees() {
  local bare_dir=$1
  local dry_run=$2
  local -n ff_ref=$3
  local -n uptodate_ref=$4
  local -n dirty_ref=$5
  local -n diverged_ref=$6
  local -n err_ref=$7

  local wt=""
  local line=""
  local is_bare=0
  local is_detached=0

  _ff_flush_worktree() {
    local target=$1
    local bare_flag=$2
    local detached_flag=$3
    local branch=""
    local upstream=""
    local counts=""
    local ahead=0
    local behind=0
    local local_rev=""
    local ts=""
    local safe_branch=""
    local wt_status=""

    [[ -n $target ]] || return 0
    ((bare_flag == 1)) && return 0
    [[ $target == "$bare_dir" ]] && return 0
    [[ -d $target ]] || return 0
    ((detached_flag == 1)) && return 0

    branch="$(git -C "$target" symbolic-ref --short -q HEAD 2> /dev/null || true)"
    [[ -n $branch ]] || return 0

    upstream="$(git -C "$target" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2> /dev/null || true)"
    [[ -n $upstream ]] || return 0

    counts="$(git -C "$target" rev-list --left-right --count "HEAD...$upstream" 2> /dev/null || true)"
    [[ -n $counts ]] || return 0
    read -r ahead behind <<< "$counts"

    if ((behind == 0)); then
      uptodate_ref+=("$branch")
      return 0
    fi

    if ((ahead > 0)); then
      diverged_ref+=("$branch (+$ahead/-$behind)")
      print_warn "Skipped diverged ${CYAN}$branch${NC} ${GRAY}(+$ahead/-$behind)${NC}"
      return 0
    fi

    wt_status="$(git -C "$target" status --porcelain 2> /dev/null || true)"
    if [[ -n $wt_status ]]; then
      dirty_ref+=("$branch")
      print_warn "Skipped dirty ${CYAN}$branch${NC}"
      return 0
    fi

    if ((dry_run == 1)); then
      ff_ref+=("$branch (+$behind)")
      print_info "[dry-run] Would fast-forward ${CYAN}$branch${NC} (+$behind from $upstream)"
      return 0
    fi

    local_rev="$(git -C "$target" rev-parse HEAD 2> /dev/null || true)"
    ts="$(date +%Y%m%d%H%M%S)"
    safe_branch="${branch//\//-}"
    if [[ -n $local_rev ]]; then
      git --git-dir="$bare_dir" update-ref "refs/ravn-wt/backup/${safe_branch}/${ts}" "$local_rev" 2> /dev/null || true
    fi

    if git -C "$target" merge --ff-only --quiet "$upstream" > /dev/null 2>&1; then
      ff_ref+=("$branch (+$behind)")
      print_step "Fast-forwarded ${CYAN}$branch${NC} (+$behind)"
    else
      err_ref+=("$branch")
      print_warn "Fast-forward failed for ${CYAN}$branch${NC} from $upstream"
    fi
  }

  while IFS= read -r line || [[ -n $line ]]; do
    case "$line" in
      "worktree "*)
        _ff_flush_worktree "$wt" "$is_bare" "$is_detached"
        wt="${line#worktree }"
        is_bare=0
        is_detached=0
        ;;
      "bare")
        is_bare=1
        ;;
      "detached")
        is_detached=1
        ;;
      "")
        _ff_flush_worktree "$wt" "$is_bare" "$is_detached"
        wt=""
        is_bare=0
        is_detached=0
        ;;
    esac
  done < <(git --git-dir="$bare_dir" worktree list --porcelain 2> /dev/null || true)
  _ff_flush_worktree "$wt" "$is_bare" "$is_detached"
}
