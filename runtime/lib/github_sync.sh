#!/usr/bin/env bash
# Native GitHub fleet synchronization for ravn-wt (clone + fetch --prune +
# prune clean orphans + safe --ff-only updates + pushed_at cache + O(1)
# ravn.githubId rename detection + shared multi-user cooldown).

if [[ ${_GITHUB_SYNC_SOURCED:-0} -eq 1 ]]; then
  # shellcheck disable=SC2317
  return 0 2> /dev/null || exit 0
fi
readonly _GITHUB_SYNC_SOURCED=1

# shellcheck disable=SC1091
source "${RUNTIME_DIR}/lib/rename_migrate.sh"

# Needed by owner_scoped_paths from rename_migrate.sh when sourced outside clone
if ! declare -F normalize_repository > /dev/null 2>&1; then
  normalize_repository() {
    local repository=$1
    case "$repository" in
      git@* | http://* | https://* | file://* | /* | ./* | ../*) printf '%s\n' "$repository" ;;
      */*)
        if [[ $repository == *.git ]]; then
          printf 'git@github.com:%s\n' "$repository"
        else
          printf 'git@github.com:%s.git\n' "$repository"
        fi
        ;;
      *) printf '%s\n' "$repository" ;;
    esac
  }
fi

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
  organizations via `gh api`), uses a shared state cache (`pushed_at` +
  `ravn.githubId` O(1) rename migration + shared multi-user cooldown), and runs
  `ravn-wt clone --ff-only --no-rename-migrate` only where needed.

Options (fleet mode):
  --github, --all            Sync all non-archived GitHub repositories
  --list                     List discovered repositories and exit
  --status                   Show local bare/worktree/cache/log/systemd status
  --dry-run                  Preview actions without modifying disk
  --force                    Bypass shared cooldown and pushed_at cache
  --full-sweep               Force full sweep (refresh all repos & reset sweep timer)
  --cooldown <minutes>       Shared multi-user cooldown in minutes (default: 10, 0=off)
  --full-sweep-days <days>   Days between automatic full sweeps (default: 7)
  --state-file <path>        Override shared JSON state/cache file path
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
  RAVN_WT_REPO_LIST_FILE     Read `spec` or `spec<TAB>id<TAB>pushed_at` lines (offline/tests)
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

_gs_display_spec() {
  local spec=$1
  case "$spec" in
    /* | ./* | ../* | file://*)
      basename "$spec" .git
      ;;
    *)
      printf '%s\n' "${spec%.git}"
      ;;
  esac
}

_gs_format_spec_list() {
  local max_items=$1
  shift
  local -a items=()
  local raw
  while IFS= read -r raw; do
    [[ -n $raw ]] && items+=("$raw")
  done < <(
    for raw in "$@"; do
      _gs_display_spec "$raw"
    done | LC_ALL=C sort -u
  )
  local count="${#items[@]}"
  ((count == 0)) && return 0
  local out="" shown=0 i
  for ((i = 0; i < count && i < max_items; i++)); do
    if ((shown > 0)); then
      out+=", "
    fi
    out+="${items[$i]}"
    shown=$((shown + 1))
  done
  if ((count > max_items)); then
    out+=" (+$((count - max_items)) más)"
  fi
  printf '%s\n' "$out"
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
        if [[ -z ${RAVN_WT_NO_NOTIFY:-} ]]; then
          [[ $val == "0" || $val == "false" ]] && GS_NO_NOTIFY=1 || GS_NO_NOTIFY=0
        fi
        ;;
      SYSTEMD_UNIT) GS_SYSTEMD_UNIT="$val" ;;
      LOCK_FILE) GS_LOCK_FILE="$val" ;;
      LOG_FILE) GS_LOG_FILE="$val" ;;
      STATE_FILE) GS_STATE_FILE="$val" ;;
      COOLDOWN_MINUTES) GS_COOLDOWN_MINUTES="$val" ;;
      FULL_SWEEP_DAYS) GS_FULL_SWEEP_DAYS="$val" ;;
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

# Emits TSV lines: spec<TAB>github_id<TAB>pushed_at
_gs_discover_repo_records() {
  local -a raw_records=()
  local line org spec gh_id pushed_at

  if [[ -n ${RAVN_WT_REPO_LIST_FILE:-} ]]; then
    if [[ ! -r $RAVN_WT_REPO_LIST_FILE ]]; then
      _gs_log ERROR "Cannot read RAVN_WT_REPO_LIST_FILE=$RAVN_WT_REPO_LIST_FILE"
      return 1
    fi
    while IFS= read -r line || [[ -n $line ]]; do
      line="${line%%#*}"
      line="${line#"${line%%[![:space:]]*}"}"
      line="${line%"${line##*[![:space:]]}"}"
      [[ -n $line ]] || continue
      if [[ $line == *$'\t'* ]]; then
        raw_records+=("$line")
      else
        raw_records+=("${line}"$'\t\t')
      fi
    done < "$RAVN_WT_REPO_LIST_FILE"
  else
    # 1. Owner repos first so owner wins flat bare/worktree names on collisions
    while IFS= read -r line; do
      [[ -n $line ]] && raw_records+=("$line")
    done < <(
      "$GS_GH_BIN" api '/user/repos?per_page=100&affiliation=owner' --paginate \
        --jq '.[] | select(.archived == false) | [.full_name, (.id | tostring), (.pushed_at // "")] | @tsv' \
        | LC_ALL=C sort -t $'\t' -k1,1 -u
    )

    # 2. All user organizations (non-archived)
    while IFS= read -r org; do
      [[ -n $org ]] || continue
      while IFS= read -r line; do
        [[ -n $line ]] && raw_records+=("$line")
      done < <(
        "$GS_GH_BIN" api "/orgs/${org}/repos?per_page=100" --paginate \
          --jq '.[] | select(.archived == false) | [.full_name, (.id | tostring), (.pushed_at // "")] | @tsv' 2> /dev/null \
          | LC_ALL=C sort -t $'\t' -k1,1 -u
      )
    done < <(
      "$GS_GH_BIN" api '/user/orgs?per_page=100' --paginate --jq '.[].login' | LC_ALL=C sort -u
    )
  fi

  local -A seen=()
  local key owner_part
  for line in "${raw_records[@]}"; do
    IFS=$'\t' read -r spec gh_id pushed_at <<< "$line"
    [[ -n $spec ]] || continue
    key="${spec,,}"
    [[ -n ${seen[$key]:-} ]] && continue
    seen["$key"]=1

    if [[ -n $GS_OWNER_FILTER ]]; then
      owner_part="${spec%%/*}"
      [[ ${owner_part,,} == "${GS_OWNER_FILTER,,}" ]] || continue
    fi
    if [[ -n $GS_ONLY_PATTERN ]]; then
      # shellcheck disable=SC2053
      [[ $spec == $GS_ONLY_PATTERN ]] || continue
    fi
    printf '%s\t%s\t%s\n' "$spec" "${gh_id:-}" "${pushed_at:-}"
  done
}

_gs_preflight() {
  if ! command -v git > /dev/null 2>&1; then
    _gs_log ERROR "git not found in PATH."
    return 1
  fi
  if ! command -v jq > /dev/null 2>&1; then
    _gs_log ERROR "jq not found in PATH."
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

_gs_read_state_meta() {
  GS_LAST_SYNC_EPOCH=0
  GS_LAST_FULL_SWEEP_EPOCH=0
  GS_LAST_USER=""
  [[ -r $GS_STATE_FILE ]] || return 0

  local meta=""
  meta="$(jq -r '[(.last_sync_epoch // 0), (.last_full_sweep_epoch // 0), (.last_user // "")] | @tsv' "$GS_STATE_FILE" 2> /dev/null || true)"
  if [[ -n $meta ]]; then
    IFS=$'\t' read -r GS_LAST_SYNC_EPOCH GS_LAST_FULL_SWEEP_EPOCH GS_LAST_USER <<< "$meta"
  fi
  [[ $GS_LAST_SYNC_EPOCH =~ ^[0-9]+$ ]] || GS_LAST_SYNC_EPOCH=0
  [[ $GS_LAST_FULL_SWEEP_EPOCH =~ ^[0-9]+$ ]] || GS_LAST_FULL_SWEEP_EPOCH=0
}

_gs_write_state() {
  local updates_tsv=$1
  local new_sync_epoch=$2
  local new_sweep_epoch=$3
  local new_user=$4
  local state_dir tmp_file base_json

  state_dir="$(dirname "$GS_STATE_FILE")"
  mkdir -p "$state_dir" 2> /dev/null || return 0
  tmp_file="$(mktemp "${state_dir}/.ravn-wt-sync.state.XXXXXX" 2> /dev/null)" || return 0

  if [[ -r $GS_STATE_FILE ]] && jq -e 'type == "object"' "$GS_STATE_FILE" > /dev/null 2>&1; then
    base_json="$GS_STATE_FILE"
  else
    base_json=""
  fi

  local updates_json
  updates_json="$(
    jq -Rs '
      split("\n")
      | map(select(length > 0) | split("\t"))
      | map({key: .[0], value: {id: (.[1] // ""), pushed_at: (.[2] // "")}})
      | from_entries
    ' < "$updates_tsv"
  )"

  if [[ -n $base_json ]]; then
    jq --argjson updates "$updates_json" \
      --argjson sync_ep "$new_sync_epoch" \
      --argjson sweep_ep "$new_sweep_epoch" \
      --arg user "$new_user" '
      .version = 1
      | .repos = ((.repos // {}) + $updates)
      | if $sync_ep > 0 then .last_sync_epoch = $sync_ep | .last_user = $user else . end
      | if $sweep_ep > 0 then .last_full_sweep_epoch = $sweep_ep else . end
    ' "$base_json" > "$tmp_file"
  else
    jq -n --argjson updates "$updates_json" \
      --argjson sync_ep "$new_sync_epoch" \
      --argjson sweep_ep "$new_sweep_epoch" \
      --arg user "$new_user" '{
        version: 1,
        last_sync_epoch: $sync_ep,
        last_full_sweep_epoch: $sweep_ep,
        last_user: $user,
        repos: $updates
      }' > "$tmp_file"
  fi

  chmod 660 "$tmp_file" 2> /dev/null || true
  mv -f "$tmp_file" "$GS_STATE_FILE" 2> /dev/null || rm -f "$tmp_file"
}

_gs_sync_one() {
  local spec=$1
  local gh_id=$2
  local result_file=$3
  local -a cmd=(
    env RAVN_WT_MACHINE_SUMMARY=1 RAVN_WT_NO_RENAME_MIGRATE=1 RAVN_WT_GITHUB_ID="$gh_id"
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

  printf '%d %d %d %d %d %d\t%s\n' "$cloned" "$ff" "$uptodate" "$dirty" "$diverged" "$err" "$spec" > "$result_file"
}

_gs_cmd_list() {
  _gs_init_log
  local pre_rc=0
  _gs_preflight || pre_rc=$?
  if ((pre_rc != 0)); then
    ((pre_rc == 2 && GS_STRICT == 0)) && return 0
    return 1
  fi
  local spec _id _pushed
  while IFS=$'\t' read -r spec _id _pushed; do
    [[ -n $spec ]] && printf '%s\n' "$spec"
  done < <(_gs_discover_repo_records)
}

_gs_cmd_status() {
  local bare_count=0 wt_count=0
  if [[ -d $BARE_HOME ]]; then
    bare_count="$(find "$BARE_HOME" \( -type d -o -type l \) -name '*.git' -prune -print 2> /dev/null | wc -l | tr -d ' ')"
  fi
  if [[ -d $WORKTREES_HOME ]]; then
    wt_count="$(find "$WORKTREES_HOME" -maxdepth 6 -type f -name '.git' -exec grep -l '/worktrees/' {} + 2> /dev/null | wc -l | tr -d ' ')"
  fi
  printf '%sravn-wt sync — Estado%s\n' "${WHITE:-}" "${NC:-}"
  printf '  Raíz:         %s\n' "$RAVN_HOME_REPOS_ROOT"
  printf '  Bares (.git): %s (%s)\n' "$bare_count" "$BARE_HOME"
  printf '  Worktrees:    %s (%s)\n' "$wt_count" "$WORKTREES_HOME"
  printf '  Estado caché: %s\n' "$GS_STATE_FILE"
  if [[ -r $GS_STATE_FILE ]] && command -v jq > /dev/null 2>&1; then
    _gs_read_state_meta
    local cached_cnt=0
    cached_cnt="$(jq -r '(.repos // {}) | length' "$GS_STATE_FILE" 2> /dev/null || echo 0)"
    if ((GS_LAST_SYNC_EPOCH > 0)); then
      local now age_min last_ts
      now="$(date +%s)"
      age_min=$(((now - GS_LAST_SYNC_EPOCH) / 60))
      last_ts="$(date -d "@$GS_LAST_SYNC_EPOCH" '+%Y-%m-%d %H:%M:%S' 2> /dev/null || printf '%s' "$GS_LAST_SYNC_EPOCH")"
      printf '  Último sync:  %s por %s (hace %dm | caché: %s repos | cooldown: %dm)\n' \
        "$last_ts" "${GS_LAST_USER:-?}" "$age_min" "$cached_cnt" "$GS_COOLDOWN_MINUTES"
    else
      printf '  Último sync:  pendiente (caché: %s repos | cooldown: %dm)\n' "$cached_cnt" "$GS_COOLDOWN_MINUTES"
    fi
  fi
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

  local now unfiltered=1
  now="$(date +%s)"
  [[ -n $GS_OWNER_FILTER || -n $GS_ONLY_PATTERN ]] && unfiltered=0

  _gs_read_state_meta

  # Shared multi-user cooldown check (skipped on --force, --full-sweep, --dry-run, or filtered runs)
  local cooldown_sec=$((GS_COOLDOWN_MINUTES * 60))
  if ((GS_FORCE == 0 && GS_FULL_SWEEP == 0 && GS_DRY_RUN == 0 && unfiltered == 1 && cooldown_sec > 0 && GS_LAST_SYNC_EPOCH > 0)); then
    local age=$((now - GS_LAST_SYNC_EPOCH))
    if ((age >= 0 && age < cooldown_sec)); then
      _gs_log INFO "Cooldown compartido activo (último sync hace ${age}s por ${GS_LAST_USER:-?}, límite ${cooldown_sec}s); omitiendo (usa --force para forzar)."
      return 0
    fi
  fi

  # Determine whether this run is a full sweep or incremental pushed_at run
  local is_full_sweep=0
  local sweep_interval=$((GS_FULL_SWEEP_DAYS * 86400))
  if ((GS_FORCE == 1 || GS_FULL_SWEEP == 1)); then
    is_full_sweep=1
  elif ((GS_LAST_FULL_SWEEP_EPOCH == 0 || (sweep_interval > 0 && (now - GS_LAST_FULL_SWEEP_EPOCH) >= sweep_interval))); then
    is_full_sweep=1
  fi

  # Load cached pushed_at map
  local -A cached_pushed_at=()
  if [[ -r $GS_STATE_FILE ]]; then
    local c_spec c_pushed
    while IFS=$'\t' read -r c_spec c_pushed; do
      [[ -n $c_spec ]] && cached_pushed_at["$c_spec"]="$c_pushed"
    done < <(jq -r '(.repos // {}) | to_entries[] | [.key, (.value.pushed_at // "")] | @tsv' "$GS_STATE_FILE" 2> /dev/null || true)
  fi

  local -a repo_specs=()
  local -A repo_id_map=()
  local -A repo_pushed_map=()
  local spec gh_id pushed_at
  while IFS=$'\t' read -r spec gh_id pushed_at; do
    [[ -n $spec ]] || continue
    repo_specs+=("$spec")
    repo_id_map["$spec"]="$gh_id"
    repo_pushed_map["$spec"]="$pushed_at"
  done < <(_gs_discover_repo_records)

  local total="${#repo_specs[@]}"
  if ((total == 0)); then
    _gs_log INFO "No se encontraron repositorios para sincronizar."
    return 0
  fi

  # Index local bares (flat + nested) by stamped githubId and by origin label.
  local -A bare_by_id=()
  local -A bare_by_identity=()
  local -A ambiguous_ids=()
  if [[ -d $BARE_HOME ]]; then
    local cand_bare cand_id cand_ident
    while IFS= read -r cand_bare; do
      [[ -d $cand_bare ]] || continue
      cand_bare="$(realpath -m -- "$cand_bare")"
      cand_id="$(stamped_bare_github_id "$cand_bare")"
      if [[ -n $cand_id ]]; then
        if [[ -n ${bare_by_id[$cand_id]:-} && ${bare_by_id[$cand_id]} != "$cand_bare" ]]; then
          ambiguous_ids["$cand_id"]=1
        fi
        bare_by_id["$cand_id"]="$cand_bare"
      fi
      cand_ident="$(bare_remote_identity "$cand_bare" || true)"
      [[ -n $cand_ident ]] && bare_by_identity["${cand_ident,,}"]="$cand_bare"
    done < <(iter_local_bare_dirs)
  fi

  # Same classification as clone: match by githubId even when origin still has the old owner prefix.
  local -a to_sync=()
  local -A renamed_specs=()
  local tot_cached=0 tot_renamed=0
  local norm_url spec_ident existing_bare old_bare new_bare new_wt scoped_paths repo_name old_name
  for spec in "${repo_specs[@]}"; do
    gh_id="${repo_id_map[$spec]:-}"
    pushed_at="${repo_pushed_map[$spec]:-}"
    norm_url="$(normalize_repository "$spec")"
    spec_ident="$(normalize_remote_identity "$norm_url")"
    spec_ident="${spec_ident,,}"
    existing_bare="${bare_by_identity[$spec_ident]:-}"

    if [[ -n $gh_id && -n ${ambiguous_ids[$gh_id]:-} ]]; then
      _gs_log ERROR "$spec: varios bares locales con githubId=$gh_id; no se migra ni se clona un duplicado"
    fi

    if [[ -n $gh_id && -n ${bare_by_id[$gh_id]:-} && -z ${ambiguous_ids[$gh_id]:-} ]]; then
      old_bare="${bare_by_id[$gh_id]}"
      repo_name="$(basename "$norm_url" .git)"
      new_bare="$(realpath -m -- "$BARE_HOME/$repo_name.git")"
      new_wt="$(realpath -m -- "$WORKTREES_HOME/$repo_name")"
      old_name="$(basename "$old_bare" .git)"
      if scoped_paths="$(owner_scoped_paths "$spec" "$new_bare" "$new_wt" "$WORKTREES_HOME" 2> /dev/null)"; then
        IFS=$'\t' read -r new_bare new_wt <<< "$scoped_paths"
        new_bare="$(realpath -m -- "$new_bare")"
        new_wt="$(realpath -m -- "$new_wt")"
      fi

      if [[ $old_bare == "$new_bare" || ${old_name,,} == "${repo_name,,}" ]]; then
        existing_bare="$old_bare"
        if ((GS_DRY_RUN == 0)); then
          migrate_bare_by_github_id "$old_bare" "$new_bare" "$new_wt" "$WORKTREES_HOME" "$norm_url" || true
        fi
      elif ((GS_DRY_RUN == 1)); then
        _gs_log INFO "[dry-run] migrar rename por githubId=$gh_id: $old_bare -> $new_bare ($spec)"
        tot_renamed=$((tot_renamed + 1))
        renamed_specs["$spec"]=1
        existing_bare="$old_bare"
      elif migrate_bare_by_github_id "$old_bare" "$new_bare" "$new_wt" "$WORKTREES_HOME" "$norm_url"; then
        _gs_log OK "$spec: migrado por githubId=$gh_id ($old_bare -> $new_bare)"
        bare_by_id["$gh_id"]="$new_bare"
        bare_by_identity["$spec_ident"]="$new_bare"
        existing_bare="$new_bare"
        tot_renamed=$((tot_renamed + 1))
        renamed_specs["$spec"]=1
      else
        existing_bare="$old_bare"
      fi
    fi

    # Stamp ravn.githubId on existing matched bare if missing
    if [[ -n $existing_bare && -n $gh_id && $GS_DRY_RUN -eq 0 ]]; then
      stamp_bare_github_id "$existing_bare" "$gh_id"
      bare_by_id["$gh_id"]="$existing_bare"
    fi

    # Skip via pushed_at cache when incremental, pushed_at unchanged, bare exists, and not renamed
    if ((is_full_sweep == 0)) &&
      [[ -z ${renamed_specs[$spec]:-} ]] &&
      [[ -n $existing_bare && -n $pushed_at ]] &&
      [[ ${cached_pushed_at[$spec]:-} == "$pushed_at" ]]; then
      tot_cached=$((tot_cached + 1))
      continue
    fi

    to_sync+=("$spec")
  done

  local sync_count="${#to_sync[@]}"
  local mode_label="incremental"
  ((is_full_sweep == 1)) && mode_label="full-sweep"
  _gs_log INFO "Iniciando sincronización ($mode_label) de $total repositorio(s) ($sync_count a procesar, $tot_cached en caché) en $RAVN_HOME_REPOS_ROOT (jobs=$GS_JOBS, dry_run=$GS_DRY_RUN)..."

  local work_dir
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ravn-wt-sync.XXXXXX")"
  trap 'rm -rf -- "${work_dir:-}"' RETURN

  if ((sync_count > 0)); then
    local -A base_counts=()
    local b
    for spec in "${to_sync[@]}"; do
      b="$(_gs_repo_basename "$spec")"
      base_counts["${b,,}"]=$((${base_counts["${b,,}"]:-0} + 1))
    done

    local -a unique_repos=()
    local -a colliding_repos=()
    for spec in "${to_sync[@]}"; do
      b="$(_gs_repo_basename "$spec")"
      if ((base_counts["${b,,}"] > 1)); then
        colliding_repos+=("$spec")
      else
        unique_repos+=("$spec")
      fi
    done

    local idx=0 active=0
    for spec in "${unique_repos[@]}"; do
      idx=$((idx + 1))
      if ((GS_JOBS > 1)); then
        _gs_sync_one "$spec" "${repo_id_map[$spec]:-}" "$work_dir/$idx.res" &
        active=$((active + 1))
        if ((active >= GS_JOBS)); then
          wait -n 2> /dev/null || true
          active=$((active - 1))
        fi
      else
        _gs_sync_one "$spec" "${repo_id_map[$spec]:-}" "$work_dir/$idx.res"
      fi
    done
    wait

    for spec in "${colliding_repos[@]}"; do
      idx=$((idx + 1))
      _gs_sync_one "$spec" "${repo_id_map[$spec]:-}" "$work_dir/$idx.res"
    done
  fi

  local tot_cloned=0 tot_ff=0 tot_up=0 tot_dirty=0 tot_div=0 tot_err=0
  local c f u d v e res_file res_counts res_spec
  local -A failed_specs=()
  local -a cloned_specs=() ff_specs=() dirty_specs=() div_specs=() err_specs=()
  shopt -s nullglob
  for res_file in "$work_dir"/*.res; do
    IFS=$'\t' read -r res_counts res_spec < "$res_file"
    read -r c f u d v e <<< "$res_counts"
    tot_cloned=$((tot_cloned + c))
    tot_ff=$((tot_ff + f))
    tot_up=$((tot_up + u))
    tot_dirty=$((tot_dirty + d))
    tot_div=$((tot_div + v))
    tot_err=$((tot_err + e))
    if [[ -n $res_spec ]]; then
      ((c > 0)) && cloned_specs+=("$res_spec")
      ((f > 0)) && ff_specs+=("$res_spec")
      ((d > 0)) && dirty_specs+=("$res_spec")
      ((v > 0)) && div_specs+=("$res_spec")
      if ((e > 0)); then
        err_specs+=("$res_spec")
        failed_specs["$res_spec"]=1
      fi
    fi
  done
  shopt -u nullglob

  # Persist shared state atomically (for all non-failed repos) when not dry-run
  if ((GS_DRY_RUN == 0)); then
    local updates_tsv="$work_dir/state_updates.tsv"
    : > "$updates_tsv"
    for spec in "${repo_specs[@]}"; do
      [[ -n ${failed_specs[$spec]:-} ]] && continue
      printf '%s\t%s\t%s\n' "$spec" "${repo_id_map[$spec]:-}" "${repo_pushed_map[$spec]:-}" >> "$updates_tsv"
    done

    local finish_ep new_sync_ep=0 new_sweep_ep=0 cur_user=""
    finish_ep="$(date +%s)"
    cur_user="$(whoami 2> /dev/null || printf '%s' "${USER:-unknown}")"
    if ((unfiltered == 1 && tot_err == 0)); then
      new_sync_ep="$finish_ep"
      ((is_full_sweep == 1)) && new_sweep_ep="$finish_ep"
    fi
    _gs_write_state "$updates_tsv" "$new_sync_ep" "$new_sweep_ep" "$cur_user"
  fi

  local summary="Repos: $total | Clonados: $tot_cloned | Actualizados (ff): $tot_ff | Caché (sin cambios): $tot_cached | Al día: $tot_up | Renombrados: $tot_renamed | Sucios: $tot_dirty | Divergidos: $tot_div | Errores: $tot_err"
  local notify_body="$summary"
  local details="" detail_line=""
  if ((${#cloned_specs[@]} > 0)); then
    detail_line="$(_gs_format_spec_list 5 "${cloned_specs[@]}")"
    details+=$'\n'"Clonados: $detail_line"
  fi
  if ((${#ff_specs[@]} > 0)); then
    detail_line="$(_gs_format_spec_list 5 "${ff_specs[@]}")"
    details+=$'\n'"Actualizados (ff): $detail_line"
  fi
  if ((${#renamed_specs[@]} > 0)); then
    detail_line="$(_gs_format_spec_list 5 "${!renamed_specs[@]}")"
    details+=$'\n'"Renombrados: $detail_line"
  fi
  if ((${#dirty_specs[@]} > 0)); then
    detail_line="$(_gs_format_spec_list 5 "${dirty_specs[@]}")"
    details+=$'\n'"Sucios: $detail_line"
  fi
  if ((${#div_specs[@]} > 0)); then
    detail_line="$(_gs_format_spec_list 5 "${div_specs[@]}")"
    details+=$'\n'"Divergidos: $detail_line"
  fi
  if ((${#err_specs[@]} > 0)); then
    detail_line="$(_gs_format_spec_list 5 "${err_specs[@]}")"
    details+=$'\n'"Errores: $detail_line"
  fi
  [[ -n $details ]] && notify_body+="$details"

  if ((tot_err > 0)); then
    _gs_log WARN "Sincronización finalizada con errores. $summary"
    _gs_notify "⚠️ ravn-wt sync: $tot_err error(es)" "$notify_body" "critical"
    ((GS_STRICT == 1)) && return 1
    return 0
  fi

  _gs_log OK "Sincronización finalizada. $summary"
  if ((GS_DRY_RUN == 0 && (tot_cloned > 0 || tot_ff > 0 || tot_renamed > 0 || tot_dirty > 0 || tot_div > 0))); then
    if ((GS_FROM_SYSTEMD == 1 || tot_cloned > 0 || tot_ff > 0 || tot_renamed > 0)); then
      _gs_notify "📦 ravn-wt sync completado" "$notify_body" "normal"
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
  GS_STATE_FILE="${RAVN_HOME_REPOS_ROOT%/}/.ravn-wt-sync.state.json"
  GS_SYSTEMD_UNIT="rf-repos-sync"
  GS_JOBS="${RAVN_WT_SYNC_JOBS:-4}"
  GS_TIMEOUT="${RAVN_WT_SYNC_TIMEOUT:-300}"
  GS_COOLDOWN_MINUTES="${RAVN_WT_SYNC_COOLDOWN_MINUTES:-10}"
  GS_FULL_SWEEP_DAYS="${RAVN_WT_SYNC_FULL_SWEEP_DAYS:-7}"
  GS_OWNER_FILTER=""
  GS_ONLY_PATTERN=""
  GS_DRY_RUN=0
  GS_NO_PRUNE=0
  GS_STRICT=0
  GS_FROM_SYSTEMD=0
  GS_NO_NOTIFY="${RAVN_WT_NO_NOTIFY:-0}"
  GS_FORCE=0
  GS_FULL_SWEEP=0
  GS_ACTION="sync"
  GS_LAST_SYNC_EPOCH=0
  GS_LAST_FULL_SWEEP_EPOCH=0
  GS_LAST_USER=""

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
      --force) GS_FORCE=1 ;;
      --full-sweep) GS_FULL_SWEEP=1 ;;
      --no-prune) GS_NO_PRUNE=1 ;;
      --strict) GS_STRICT=1 ;;
      --from-systemd) GS_FROM_SYSTEMD=1 ;;
      --no-notify) GS_NO_NOTIFY=1 ;;
      --config)
        shift
        ;;
      --cooldown)
        [[ -n ${2-} && ${2} =~ ^[0-9]+$ ]] || die "$1 requires a non-negative integer (minutes)"
        GS_COOLDOWN_MINUTES="$2"
        shift
        ;;
      --full-sweep-days)
        [[ -n ${2-} && ${2} =~ ^[0-9]+$ ]] || die "$1 requires a non-negative integer (days)"
        GS_FULL_SWEEP_DAYS="$2"
        shift
        ;;
      --state-file)
        [[ -n ${2-} ]] || die "$1 requires a file path"
        GS_STATE_FILE="$2"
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
