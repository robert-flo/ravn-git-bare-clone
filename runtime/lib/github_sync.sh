#!/usr/bin/env bash
# Native GitHub fleet synchronization for ravn-wt (clone + fetch --prune +
# prune clean orphans + safe --ff-only updates across all non-archived repos).

if [[ ${_GITHUB_SYNC_SOURCED:-0} -eq 1 ]]; then
  # shellcheck disable=SC2317
  return 0 2> /dev/null || exit 0
fi
readonly _GITHUB_SYNC_SOURCED=1

github_sync_usage() {
  cat << 'EOF'

Usage:
  ravn-wt sync [clone-options] <repository>
  ravn-wt sync --github [options]
  ravn-wt sync --github --list [--owner <login>] [--only <glob>]
  ravn-wt sync --github --status

Single-repository mode:
  Delegates to `ravn-wt clone` (fetch --prune, prune clean orphans unless
  --no-prune, create missing worktrees, and optionally --ff-only).
  Safety guards protect dirty, locked, current-dir, outside-root, local-only,
  and default-branch worktrees; orphan branches use git branch -D for
  squash-merge compatibility.

GitHub fleet mode (--github / --all):
  Discovers all non-archived repositories from GitHub (owner first, then all
  organizations via `gh api`), runs `ravn-wt clone --ff-only --no-rename-migrate`
  with shared flock coordination, parallelizes unique basenames, and serializes
  basename collisions so owner repos keep flat names.

Options (fleet mode):
  --github, --all            Sync all non-archived GitHub repositories
  --list                     List discovered repositories and exit
  --status                   Show local bare/worktree/log/systemd status
  --dry-run                  Preview actions without modifying disk
  -j, --jobs <N>             Parallel workers for unique basenames (default: 4)
  --owner <login>            Filter repositories by GitHub owner or org
  --only <glob>              Filter repositories by owner/repo glob pattern
  --no-prune                 Pass --no-prune (keep orphan worktrees/branches)
  --strict                   Exit non-zero if offline, unauthenticated, or on errors
  --from-systemd             Systemd invocation (notify on changes or errors)
  --no-notify                Disable desktop notifications
  --config <path>            Config file (default: ~/.config/ravn-wt/sync.conf)
  -b, --bare-dir <path>      Override bare repositories base directory
  -w, --worktrees-dir <path> Override worktrees base directory
  --timeout <seconds>        Per-repository timeout in seconds (default: 300)
  -h, --help                 Show this help and exit

Environment overrides:
  RAVN_HOME_REPOS_ROOT       Root directory (default: /z-home-repos or ~/z-home-repos)
  RAVN_WT_SYNC_CONFIG        Override config file path
  RAVN_WT_SYNC_STATE_DIR     Override state/log directory
  RAVN_WT_REPO_LIST_FILE     Read owner/repo or URLs from file (offline/tests)
  RAVN_WT_SKIP_SSH_CHECK=1   Skip SSH connectivity preflight check

EOF
  exit 0
}

_gs_init_log() {
  local log_dir
  log_dir="$(dirname "$GS_LOG_FILE")"
  mkdir -p "$log_dir" 2> /dev/null || true
  if [[ -f $GS_LOG_FILE ]]; then
    local lines
    lines="$(wc -l < "$GS_LOG_FILE" 2> /dev/null || echo 0)"
    if ((lines > 2000)); then
      tail -n 1000 "$GS_LOG_FILE" > "${GS_LOG_FILE}.tmp" 2> /dev/null &&
        mv -f "${GS_LOG_FILE}.tmp" "$GS_LOG_FILE" 2> /dev/null || true
    fi
  fi
}

_gs_log() {
  local level=$1
  shift
  local msg="$*"
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  printf '[%s] [%s] %s\n' "$ts" "$level" "$msg" >> "$GS_LOG_FILE" 2> /dev/null || true

  case "$level" in
    OK) printf '%s[%s]%s %s\n' "${GREEN:-}" "$level" "${NC:-}" "$msg" ;;
    WARN) printf '%s[%s]%s %s\n' "${YELLOW:-}" "$level" "${NC:-}" "$msg" >&2 ;;
    ERROR) printf '%s[%s]%s %s\n' "${RED:-}" "$level" "${NC:-}" "$msg" >&2 ;;
    *) printf '[%s] %s\n' "$level" "$msg" ;;
  esac
}

_gs_notify() {
  local title=$1
  local body=$2
  local urgency=${3:-normal}
  ((GS_NO_NOTIFY == 1)) && return 0
  command -v notify-send > /dev/null 2>&1 || return 0
  notify-send -u "$urgency" -a "ravn-wt" "$title" "$body" 2> /dev/null || true
}

_gs_load_config() {
  local cfg_path=$1
  [[ -r $cfg_path ]] || return 0

  local raw_line key val
  while IFS= read -r raw_line || [[ -n $raw_line ]]; do
    raw_line="${raw_line%%#*}"
    raw_line="${raw_line#"${raw_line%%[![:space:]]*}"}"
    raw_line="${raw_line%"${raw_line##*[![:space:]]}"}"
    [[ -n $raw_line && $raw_line == *=* ]] || continue

    key="${raw_line%%=*}"
    val="${raw_line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    val="${val#"${val%%[![:space:]]*}"}"
    if [[ $val == \"*\" && $val == *\" ]]; then
      val="${val:1:${#val}-2}"
    elif [[ $val == \'*\' && $val == *\' ]]; then
      val="${val:1:${#val}-2}"
    fi

    case "$key" in
      JOBS) GS_JOBS="$val" ;;
      TIMEOUT) GS_TIMEOUT="$val" ;;
      OWNER) GS_OWNER_FILTER="$val" ;;
      ONLY) GS_ONLY_PATTERN="$val" ;;
      NO_PRUNE) GS_NO_PRUNE="$val" ;;
      NOTIFY)
        [[ $val == "0" || $val == "false" ]] && GS_NO_NOTIFY=1 || GS_NO_NOTIFY=0
        ;;
      SYSTEMD_UNIT) GS_SYSTEMD_UNIT="$val" ;;
      LOCK_FILE) GS_LOCK_FILE="$val" ;;
      LOG_FILE) GS_LOG_FILE="$val" ;;
    esac
  done < "$cfg_path"
}

_gs_repo_basename() {
  local spec=${1%/}
  spec="${spec##*/}"
  spec="${spec##*:}"
  spec="${spec%.git}"
  printf '%s\n' "$spec"
}

_gs_discover_repos() {
  local -a raw_repos=()
  local line org

  if [[ -n ${RAVN_WT_REPO_LIST_FILE:-} ]]; then
    if [[ ! -r $RAVN_WT_REPO_LIST_FILE ]]; then
      _gs_log ERROR "Cannot read RAVN_WT_REPO_LIST_FILE=$RAVN_WT_REPO_LIST_FILE"
      return 1
    fi
    while IFS= read -r line || [[ -n $line ]]; do
      line="${line%%#*}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      [[ -n $line ]] && raw_repos+=("$line")
    done < "$RAVN_WT_REPO_LIST_FILE"
  else
    # 1. Owner repos first so owner wins flat bare/worktree names on collisions
    while IFS= read -r line; do
      [[ -n $line ]] && raw_repos+=("$line")
    done < <(
      "$GS_GH_BIN" api '/user/repos?per_page=100&affiliation=owner' --paginate \
        --jq '.[] | select(.archived == false) | .full_name' | LC_ALL=C sort -u
    )

    # 2. All user organizations (non-archived)
    while IFS= read -r org; do
      [[ -n $org ]] || continue
      while IFS= read -r line; do
        [[ -n $line ]] && raw_repos+=("$line")
      done < <(
        "$GS_GH_BIN" api "/orgs/${org}/repos?per_page=100" --paginate \
          --jq '.[] | select(.archived == false) | .full_name' 2> /dev/null | LC_ALL=C sort -u
      )
    done < <(
      "$GS_GH_BIN" api '/user/orgs?per_page=100' --paginate --jq '.[].login' | LC_ALL=C sort -u
    )
  fi

  local -A seen=()
  local key owner_part
  for line in "${raw_repos[@]}"; do
    key="${line,,}"
    [[ -n ${seen[$key]:-} ]] && continue
    seen["$key"]=1

    if [[ -n $GS_OWNER_FILTER ]]; then
      owner_part="${line%%/*}"
      [[ ${owner_part,,} == "${GS_OWNER_FILTER,,}" ]] || continue
    fi
    if [[ -n $GS_ONLY_PATTERN ]]; then
      # shellcheck disable=SC2053
      [[ $line == $GS_ONLY_PATTERN ]] || continue
    fi
    printf '%s\n' "$line"
  done
}

_gs_preflight() {
  if ! command -v git > /dev/null 2>&1; then
    _gs_log ERROR "git not found in PATH."
    return 1
  fi
  if [[ ! -d $RAVN_HOME_REPOS_ROOT ]]; then
    if ! mkdir -p "$RAVN_HOME_REPOS_ROOT" 2> /dev/null; then
      _gs_log WARN "Cannot access or create $RAVN_HOME_REPOS_ROOT."
      return 2
    fi
  fi
  if [[ ! -w $RAVN_HOME_REPOS_ROOT ]]; then
    _gs_log WARN "No write permission on $RAVN_HOME_REPOS_ROOT."
    return 2
  fi

  if [[ -z ${RAVN_WT_REPO_LIST_FILE:-} ]]; then
    if ! command -v "$GS_GH_BIN" > /dev/null 2>&1; then
      _gs_log WARN "'$GS_GH_BIN' not found in PATH; skipping sync."
      return 2
    fi
    if ! "$GS_GH_BIN" auth status > /dev/null 2>&1; then
      _gs_log WARN "gh is not authenticated for $(whoami); skipping sync."
      return 2
    fi
    if [[ ${RAVN_WT_SKIP_SSH_CHECK:-0} != "1" ]]; then
      local ssh_out
      ssh_out="$(ssh -o BatchMode=yes -o ConnectTimeout=8 -T git@github.com 2>&1 || true)"
      if [[ $ssh_out != *"successfully authenticated"* ]]; then
        _gs_log WARN "SSH to git@github.com unavailable (offline or key missing); skipping sync."
        return 2
      fi
    fi
  fi
  return 0
}

_gs_sync_one() {
  local spec=$1
  local result_file=$2
  local -a cmd=(
    env RAVN_WT_MACHINE_SUMMARY=1 RAVN_WT_NO_RENAME_MIGRATE=1
    "$GS_CLONE_SCRIPT" --ff-only --no-rename-migrate
    -b "$BARE_HOME" -w "$WORKTREES_HOME"
  )
  ((GS_NO_PRUNE == 1)) && cmd+=(--no-prune)
  ((GS_DRY_RUN == 1)) && cmd+=(--dry-run)
  cmd+=("$spec")

  local out="" rc=0
  if command -v timeout > /dev/null 2>&1; then
    out="$(timeout "$GS_TIMEOUT" "${cmd[@]}" 2>&1)" || rc=$?
  else
    out="$("${cmd[@]}" 2>&1)" || rc=$?
  fi

  local cloned=0 ff=0 uptodate=0 dirty=0 diverged=0 err=0
  local summary_line=""
  summary_line="$(printf '%s\n' "$out" | grep '^RAVN_WT_SYNC_RESULT ' | tail -n 1 || true)"
  if [[ -n $summary_line ]]; then
    local kv k v
    for kv in $summary_line; do
      [[ $kv == *=* ]] || continue
      k="${kv%%=*}"
      v="${kv#*=}"
      case "$k" in
        cloned) cloned="$v" ;;
        ff) ff="$v" ;;
        uptodate) uptodate="$v" ;;
        dirty) dirty="$v" ;;
        diverged) diverged="$v" ;;
        err) err="$v" ;;
      esac
    done
  fi

  if ((rc != 0 && err == 0)); then
    err=1
  fi

  if ((err > 0)); then
    _gs_log ERROR "$spec: ravn-wt clone falló (código $rc): $(printf '%s' "$out" | grep -v '^RAVN_WT_SYNC_RESULT ' | tail -n 3 | tr '\n' ' ')"
  elif ((GS_DRY_RUN == 1)); then
    if ((cloned > 0)); then
      _gs_log INFO "[dry-run] clonar $spec -> $BARE_HOME / $WORKTREES_HOME"
    elif ((ff > 0)); then
      _gs_log INFO "[dry-run] $spec: fast-forward en $ff worktree(s)"
    fi
  else
    ((cloned > 0)) && _gs_log OK "$spec: clonado vía ravn-wt"
    ((ff > 0)) && _gs_log OK "$spec: actualizado ($ff worktree(s) ff-only)"
    ((dirty > 0)) && _gs_log WARN "$spec: $dirty worktree(s) sucio(s) omitido(s) intacto(s)"
    ((diverged > 0)) && _gs_log WARN "$spec: $diverged worktree(s) divergido(s) omitido(s) intacto(s)"
  fi

  printf '%d %d %d %d %d %d\n' "$cloned" "$ff" "$uptodate" "$dirty" "$diverged" "$err" > "$result_file"
}

_gs_cmd_list() {
  _gs_init_log
  local pre_rc=0
  _gs_preflight || pre_rc=$?
  if ((pre_rc != 0)); then
    ((pre_rc == 2 && GS_STRICT == 0)) && return 0
    return 1
  fi
  _gs_discover_repos
}

_gs_cmd_status() {
  local bare_count=0 wt_count=0
  if [[ -d $BARE_HOME ]]; then
    bare_count="$(find "$BARE_HOME" -maxdepth 2 -type d -name '*.git' 2> /dev/null | wc -l | tr -d ' ')"
  fi
  if [[ -d $WORKTREES_HOME ]]; then
    wt_count="$(find "$WORKTREES_HOME" -maxdepth 6 -type f -name '.git' -exec grep -l '/worktrees/' {} + 2> /dev/null | wc -l | tr -d ' ')"
  fi
  printf '%sravn-wt sync — Estado%s\n' "${WHITE:-}" "${NC:-}"
  printf '  Raíz:         %s\n' "$RAVN_HOME_REPOS_ROOT"
  printf '  Bares (.git): %s (%s)\n' "$bare_count" "$BARE_HOME"
  printf '  Worktrees:    %s (%s)\n' "$wt_count" "$WORKTREES_HOME"
  printf '  Log:          %s\n' "$GS_LOG_FILE"
  if [[ -f $GS_LOG_FILE ]]; then
    printf '  Última línea: %s\n' "$(tail -n 1 "$GS_LOG_FILE")"
  fi
  if command -v systemctl > /dev/null 2>&1; then
    local timer_state svc_state
    timer_state="$(systemctl --user is-active "${GS_SYSTEMD_UNIT}.timer" 2> /dev/null || true)"
    svc_state="$(systemctl --user is-active "${GS_SYSTEMD_UNIT}.service" 2> /dev/null || true)"
    timer_state="${timer_state:-inactive}"
    svc_state="${svc_state:-inactive}"
    printf '  Timer user:   %s (service: %s)\n' "$timer_state" "$svc_state"
  fi
}

_gs_cmd_sync() {
  _gs_init_log

  local pre_rc=0
  _gs_preflight || pre_rc=$?
  if ((pre_rc != 0)); then
    ((pre_rc == 2 && GS_STRICT == 0)) && return 0
    return 1
  fi

  local lock_path="$GS_LOCK_FILE"
  mkdir -p "$(dirname "$lock_path")" 2> /dev/null || lock_path="${XDG_RUNTIME_DIR:-/tmp}/ravn-wt-sync.lock"
  if ! touch "$lock_path" 2> /dev/null; then
    lock_path="${XDG_RUNTIME_DIR:-/tmp}/ravn-wt-sync.lock"
    touch "$lock_path"
  fi
  chmod 660 "$lock_path" 2> /dev/null || true

  exec 9> "$lock_path"
  if ! flock -n 9; then
    _gs_log INFO "Otra instancia de ravn-wt sync ya está en curso ($lock_path); saliendo sin interferir."
    return 0
  fi

  local -a repos=()
  mapfile -t repos < <(_gs_discover_repos)
  local total="${#repos[@]}"
  if ((total == 0)); then
    _gs_log INFO "No se encontraron repositorios para sincronizar."
    return 0
  fi

  _gs_log INFO "Iniciando sincronización de $total repositorio(s) en $RAVN_HOME_REPOS_ROOT (jobs=$GS_JOBS, dry_run=$GS_DRY_RUN)..."

  local -A base_counts=()
  local spec b
  for spec in "${repos[@]}"; do
    b="$(_gs_repo_basename "$spec")"
    base_counts["${b,,}"]=$((${base_counts["${b,,}"]:-0} + 1))
  done

  local -a unique_repos=()
  local -a colliding_repos=()
  for spec in "${repos[@]}"; do
    b="$(_gs_repo_basename "$spec")"
    if ((base_counts["${b,,}"] > 1)); then
      colliding_repos+=("$spec")
    else
      unique_repos+=("$spec")
    fi
  done

  local work_dir
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ravn-wt-sync.XXXXXX")"
  trap 'rm -rf -- "${work_dir:-}"' RETURN

  local idx=0 active=0
  for spec in "${unique_repos[@]}"; do
    idx=$((idx + 1))
    if ((GS_JOBS > 1)); then
      _gs_sync_one "$spec" "$work_dir/$idx.res" &
      active=$((active + 1))
      if ((active >= GS_JOBS)); then
        wait -n 2> /dev/null || true
        active=$((active - 1))
      fi
    else
      _gs_sync_one "$spec" "$work_dir/$idx.res"
    fi
  done
  wait

  for spec in "${colliding_repos[@]}"; do
    idx=$((idx + 1))
    _gs_sync_one "$spec" "$work_dir/$idx.res"
  done

  local tot_cloned=0 tot_ff=0 tot_up=0 tot_dirty=0 tot_div=0 tot_err=0
  local c f u d v e res_file
  shopt -s nullglob
  for res_file in "$work_dir"/*.res; do
    read -r c f u d v e < "$res_file"
    tot_cloned=$((tot_cloned + c))
    tot_ff=$((tot_ff + f))
    tot_up=$((tot_up + u))
    tot_dirty=$((tot_dirty + d))
    tot_div=$((tot_div + v))
    tot_err=$((tot_err + e))
  done
  shopt -u nullglob

  local summary="Repos: $total | Clonados: $tot_cloned | Actualizados (ff): $tot_ff | Al día: $tot_up | Sucios: $tot_dirty | Divergidos: $tot_div | Errores: $tot_err"
  if ((tot_err > 0)); then
    _gs_log WARN "Sincronización finalizada con errores. $summary"
    _gs_notify "⚠️ ravn-wt sync: $tot_err error(es)" "$summary" "critical"
    ((GS_STRICT == 1)) && return 1
    return 0
  fi

  _gs_log OK "Sincronización finalizada. $summary"
  if ((GS_DRY_RUN == 0 && (tot_cloned > 0 || tot_ff > 0 || tot_dirty > 0 || tot_div > 0))); then
    if ((GS_FROM_SYSTEMD == 1 || tot_cloned > 0 || tot_ff > 0)); then
      _gs_notify "📦 ravn-wt sync completado" "$summary" "normal"
    fi
  fi
  return 0
}

github_sync_main() {
  GS_CLONE_SCRIPT="${RUNTIME_DIR}/scripts/clone"
  GS_GH_BIN="${RAVN_WT_GH_BIN:-gh}"
  GS_STATE_DIR="${RAVN_WT_SYNC_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ravn-wt}"
  GS_LOG_FILE="$GS_STATE_DIR/sync.log"
  GS_LOCK_FILE="${RAVN_HOME_REPOS_ROOT%/}/.ravn-wt-sync.lock"
  GS_SYSTEMD_UNIT="rf-repos-sync"
  GS_JOBS="${RAVN_WT_SYNC_JOBS:-4}"
  GS_TIMEOUT="${RAVN_WT_SYNC_TIMEOUT:-300}"
  GS_OWNER_FILTER=""
  GS_ONLY_PATTERN=""
  GS_DRY_RUN=0
  GS_NO_PRUNE=0
  GS_STRICT=0
  GS_FROM_SYSTEMD=0
  GS_NO_NOTIFY="${RAVN_WT_NO_NOTIFY:-0}"
  GS_ACTION="sync"

  local cfg_path="${RAVN_WT_SYNC_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/ravn-wt/sync.conf}"

  # Pre-scan for --config so CLI flags always override config file values
  local -a orig_args=("$@")
  local i=0
  while ((i < ${#orig_args[@]})); do
    if [[ ${orig_args[$i]} == "--config" ]]; then
      ((i + 1 < ${#orig_args[@]})) || die "--config requires a file path"
      cfg_path="${orig_args[$((i + 1))]}"
      i=$((i + 2))
      continue
    fi
    i=$((i + 1))
  done

  _gs_load_config "$cfg_path"

  while (($# > 0)); do
    case "$1" in
      -h | --help) github_sync_usage ;;
      --github | --all) ;;
      --list) GS_ACTION="list" ;;
      --status) GS_ACTION="status" ;;
      --dry-run) GS_DRY_RUN=1 ;;
      --no-prune) GS_NO_PRUNE=1 ;;
      --strict) GS_STRICT=1 ;;
      --from-systemd) GS_FROM_SYSTEMD=1 ;;
      --no-notify) GS_NO_NOTIFY=1 ;;
      --config)
        shift
        ;;
      -j | --jobs)
        [[ -n ${2-} && ${2} =~ ^[1-9][0-9]*$ ]] || die "$1 requires a positive integer"
        GS_JOBS="$2"
        shift
        ;;
      --owner)
        [[ -n ${2-} ]] || die "$1 requires an owner name"
        GS_OWNER_FILTER="$2"
        shift
        ;;
      --only)
        [[ -n ${2-} ]] || die "$1 requires a pattern"
        GS_ONLY_PATTERN="$2"
        shift
        ;;
      --timeout)
        [[ -n ${2-} && ${2} =~ ^[1-9][0-9]*$ ]] || die "$1 requires a positive integer"
        GS_TIMEOUT="$2"
        shift
        ;;
      -b | --bare-dir)
        [[ -n ${2-} && ${2} != -* ]] || die "$1 requires a bare dir path"
        BARE_HOME="$2"
        shift
        ;;
      -w | --worktrees-dir)
        [[ -n ${2-} && ${2} != -* ]] || die "$1 requires a worktrees path"
        WORKTREES_HOME="$2"
        shift
        ;;
      -v | --verbose) set -x ;;
      --no-color) : ;;
      *) die "Unknown option for sync --github: $1" ;;
    esac
    shift
  done

  case "$GS_ACTION" in
    sync) _gs_cmd_sync ;;
    list) _gs_cmd_list ;;
    status) _gs_cmd_status ;;
  esac
}
