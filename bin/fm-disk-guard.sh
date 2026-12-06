#!/usr/bin/env bash
# fm-disk-guard.sh — reclaim disk when the box is running out, not when a session happens to start.
#
# WHY THIS EXISTS. firstmate already had two janitors, and on 2026-07-31 this box
# still hit 94% full (9.4G free of 154G) with 55G of reclaimable garbage on it.
# Neither janitor was broken; both were aimed somewhere else. See
# docs/incidents/disk-exhaustion-2026-07-31.md for the measured breakdown.
#   fm-scratch-reap.sh runs from fm-bootstrap.sh, i.e. at SESSION START. A session
#     that stays up for days never runs it again, and /tmp grew to 27G underneath
#     one that did exactly that.
#   treehouse prune --global --yes runs from the same place, and is "safe by
#     default": it skips a worktree that is leased, dirty, or whose HEAD is not an
#     ancestor of the default branch. Sixteen finished worktrees (32G) were skipped
#     on BOTH counts - their crews died without returning the lease, and their PRs
#     were SQUASH-merged, which lands the work but leaves HEAD off master's
#     ancestry forever. Prune is right to skip those; it just means prune alone
#     never reclaims them.
#   Nothing at all owned npm caches, jest/node/v8 compile caches, or Playwright
#     bundles - 8G here.
# So the gap is not "a janitor is missing", it is that every janitor fires on a
# LIFECYCLE EVENT and none of them fires on the condition that actually matters:
# the disk being nearly full. This script is the missing trigger, plus the sweeps
# that had no owner.
#
# WHAT IT WILL NOT DO. It never overrides a treehouse lease. A lease is a crew's
# claim on its worktree, and a crew that is merely wedged looks exactly like a crew
# that is dead; taking its worktree would destroy unlanded work to save disk, which
# is the wrong trade at any occupancy. Leased-and-landed worktrees are the single
# largest reclaimable class on a busy box, so they are MEASURED AND REPORTED with
# the exact command to release them, and left on disk for the first mate to raise.
# Reporting is not a consolation prize here: on the day this script was written it
# was the whole 32G.
#
# TIERS. Two thresholds, each expressed twice - as an absolute free-space floor and
# as a used-percentage - because neither alone survives both box sizes. A 4T disk at
# 92% still has 320G free and needs no janitor; a 50G disk at 80% has 10G free and
# does. Whichever reads worse picks the tier.
#   warn      cheap, idempotent sweeps of things that are certainly garbage.
#   critical  the warn set with tighter age windows, plus caches whose only cost of
#             loss is rebuild time, plus the unleased-and-landed worktree sweep.
#   The npm cache loses only files nobody wrote or read for N days, at both tiers -
#   never the whole cache. Clearing all of it every critical run made the next
#   installs refill it (~820M per run) and freed nothing for long.
#
# SAFETY MODEL, inherited from fm-scratch-reap.sh and extended.
#   1. ALLOWLIST, NEVER PATTERN. Every path this script deletes is either built from
#      a fixed name in one of the tables below, or handed to a tool whose own safety
#      model owns the decision (treehouse, fm-scratch-reap.sh). There is no
#      caller-supplied path and no glob that could widen to a home directory.
#   2. FAIL CLOSED. df unparseable, jq missing, lease state unreadable, gh
#      unauthenticated - every one of these SPARES the target and says so. A janitor
#      that guesses is worse than one that does nothing, because the thing it
#      guesses about is deletion.
#   3. --dry-run prints every action and takes none.
#   4. Never a gate. Always exits 0 except on bad arguments, so no caller can be
#      blocked by the janitor.
#
# Usage: fm-disk-guard.sh [options]
#   --path DIR             filesystem to measure (default /tmp; env FM_DISK_PATH).
#                          Only the MEASUREMENT follows this; the sweeps always act
#                          on their own allowlisted roots.
#   --tier TIER            force ok|warn|critical instead of measuring (testing)
#   --dry-run              print actions, delete nothing (env FM_DISK_DRY_RUN=1)
#   --verbose              print the tier decision even when no action is taken
#   --report-only          measure and report; never delete anything
#   -h|--help              this header
#
# Thresholds (env):
#   FM_DISK_WARN_FREE_GB       default 20    free space at or below which warn fires
#   FM_DISK_CRITICAL_FREE_GB   default 8     ... and critical
#   FM_DISK_WARN_USED_PCT      default 85    used percentage at or above which warn fires
#   FM_DISK_CRITICAL_USED_PCT  default 92    ... and critical
#   FM_DISK_CACHES             default "npm tmpbuild playwright"
#                              which cache families may be cleared; empty disables all
#   FM_DISK_NPM_WARN_AGE_DAYS      default 7  npm cache files unused for more than this
#                                  many days go at the warn tier
#   FM_DISK_NPM_CRITICAL_AGE_DAYS  default 1  ... and at the critical tier
#   FM_DISK_CDK_AGE_DAYS       default 3     age past which a cdk synth staging dir under
#                              the tmp root is dead; raise it to keep them longer
#   FM_DISK_TMP_ROOT           default /tmp  where the cdk sweep looks
#   FM_TREEHOUSE_ROOT          default ~/.treehouse
#   FM_DISK_PROJECTS_DIR       default $FM_HOME/projects; the clones whose worktrees
#                              outside the treehouse root the worktree sweep checks
#   FM_DISK_WT_AGE_DAYS        default 2     a project worktree with any file newer
#                              than this many days stays
#
# Prints one "DISK_GUARD: ..." line per action plus a summary. Silent when the disk
# is healthy unless --verbose.
set -u

usage() {
  awk 'NR==1{next} /^#/{sub(/^# ?/,"");print;next} {exit}' "$0"
}

FM_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MEASURE_PATH="${FM_DISK_PATH:-/tmp}"
WARN_FREE_GB="${FM_DISK_WARN_FREE_GB:-20}"
CRIT_FREE_GB="${FM_DISK_CRITICAL_FREE_GB:-8}"
WARN_USED_PCT="${FM_DISK_WARN_USED_PCT:-85}"
CRIT_USED_PCT="${FM_DISK_CRITICAL_USED_PCT:-92}"
CACHES="${FM_DISK_CACHES-npm tmpbuild playwright}"
CDK_AGE_DAYS="${FM_DISK_CDK_AGE_DAYS:-3}"
NPM_WARN_AGE_DAYS="${FM_DISK_NPM_WARN_AGE_DAYS:-7}"
NPM_CRIT_AGE_DAYS="${FM_DISK_NPM_CRITICAL_AGE_DAYS:-1}"
DISK_TMP="${FM_DISK_TMP_ROOT:-/tmp}"
TREEHOUSE_ROOT="${FM_TREEHOUSE_ROOT:-$HOME/.treehouse}"
PROJECTS_DIR="${FM_DISK_PROJECTS_DIR:-${FM_HOME:-$FM_ROOT}/projects}"
WT_AGE_DAYS="${FM_DISK_WT_AGE_DAYS:-2}"
DRY_RUN="${FM_DISK_DRY_RUN:-0}"
VERBOSE=0
REPORT_ONLY=0
FORCED_TIER=

die() { echo "fm-disk-guard: $*" >&2; exit 2; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --path) MEASURE_PATH="${2:?--path needs a dir}"; shift 2 ;;
    --tier) FORCED_TIER="${2:?--tier needs ok|warn|critical}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --verbose) VERBOSE=1; shift ;;
    --report-only) REPORT_ONLY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown argument '$1' (see --help)" ;;
  esac
done

case "$FORCED_TIER" in
  ''|ok|warn|critical) ;;
  *) die "--tier must be ok, warn, or critical, got '$FORCED_TIER'" ;;
esac
for v in WARN_FREE_GB CRIT_FREE_GB WARN_USED_PCT CRIT_USED_PCT NPM_WARN_AGE_DAYS NPM_CRIT_AGE_DAYS WT_AGE_DAYS; do
  case "${!v}" in
    ''|*[!0-9]*) die "$v must be a non-negative integer, got '${!v}'" ;;
  esac
done

say() { echo "DISK_GUARD: $*"; }

# free_kb / used_pct: POSIX `df -Pk`, which pins the output to one line per
# filesystem with 1024-byte blocks on BOTH GNU and BSD. Plain `df -h` is not
# parseable across the two (differing columns, and GNU wraps a long device name
# onto its own line); -P is the flag that makes the columns a contract.
# Sets FREE_KB and USED_PCT. Returns non-zero if the answer is not a pair of
# integers, which is a FAIL-CLOSED signal: an unmeasurable disk takes no action.
FREE_KB=0
USED_PCT=0
measure() {  # <path>
  local line
  line=$(df -Pk "$1" 2>/dev/null | awk 'NR==2{print $4, $5}') || return 1
  FREE_KB=$(echo "$line" | awk '{print $1}')
  USED_PCT=$(echo "$line" | awk '{gsub(/%/,"",$2); print $2}')
  case "$FREE_KB" in ''|*[!0-9]*) return 1 ;; esac
  case "$USED_PCT" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

gb() { echo $(( $1 / 1024 / 1024 )); }

# Whether a named cache family is allowed to be cleared. FM_DISK_CACHES is a
# whitespace-separated allowlist so a fleet can disable one family (say, Playwright
# on a box where re-downloading browsers is expensive) without disabling the guard.
cache_allowed() {  # <family>
  local want=$1 f
  for f in $CACHES; do [ "$f" = "$want" ] && return 0; done
  return 1
}

RECLAIMED_KB=0
ACTIONS=0

# reclaim: delete one allowlisted directory's contents and count what it freed.
# Takes the path plus a human reason. Every caller passes a path built from a fixed
# name in this file - never from argv, never from a glob that could widen past its
# intended parent - because this function is the one place that deletes.
reclaim() {  # <dir> <reason>
  local d=$1 reason=$2 kb
  [ -d "$d" ] || return 0
  kb=$(du -sk "$d" 2>/dev/null | cut -f1); kb=${kb:-0}
  [ "$kb" -gt 0 ] || return 0
  if [ "$DRY_RUN" = 1 ] || [ "$REPORT_ONLY" = 1 ]; then
    say "would reclaim $d (~$(( kb / 1024 ))M, $reason)"
  else
    rm -rf -- "$d" 2>/dev/null || true
    say "reclaimed $d (~$(( kb / 1024 ))M, $reason)"
  fi
  RECLAIMED_KB=$(( RECLAIMED_KB + kb ))
  ACTIONS=$(( ACTIONS + 1 ))
}

# ---------------------------------------------------------------------------
# Sweep 1: harness scratch. Delegates to the existing reaper rather than
# reimplementing its liveness probe - that probe is the piece that once deleted
# live sessions, and it must keep exactly one owner. All this adds is a tighter age
# window as pressure rises: 48h is right for a routine session-start sweep, far too
# patient for a disk with hours of life left.
# ---------------------------------------------------------------------------
#
# THE TIGHTER WINDOW NEEDS A SECOND LIVENESS SIGNAL, and this is not a refinement -
# without it the tightening is a bug. The reaper's proxy for "alive" is "some file
# was modified inside the window", which is sound at 48h and false at 6h: a live
# session that is merely IDLE - a crew parked waiting on review, or a running
# database with no writes - touches nothing for hours and reads as dead. Verified
# on 2026-07-31: at --max-age-hours 6 the reaper offered up a session scratch dir
# that had a Postgres serving out of it, started the previous day.
# So before shortening the window, ask the operating system which sessions are
# actually alive and hand those to the reaper as --protect. mtime answers "was this
# written to recently"; a running process answers "is anyone still here", and only
# the second one is the question. If the probe cannot run, the window is NOT
# shortened - the guard falls back to the reaper's own safe default rather than
# reaping on a signal it could not gather.
live_session_ids() {
  # `ps -eo args=` is the portable spelling: BSD and GNU ps both accept it, unlike
  # /proc, which does not exist on macOS. Any process whose command line mentions a
  # session scratch path is that session voting for itself.
  # shellcheck disable=SC2009  # pgrep matches processes; this needs to EXTRACT the session id from each command line, which pgrep cannot do portably (-a is not on BSD pgrep).
  ps -eo args= 2>/dev/null |
    grep -oE '/tmp/claude-[0-9]+/[^ ]*' |
    grep -oE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' |
    sort -u
}

sweep_scratch() {  # <max-age-hours>
  local hours=$1 id protects=() ids
  [ -x "$FM_ROOT/bin/fm-scratch-reap.sh" ] || return 0
  ids=$(live_session_ids) || ids=
  if [ -z "$ids" ]; then
    # No answer is not the same as "nothing is alive": this box always has at least
    # the caller's own session running, so an empty list means the probe failed.
    # Fall back to the reaper's default window instead of reaping on a blind guess.
    say "cannot enumerate live sessions; leaving the scratch window at the reaper default"
    hours=48
  else
    while IFS= read -r id; do
      [ -n "$id" ] && protects+=(--protect "$id")
    done <<< "$ids"
  fi
  local args=(--max-age-hours "$hours" ${protects[@]+"${protects[@]}"})
  { [ "$DRY_RUN" = 1 ] || [ "$REPORT_ONLY" = 1 ]; } && args+=(--dry-run)
  say "sweeping harness scratch (untouched >${hours}h, sparing $(echo "$ids" | grep -c . ) live session(s))"
  "$FM_ROOT/bin/fm-scratch-reap.sh" "${args[@]}" 2>/dev/null || true
  ACTIONS=$(( ACTIONS + 1 ))
}

# ---------------------------------------------------------------------------
# Sweep 2: build and test caches with no owner. Fixed names only - a glob like
# /tmp/*cache* would eventually match something that is not a cache.
#
# The age window is the whole safety story here. These roots are written by live
# processes, so under a naive mtime gate a busy box never reclaims them; but they
# are PURE caches, and the cost of deleting a warm one is a recompile, not data. So
# warn is patient (24h, "nothing has touched this in a day, it is dead") and
# critical is not (1h, "the disk matters more than your compile cache").
# ---------------------------------------------------------------------------
TMP_BUILD_CACHES="jest_rt node-compile-cache metro-cache"
sweep_tmp_build() {  # <min-age-minutes>
  local mins=$1 name d
  cache_allowed tmpbuild || return 0
  for name in $TMP_BUILD_CACHES; do
    d="/tmp/$name"
    [ -d "$d" ] || continue
    # -maxdepth 0 stats the root itself; an empty result means it is younger than
    # the window, so it stays. Output, not exit status, is the answer here.
    [ -n "$(find "$d" -maxdepth 0 -mmin "+$mins" 2>/dev/null)" ] || continue
    reclaim "$d" "build cache, untouched >$(( mins / 60 ))h"
  done
  # v8-compile-cache-<uid>: same family, but the uid suffix means it cannot be a
  # fixed string. The prefix is still fixed and -maxdepth 1 keeps it inside /tmp.
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    reclaim "$d" "v8 compile cache, untouched >$(( mins / 60 ))h"
  done < <(find /tmp -maxdepth 1 -type d -name 'v8-compile-cache-*' -mmin "+$mins" 2>/dev/null)
}

# ---------------------------------------------------------------------------
# Sweep 2b: AWS CDK cloud-assembly staging dirs (cdk.out<random> in the tmp root).
#
# `cdk synth` - and every `deploy`, `diff` and `list` that synthesizes on the way -
# stages the cloud assembly in a fresh mkdtemp and never removes it. Neither did
# anything else, so they accumulated one per invocation without bound: measured on
# 2026-08-17, this box held 44,457 of them totalling 13G against 24G free, which is
# the same shape as the incident that created this script - not a broken janitor,
# but a large class of garbage with no owner at all.
#
# They are dead OUTPUT, not a cache. The next synth rebuilds the assembly and
# nothing reads it in between, so there is no warm-cache case to trade off and no
# reason to make this critical-only; it runs at every tier that runs at all.
#
# The age window is therefore the entire safety model, and 3 days sits far past any
# live invocation - a synth finishes in seconds, and CDK writes into the directory
# while it works, so an in-flight one keeps its own mtime fresh. FM_DISK_CDK_AGE_DAYS
# raises it for anyone who inspects assemblies after the fact.
#
# NO PER-DIRECTORY du, DELIBERATELY, which is why this reports a COUNT where every
# other sweep reports megabytes. bin/fm-watch.sh caps one guard run at
# FM_DISK_GUARD_TIMEOUT (120s by default), and stat-ing tens of thousands of trees
# to total their bytes does not fit inside it - the guard would be killed before it
# deleted anything, trading the whole reclamation for a number in a log line. The
# summary's df delta already carries the bytes. Deletion is idempotent and safe to
# interrupt: a killed run simply leaves the remainder to the next one.
# ---------------------------------------------------------------------------
# The selection predicate has exactly one definition; the caller supplies only what
# to DO with each hit. Two copies of "which directories are dead" - one to count and
# one to delete - is the kind of drift that ends with the two disagreeing about an
# `rm -rf` target.
cdk_out_find() {  # <find-action...>
  find "$DISK_TMP" -maxdepth 1 -type d -name 'cdk.out*' -mtime "+$CDK_AGE_DAYS" "$@" 2>/dev/null
}

sweep_cdk_out() {
  local n
  [ -d "$DISK_TMP" ] || return 0
  n=$(cdk_out_find -print | grep -c .) || true
  [ "${n:-0}" -gt 0 ] || return 0
  if [ "$DRY_RUN" = 1 ] || [ "$REPORT_ONLY" = 1 ]; then
    say "would reclaim $n cdk synth staging dir(s) in $DISK_TMP (untouched >${CDK_AGE_DAYS}d)"
  else
    # -exec ... + batches thousands of paths into each rm. The one-path-per-rm
    # spellings (-exec \; or a read loop) fork once per directory, which at this
    # sweep's scale does not finish inside the watcher's guard timeout.
    cdk_out_find -exec rm -rf -- {} + || true
    say "reclaimed $n cdk synth staging dir(s) in $DISK_TMP (untouched >${CDK_AGE_DAYS}d)"
  fi
  ACTIONS=$(( ACTIONS + 1 ))
}

# ---------------------------------------------------------------------------
# Sweep 3: package-manager and browser caches.
#
# npm runs at both tiers but removes only the cache files that live installs no
# longer use. Deleting the whole _cacache was tried and failed: every watcher ran it
# every 15 minutes at critical, npm refilled the hot part before the next run, and
# 257 of 304 runs on one box freed "~0M". Cold files are what a cache can give up
# without a refill.
#
# A file goes only when BOTH its mtime and atime are older than <days>. Mounts are
# usually relatime, where a read updates atime at most once a day; find's -atime +N
# means "N+1 whole days or more", so a file read inside the window always survives.
# A noatime mount breaks that assumption and turns this back into churn.
# A missing cacache entry is an ordinary npm cache miss, not corruption.
#
# Playwright stays whole-directory and critical-only: a browser bundle is useless in
# part, and re-downloading it is the costliest rebuild here.
# ---------------------------------------------------------------------------
# The selection predicate has one definition, so the size count and the delete
# cannot disagree about which files go.
old_files_find() {  # <dir> <days> <find-action...>
  local d=$1 days=$2
  shift 2
  find "$d" -xdev -type f -atime "+$days" -mtime "+$days" "$@" 2>/dev/null
}

reclaim_old_files() {  # <dir> <days> <reason>
  local d=$1 days=$2 reason=$3 kb
  [ -d "$d" ] || return 0
  kb=$(old_files_find "$d" "$days" -exec du -k {} + | awk '{ s += $1 } END { printf "%d", s }')
  [ "${kb:-0}" -gt 0 ] || return 0
  if [ "$DRY_RUN" = 1 ] || [ "$REPORT_ONLY" = 1 ]; then
    say "would remove files in $d unused for >${days}d (~$(( kb / 1024 ))M, $reason)"
  else
    old_files_find "$d" "$days" -delete || true
    find "$d" -xdev -mindepth 1 -type d -empty -delete 2>/dev/null || true
    say "removed files in $d unused for >${days}d (~$(( kb / 1024 ))M, $reason)"
  fi
  RECLAIMED_KB=$(( RECLAIMED_KB + kb ))
  ACTIONS=$(( ACTIONS + 1 ))
}

sweep_npm_caches() {  # <days>
  local days=$1 d
  cache_allowed npm || return 0
  for d in "$HOME"/.npm/_cacache "$HOME"/.npm-cache-*/_cacache; do
    reclaim_old_files "$d" "$days" "npm cache"
  done
}

sweep_playwright() {
  local d
  cache_allowed playwright || return 0
  for d in "$HOME/.cache/ms-playwright" "$HOME/Library/Caches/ms-playwright"; do
    [ -d "$d" ] || continue
    reclaim "$d" "playwright browsers, restore with 'npx playwright install'"
  done
}

# ---------------------------------------------------------------------------
# Sweep 4: treehouse worktrees.
#
# Two passes with very different rights, and the line between them is the lease.
#
# PASS A delegates to `treehouse prune --global --yes`, whose safety model is the
# authority on what is disposable. It skips anything leased, dirty, in use, or whose
# HEAD is not an ancestor of the default branch.
#
# PASS B exists because that last condition makes prune blind to the most common
# finished worktree on a squash-merge repo. GitHub's "Squash and merge" replays the
# branch as ONE NEW COMMIT on master; the branch's own commits are never in master's
# history, so `merge-base --is-ancestor` says "unmerged" forever even though the work
# shipped. On 2026-07-31 that described all sixteen stale worktrees on this box.
# So pass B asks the question prune cannot: is there a MERGED PR for this branch?
# It is deliberately three independent checks, and a worktree must pass every one:
#   landed    gh reports a merged PR for the branch
#   pushed    no commits exist locally that the remote does not have
#   clean     no uncommitted changes except lockfile churn from a warm install
# Any check that cannot be answered - gh missing, no upstream, jq absent, lease state
# unreadable - is a FAILURE, not a pass. The default is always to keep the worktree.
#
# And pass B still never touches a leased worktree. Those are counted and reported
# with the command that would release them, for the first mate to raise with the
# user, because a lease is a crew's claim and only its owner may drop it.
# ---------------------------------------------------------------------------
LEASED_LANDED=0
LEASED_LANDED_KB=0
LEASED_LANDED_PATHS=""

# owner_is_live <pid> <started-at-ms>: treehouse v2 records a lease as owner_pid plus
# owner_started_at (epoch ms), with no .leased flag. The pid holds the slot while it
# runs. A start time that differs by more than 2s means the pid was reused by an
# unrelated process, so the owner is gone. A start time that cannot be read keeps
# the running pid as the owner (fail closed). ps -p, not kill -0: kill -0 fails with
# EPERM on another user's process and would read a live owner as dead.
owner_is_live() {  # <pid> <started-at-ms or empty>
  local pid=$1 want=$2 btime ticks hz have
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  ps -p "$pid" >/dev/null 2>&1 || return 1
  case "$want" in ''|*[!0-9]*) return 0 ;; esac
  btime=$(awk '/^btime /{print $2}' /proc/stat 2>/dev/null)
  # Field 22 of /proc/<pid>/stat; strip "pid (comm) " first because comm may hold spaces.
  ticks=$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | awk '{print $20}')
  hz=$(getconf CLK_TCK 2>/dev/null)
  case "$btime$ticks$hz" in ''|*[!0-9]*) return 0 ;; esac
  [ -n "$btime" ] && [ -n "$ticks" ] && [ -n "$hz" ] || return 0
  have=$(( btime * 1000 + ticks * 1000 / hz ))
  [ $(( have > want ? have - want : want - have )) -le 2000 ]
}

# lease_owner <pool-state-json> <worktree-path>: prints the slot's owner_pid when that
# owner is live, else nothing.
lease_owner() {  # <state-json> <path>
  local state=$1 path=$2 owner
  [ -f "$state" ] && command -v jq >/dev/null 2>&1 || return 0
  owner=$(jq -r --arg p "$path" '.worktrees[]? | select(.path==$p) | "\(.owner_pid // "") \(.owner_started_at // "")"' "$state" 2>/dev/null) || return 0
  # shellcheck disable=SC2086  # deliberate split of "pid started_at"
  set -- $owner
  if owner_is_live "${1:-}" "${2:-}"; then printf '%s\n' "$1"; fi
}

# lease_state_readable <pool-state-json> <worktree-path>: the state has an entry for it.
lease_state_readable() {  # <state-json> <path>
  [ -f "$1" ] && command -v jq >/dev/null 2>&1 || return 1
  jq -e --arg p "$2" 'any(.worktrees[]?; .path == $p)' "$1" >/dev/null 2>&1
}

# lease_is_free <pool-state-json> <worktree-path>: true only when the state file
# says, unambiguously, that nothing holds this worktree. Anything else - the file
# missing, jq missing, the entry absent, a live owner_pid - reads as HELD.
lease_is_free() {  # <state-json> <path>
  local state=$1 path=$2 leased
  [ -f "$state" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  leased=$(jq -r --arg p "$path" '.worktrees[]? | select(.path==$p) | (.leased // false) | tostring' "$state" 2>/dev/null) || return 1
  [ "$leased" = "false" ] || return 1
  [ -z "$(lease_owner "$state" "$path")" ]
}

# wt_is_landed <dir>: the three-check audit above. Silent; the answer is the status.
wt_is_landed() {  # <repo-dir>
  local d=$1 branch dirty unpushed pr
  branch=$(git -C "$d" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 1
  [ -n "$branch" ] && [ "$branch" != "HEAD" ] || return 1
  # pushed: an unset upstream means the question is unanswerable, so it fails.
  unpushed=$(git -C "$d" log --oneline '@{u}..HEAD' 2>/dev/null) || return 1
  [ -z "$unpushed" ] || return 1
  # clean, allowing only the lockfile churn a warm `npm install` leaves behind.
  dirty=$(git -C "$d" status --porcelain 2>/dev/null | grep -vE '(^|/)(package-lock\.json|yarn\.lock|pnpm-lock\.yaml)$') || true
  [ -z "$dirty" ] || return 1
  # landed: a merged PR for this exact branch. gh resolves the repo from the
  # WORKING DIRECTORY, so this must run inside the worktree - called from anywhere
  # else it would silently answer about whatever repo the caller happened to be in,
  # and a "merged" from the wrong repo is exactly the wrong way to be wrong here.
  command -v gh >/dev/null 2>&1 || return 1
  pr=$(cd "$d" && gh pr list --head "$branch" --state merged --json number --jq 'length' 2>/dev/null) || return 1
  case "$pr" in ''|*[!0-9]*) return 1 ;; esac
  [ "$pr" -gt 0 ] || return 1
  return 0
}

sweep_treehouse() {  # <allow-destroy 0|1>
  local allow_destroy=$1 pool state slot repo kb owner

  # Pass A: treehouse's own definition of disposable.
  if command -v treehouse >/dev/null 2>&1; then
    if [ "$DRY_RUN" = 1 ] || [ "$REPORT_ONLY" = 1 ]; then
      say "would run 'treehouse prune --global --yes'"
    else
      say "pruning disposable treehouse worktrees"
      treehouse prune --global --yes >/dev/null 2>&1 || true
    fi
    ACTIONS=$(( ACTIONS + 1 ))
  fi
  [ -d "$TREEHOUSE_ROOT" ] || return 0

  # Pass B: landed-but-invisible-to-prune. Walk pool/slot/repo.
  for pool in "$TREEHOUSE_ROOT"/*/; do
    [ -d "$pool" ] || continue
    state="$pool/treehouse-state.json"
    for slot in "$pool"*/; do
      [ -d "$slot" ] || continue
      for repo in "$slot"*/; do
        [ -d "$repo" ] || continue
        if ! [ -d "$repo/.git" ] && ! [ -f "$repo/.git" ]; then
          # Orphan slot: the worktree is gone but the directory stays, and no git
          # command can see it. Report only - nothing deletes a treehouse worktree
          # automatically. This line must never match the watcher's holdback grep.
          case "$(basename "$slot")" in *[!0-9]*) continue ;; esac
          kb=$(du -sk "$repo" 2>/dev/null | cut -f1); kb=${kb:-0}
          say "orphan treehouse slot ${slot%/} (~$(( kb / 1024 ))M) has no worktree (no .git); rebuild or destroy it yourself"
          continue
        fi
        repo=${repo%/}
        wt_is_landed "$repo" || continue
        kb=$(du -sk "$repo" 2>/dev/null | cut -f1); kb=${kb:-0}
        if lease_is_free "$state" "$repo"; then
          if [ "$allow_destroy" = 1 ] && [ "$DRY_RUN" != 1 ] && [ "$REPORT_ONLY" != 1 ]; then
            # --include-unlanded is required because treehouse reads a squash-merged
            # branch as unmerged (see the header); the merged-PR check above is what
            # actually established that the work landed. --include-leased and
            # --include-in-use are deliberately NOT passed, so treehouse's own
            # lease and running-process rails still get the last word.
            treehouse destroy "$repo" --yes --include-unlanded >/dev/null 2>&1 || true
            # Report what HAPPENED, not what was attempted: treehouse can still
            # decline (a process inside the worktree, an unresolvable repo), and a
            # janitor that reports phantom reclamations teaches the operator to
            # distrust the only number it produces.
            if [ -d "$repo" ]; then
              say "could not destroy landed unleased worktree $repo (treehouse declined; it stays)"
              ACTIONS=$(( ACTIONS + 1 ))
              continue
            fi
            say "destroyed landed unleased worktree $repo (~$(( kb / 1024 ))M)"
          else
            say "would destroy landed unleased worktree $repo (~$(( kb / 1024 ))M)"
          fi
          RECLAIMED_KB=$(( RECLAIMED_KB + kb ))
          ACTIONS=$(( ACTIONS + 1 ))
        elif owner=$(lease_owner "$state" "$repo") && [ -n "$owner" ]; then
          # A live owner is a working crew. No release command and no escalation:
          # copying one would destroy that crew's slot.
          say "landed worktree $repo (~$(( kb / 1024 ))M) is held by live owner pid $owner; it stays"
        else
          # Held, but no live owner is visible. Measured, named, never touched.
          LEASED_LANDED=$(( LEASED_LANDED + 1 ))
          LEASED_LANDED_KB=$(( LEASED_LANDED_KB + kb ))
          # A release command only where the state was read and showed no live owner.
          # An unreadable state may hide one, so that slot is counted but gets no command.
          if lease_state_readable "$state" "$repo"; then
            LEASED_LANDED_PATHS="$LEASED_LANDED_PATHS $repo"
          fi
        fi
      done
    done
  done
}

# ---------------------------------------------------------------------------
# Sweep 5: landed worktrees of project clones that live outside the treehouse root
# (/tmp/<repo>-*, ~/worktrees/*, projects/*-wt-*, .claude/worktrees/*). Nothing else
# owns them; on 2026-12-06 they held ~28G here. A tree goes only when every check
# passes, and any check that cannot run keeps it:
#   no process has it as cwd, an open fd, or in its environment
#   not on a long-lived branch, and no tracked or untracked change
#   every ignored file is build output, a .gitignore comment says a build regenerates
#   it, or it is byte-identical to the clone's copy or a seed env file
#   HEAD is on an origin branch, or a merged PR (by branch or HEAD sha) holds HEAD
#   no file in it is newer than FM_DISK_WT_AGE_DAYS
# Removal is plain `git worktree remove`, never --force, so git's own refusal of a
# dirty or locked tree has the last word. It runs at every tier that runs.
# ---------------------------------------------------------------------------

# collect_proc_refs <out-file>: every path this user's processes hold as cwd, an open
# fd target, or an environment value, one per line. Fails when /proc cannot answer,
# which keeps every tree.
collect_proc_refs() {  # <out-file>
  local out=$1 p n=0
  [ -d /proc/self/fd ] || return 1
  : > "$out" || return 1
  for p in /proc/[0-9]*; do
    [ -r "$p/environ" ] || continue
    n=$(( n + 1 ))
    {
      readlink "$p/cwd" 2>/dev/null
      find "$p/fd" -mindepth 1 -maxdepth 1 -printf '%l\n' 2>/dev/null
      tr '\0' '\n' 2>/dev/null < "$p/environ"
      echo
    } >> "$out"
  done
  [ "$n" -gt 0 ]
}

# path_is_referenced <refs-file> <dir>: a line holding <dir> followed by "/", ":" or
# the end of the line (cwd, fd target, PWD=..., a PATH entry).
path_is_referenced() {  # <refs-file> <dir>
  awk -v p="$2" 'index($0, p "/") || index($0, p ":") || (length($0) >= length(p) && substr($0, length($0) - length(p) + 1) == p) { f = 1; exit } END { exit !f }' "$1"
}

# Branches that are a long-lived checkout, never a finished task: a deploy tree on
# origin/release passes every other check below and must still stay.
WT_KEEP_BRANCHES="${FM_DISK_WT_KEEP_BRANCHES-main master release develop staging production}"

# on_long_lived_branch <worktree>: the local branch, its upstream, or a detached HEAD
# at the tip of origin/<name> names a long-lived branch or origin's default branch.
on_long_lived_branch() {  # <worktree>
  local wt=$1 branch up head origin_head b tip
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null)
  up=$(git -C "$wt" rev-parse --abbrev-ref '@{u}' 2>/dev/null)
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 0
  origin_head=$(git -C "$wt" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)
  origin_head=${origin_head#origin/}
  for b in $WT_KEEP_BRANCHES "$origin_head"; do
    [ -n "$b" ] || continue
    [ "$branch" = "$b" ] && return 0
    # A task branch cut from origin/<default> tracks it by default; that alone is not a deploy tree.
    [ "${up#*/}" = "$b" ] && [ "$b" != "$origin_head" ] && return 0
    tip=$(git -C "$wt" rev-parse --verify --quiet "refs/remotes/origin/$b" 2>/dev/null)
    [ -n "$tip" ] && [ "$tip" = "$head" ] && return 0
  done
  return 1
}

# Ignored paths a build or install recreates (a gitignored lockfile is install output). Any other ignored file (.env, local
# config, data) exists only on this disk, and git worktree remove deletes it silently.
WT_REGENERABLE='(^|/)(node_modules|dist|build|out|coverage|target|\.next|\.turbo|\.cache|\.vite|cdk\.out|__pycache__|\.pytest_cache|\.venv)/?$|storybook-static|\.tsbuildinfo$|(^|/)package-lock\.json$'

# Directories that hold canonical copies of env files a setup script places into each
# worktree. An ignored file byte-identical to one of these is not unique data.
WT_SEED_DIRS="${FM_DISK_WT_SEED_DIRS-$HOME/.config/*-env}"

# ignored_is_regenerated <worktree> <rel-path>: the repo says a build writes it: the
# comment lines directly over its .gitignore rule say "generated by", "regenerated by"
# or "build output", with no negation. A section comment further up does not count.
ignored_is_regenerated() {  # <worktree> <rel-path>
  local wt=$1 rel=${2%/} hit src line block
  hit=$(git -C "$wt" check-ignore -v -- "$rel" 2>/dev/null) || return 1
  src=${hit%%:*}; line=$(printf '%s' "$hit" | cut -d: -f2)
  [ -n "$src" ] && [ -f "$wt/$src" ] || return 1
  case "$line" in ''|*[!0-9]*) return 1 ;; esac
  [ "$line" -gt 1 ] || return 1
  block=$(head -n "$(( line - 1 ))" "$wt/$src" | tac | awk '!/^#/ { exit } { print }')
  printf '%s\n' "$block" | grep -qiE '(re)?generated (by|from)|build output' || return 1
  ! printf '%s\n' "$block" | grep -qiE "\b(not|never|no longer|do not|manual(ly)?)\b|n't\b|by hand|hand-generated"
}

# ignored_is_copy <clone> <worktree> <rel-path>: every file under it is byte-identical
# to the same path in the clone, or to a file of the same name in a seed dir.
ignored_is_copy() {  # <clone> <worktree> <rel-path>
  local main=$1 wt=$2 rel=${3%/} list f r s found=1
  [ -e "$wt/$rel" ] || return 1
  [ -z "$(find "$wt/$rel" ! -type d ! -type f -print -quit 2>/dev/null)" ] || return 1
  list=$(mktemp "${TMPDIR:-/tmp}/fm-disk-guard-ign.XXXXXX") || return 1
  if ! find "$wt/$rel" -type f -print0 > "$list" 2>/dev/null; then rm -f "$list"; return 1; fi
  while IFS= read -r -d '' f; do
    r=${f#"$wt"/}
    found=0
    # -ef: a clone path that links back into this tree is the same file, not a copy.
    if ! [ "$f" -ef "$main/$r" ] && cmp -s -- "$f" "$main/$r"; then found=1; continue; fi
    # shellcheck disable=SC2086  # deliberate glob: WT_SEED_DIRS is a list of dir globs.
    for s in $WT_SEED_DIRS; do
      [ -f "$s/${r##*/}" ] && ! [ "$f" -ef "$s/${r##*/}" ] && cmp -s -- "$f" "$s/${r##*/}" && { found=1; break; }
    done
    [ "$found" = 1 ] || break
  done < "$list"
  rm -f "$list"
  [ "$found" = 1 ]
}

# merged_pr_covers_head <worktree>: a merged PR, found by this branch name or else by
# the HEAD sha, whose head contains HEAD - so no commit here came after the PR.
# Squash merges and deleted dependabot branches leave no origin branch to test.
merged_pr_covers_head() {  # <worktree>
  local wt=$1 head branch oids="" o
  command -v gh >/dev/null 2>&1 || return 1
  head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 1
  branch=$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null) || return 1
  # gh resolves the repo from the working directory, so it runs inside the tree.
  if [ "$branch" != HEAD ]; then
    oids=$(cd "$wt" && gh pr list --state merged --head "$branch" --json headRefOid --jq '.[].headRefOid' 2>/dev/null) || return 1
  fi
  if [ -z "$oids" ]; then
    oids=$(cd "$wt" && gh pr list --state merged --search "$head" --json headRefOid --jq '.[].headRefOid' 2>/dev/null) || return 1
  fi
  for o in $oids; do
    git -C "$wt" merge-base --is-ancestor "$head" "$o" 2>/dev/null && return 0
  done
  return 1
}

# clone_worktree_verdict <refs-file> <worktree>: returns 0 when the tree may go, and
# sets KEEP_REASON when it stays.
KEEP_REASON=
clone_worktree_verdict() {  # <refs-file> <worktree> <clone>
  local refs=$1 wt=$2 main=$3 st recent rec rel
  KEEP_REASON="missing"
  [ -d "$wt" ] || return 1
  KEEP_REASON="in use by a process"
  path_is_referenced "$refs" "$wt" && return 1
  # Tool state (~/.cache, pipeline dirs): those trees have an owner that reuses them.
  KEEP_REASON="owned by a tool under ~/."
  case "$wt" in "$HOME"/.*/*) return 1 ;; esac
  KEEP_REASON="on a long-lived branch"
  on_long_lived_branch "$wt" && return 1
  KEEP_REASON="status probe failed"
  st=$(mktemp "${TMPDIR:-/tmp}/fm-disk-guard-st.XXXXXX") || return 1
  if ! git -C "$wt" status --porcelain -z --untracked-files=normal --ignored=traditional > "$st" 2>/dev/null; then
    rm -f "$st"; return 1
  fi
  KEEP_REASON=
  while IFS= read -r -d '' rec; do
    case "$rec" in
      '!! '*) ;;
      *) KEEP_REASON="uncommitted or untracked changes"; break ;;
    esac
    rel=${rec#'!! '}
    [[ $rel =~ $WT_REGENERABLE ]] && continue
    ignored_is_regenerated "$wt" "$rel" && continue
    ignored_is_copy "$main" "$wt" "$rel" && continue
    KEEP_REASON="ignored $rel is found nowhere else"; break
  done < "$st"
  rm -f "$st"
  [ -z "$KEEP_REASON" ] || return 1
  # Landed as teardown reads it: HEAD is on an origin branch, or a merged PR's head
  # holds it. Pass B cannot use the first rule, because the warm treehouse pool
  # sits at origin's HEAD.
  KEEP_REASON="HEAD not on an origin branch and no merged PR holds it"
  [ -n "$(git -C "$wt" for-each-ref --contains HEAD --count=1 refs/remotes/origin 2>/dev/null)" ] ||
    merged_pr_covers_head "$wt" || return 1
  # Last, because it walks the whole tree. find exits non-zero on any unreadable
  # entry, and that keeps the tree.
  KEEP_REASON="age probe failed"
  recent=$(find "$wt" -xdev -mmin "-$(( WT_AGE_DAYS * 1440 ))" -print -quit 2>/dev/null) || return 1
  KEEP_REASON="touched within ${WT_AGE_DAYS}d"
  [ -z "$recent" ]
}

# remove_clone_worktree <main> <worktree> <refs-file>: takes a fresh process snapshot
# first, because the verdict's probes are slow and a shell may have entered since.
remove_clone_worktree() {  # <main> <worktree> <refs-file>
  local main=$1 wt=$2 refs=$3 kb
  kb=$(du -sk "$wt" 2>/dev/null | cut -f1); kb=${kb:-0}
  if [ "$DRY_RUN" = 1 ] || [ "$REPORT_ONLY" = 1 ]; then
    say "would remove landed project worktree $wt (~$(( kb / 1024 ))M)"
    RECLAIMED_KB=$(( RECLAIMED_KB + kb ))
    return 1
  fi
  if ! collect_proc_refs "$refs" || path_is_referenced "$refs" "$wt"; then
    say "kept project worktree $wt (in use by a process)"
    return 1
  fi
  git -C "$main" worktree remove "$wt" >/dev/null 2>&1 || true
  if [ -d "$wt" ]; then
    say "could not remove landed project worktree $wt (git declined; it stays)"
    return 1
  fi
  say "removed landed project worktree $wt (~$(( kb / 1024 ))M)"
  RECLAIMED_KB=$(( RECLAIMED_KB + kb ))
  return 0
}

sweep_clone_worktrees() {
  local clone clone_real main th_real refs seen="" rec wt locked removed skip
  [ -d "$PROJECTS_DIR" ] || return 0
  th_real=$(cd "$TREEHOUSE_ROOT" 2>/dev/null && pwd -P) || th_real=$TREEHOUSE_ROOT
  refs=$(mktemp "${TMPDIR:-/tmp}/fm-disk-guard-refs.XXXXXX") || return 0
  if ! collect_proc_refs "$refs"; then
    say "cannot read process references from /proc; keeping every project worktree"
    rm -f "$refs"
    return 0
  fi
  for clone in "$PROJECTS_DIR"/*/; do
    # Only a real clone: one whose main worktree is itself. A projects/ entry that is
    # a linked worktree of a repo elsewhere would widen the sweep to that repo's trees.
    clone_real=$(cd "$clone" 2>/dev/null && pwd -P) || continue
    main=$(git -C "$clone" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
    [ -n "$main" ] && [ "$main" = "$clone_real" ] || continue
    case "$main" in "$TREEHOUSE_ROOT"/*|"$th_real"/*) continue ;; esac
    printf '%s\n' "$seen" | grep -qxF -- "$main" && continue
    seen=$(printf '%s\n%s' "$seen" "$main")
    removed=0
    wt="" locked=0
    # -z: NUL after each field, an empty field after each entry; paths may hold newlines.
    while IFS= read -r -d '' rec; do
      case "$rec" in
        "worktree "*) wt=${rec#worktree }; locked=0; continue ;;
        locked|"locked "*|prunable|"prunable "*|bare) locked=1; continue ;;
        '') ;;
        *) continue ;;
      esac
      if [ -n "$wt" ] && [ "$wt" != "$main" ] && [ "$locked" = 0 ]; then
        case "$wt" in
          "$TREEHOUSE_ROOT"/*|"$th_real"/*) skip=1 ;;
          "${PROJECTS_DIR%/}"/*/*) skip=0 ;;
          # A tree directly under projects/ is a project slot of its own, never a task tree.
          "${PROJECTS_DIR%/}"/*) skip=1 ;;
          *) skip=0 ;;
        esac
        if [ "$skip" = 1 ]; then
          :
        elif clone_worktree_verdict "$refs" "$wt" "$main"; then
          remove_clone_worktree "$main" "$wt" "$refs" && removed=1
          ACTIONS=$(( ACTIONS + 1 ))
        elif [ "$VERBOSE" = 1 ] || [ "$DRY_RUN" = 1 ] || [ "$REPORT_ONLY" = 1 ]; then
          say "kept project worktree $wt ($KEEP_REASON)"
        fi
      fi
      wt="" locked=0
    done < <(git -C "$main" worktree list --porcelain -z 2>/dev/null)
    [ "$removed" = 1 ] && git -C "$main" worktree prune >/dev/null 2>&1
  done
  rm -f "$refs"
}

# ---------------------------------------------------------------------------
# Decide the tier and act.
# ---------------------------------------------------------------------------
if [ -n "$FORCED_TIER" ]; then
  TIER=$FORCED_TIER
  say "tier forced to $TIER"
elif ! measure "$MEASURE_PATH"; then
  # Rail 2. An unreadable df is exactly the shape of failure that makes a janitor
  # dangerous: every threshold comparison against a garbage number is arbitrary.
  say "cannot measure free space on '$MEASURE_PATH' (df -Pk gave no usable answer); taking no action"
  exit 0
else
  FREE_GB=$(gb "$FREE_KB")
  TIER=ok
  if [ "$FREE_GB" -le "$CRIT_FREE_GB" ] || [ "$USED_PCT" -ge "$CRIT_USED_PCT" ]; then
    TIER=critical
  elif [ "$FREE_GB" -le "$WARN_FREE_GB" ] || [ "$USED_PCT" -ge "$WARN_USED_PCT" ]; then
    TIER=warn
  fi
  if [ "$TIER" = ok ]; then
    [ "$VERBOSE" = 1 ] && say "ok - ${FREE_GB}G free (${USED_PCT}% used) on $MEASURE_PATH"
    exit 0
  fi
  say "$TIER - ${FREE_GB}G free (${USED_PCT}% used) on $MEASURE_PATH"
fi

case "$TIER" in
  warn)
    sweep_scratch 12
    sweep_tmp_build 1440
    sweep_cdk_out
    sweep_npm_caches "$NPM_WARN_AGE_DAYS"
    sweep_treehouse 0
    ;;
  critical)
    sweep_scratch 6
    sweep_tmp_build 60
    sweep_cdk_out
    sweep_npm_caches "$NPM_CRIT_AGE_DAYS"
    sweep_playwright
    sweep_treehouse 1
    ;;
esac

if [ "$LEASED_LANDED" -gt 0 ]; then
  # The escalation path. This is not a warning about a risk - it is a measured
  # amount of disk that firstmate is deliberately declining to take, and the only
  # actor who may release it is the user. Give them the number and the command.
  say "$LEASED_LANDED landed worktree(s) holding ~$(( LEASED_LANDED_KB / 1024 ))M are LEASED and were not touched."
  # shellcheck disable=SC2086  # deliberate word-split: LEASED_LANDED_PATHS is a space-separated path list built above.
  [ -n "$LEASED_LANDED_PATHS" ] && say "a lease is a crew's claim; release them yourself with:$(printf ' treehouse destroy %s --yes --include-leased --include-unlanded;' $LEASED_LANDED_PATHS)"
fi

# Last: it is the slowest sweep, and the watcher's timeout must not cut the escalation above.
case "$TIER" in warn|critical) sweep_clone_worktrees ;; esac

if measure "$MEASURE_PATH"; then
  say "done - $ACTIONS action(s), ~$(( RECLAIMED_KB / 1024 ))M identified, now $(gb "$FREE_KB")G free (${USED_PCT}% used)"
else
  say "done - $ACTIONS action(s), ~$(( RECLAIMED_KB / 1024 ))M identified"
fi
exit 0
