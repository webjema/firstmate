#!/usr/bin/env bash
# fm-graph-lib.sh - shared codebase-memory knowledge-graph primitives (sourced, not run).
#
# The one owner of how firstmate talks to the codebase-memory knowledge graph:
# where the binary is, how a tool call is made and bounded, how its output is
# parsed, and which projects the graph actually holds. bin/fm-graph-reindex.sh is
# the CLI over these helpers, and bin/fm-brief.sh sources them for the
# is-this-project-indexed check it needs at scaffold time.
#
# CLI SURFACE (verified 2026-08-15 against codebase-memory-mcp 0.9.0 at
# ~/.local/bin/codebase-memory-mcp; `--version` and `cli` with no tool are the two
# commands that print it). The same tools the MCP server exposes are reachable
# from bash, and a tool's arguments are ONE POSITIONAL JSON OBJECT:
#     codebase-memory-mcp cli [--progress] [--json] <tool> [json_args]
# The argument surface has moved twice, in opposite directions - 0.8.1 had no flag
# form at all, 0.9.0 has flags back and deprecates the positional JSON it still
# honours - so the one shape that works on both is the shape on its way out.
# docs/graph-cli-backend.md owns that history and the migration paths 0.9.0 offers;
# changing transport is a decision for the fleet's owner, not a side effect of some
# other change. What firstmate builds today is that positional JSON, BUILT WITH jq
# rather than concatenated, so a repo path holding a space, a quote, or a backslash
# cannot break or inject into it.
#
# index_repository takes repo_path (required), name, mode, persistence, and
# target_projects. NAME IS THE ONE THAT ADDRESSES THE ENTRY: without it the binary
# derives the project from the resolved repo path, so a refresh reaches the
# recorded entry only when that entry's name happens to be the derived slug - and
# an entry the user named by hand (or one whose clone moved) can then never be
# refreshed at all, however healthy each run looked. fm_graph_reindex passes the
# name the lookup returned and still verifies the landing from the response, which
# is also what makes a binary that ignores `name` fail loudly instead of quietly
# refreshing some other entry. Alone among these, `name` can CREATE an entry, so it
# is only ever passed a name the graph itself records: one fm_graph_project_for_path
# just read back out of list_projects, or the name of a database file the graph
# cache still holds (fm_graph_held_before) - never one derived from a path or a
# caller's argument.
#
# A FULL INDEX DELETES THE PROJECT'S DATABASE FIRST (0.9.0 logs
# `pipeline.route path=reindex action=deleting_old_db`), and a killed incremental
# run can leave it corrupt (the binary then renames it `<name>.db.corrupt`). So a
# refresh cut short by its timeout used to leave an empty graph, and the empty
# graph then had no project row for the lookup to find. fm_graph_reindex therefore
# snapshots the database before the call and restores it on any failure; the
# database lives at $CBM_CACHE_DIR/<name>.db, default ~/.cache/codebase-memory-mcp.
#
# The binary logs `level=info msg=... ` lines on stderr and prints its JSON payload
# on stdout, but nothing in the contract promises the payload starts at the first
# byte, so fm_graph_call tolerates non-JSON leading lines instead of assuming a
# leading `{`. On failure the diagnostic is on STDERR, which is why fm_graph_call
# captures it (see FM_GRAPH_ERR_FILE) instead of discarding it.
#
# Every helper here is BEST-EFFORT by contract: a missing binary, a missing jq, a
# CLI error, a timeout, or a project the graph does not hold is a non-zero return
# with a quiet stderr note, never a failure the caller must propagate. The graph
# is a cache; nothing in the fleet may hang or go red because it is unavailable.
# Best-effort must not mean unexplained, though: a caller that reports a failure
# names its cause, so the next breakage of this contract says what broke.
#
# READ-ONLY on project clones. `"persistence": true` writes
# .codebase-memory/graph.db.zst INTO the repository, which would dirty a clone
# firstmate must never modify, so fm_graph_reindex always passes `false`.

# --- binary resolution ------------------------------------------------------

# Echo the timeout(1) binary, or return 1 when there is none. macOS without
# coreutils has neither, and fm-watch.sh sets the precedent of trying `gtimeout`
# second. Every graph call is bounded by contract, so an unboundable call is not
# made at all: no timeout binary means "graph unavailable", not an unbounded call
# in front of a brief scaffold or a fleet sync.
fm_graph_timeout_bin() {
  if command -v timeout >/dev/null 2>&1; then
    printf '%s\n' timeout
  elif command -v gtimeout >/dev/null 2>&1; then
    printf '%s\n' gtimeout
  else
    return 1
  fi
}

# Echo the codebase-memory CLI binary, or return 1 when it cannot be used.
# FM_GRAPH_CLI overrides (tests point it at a stub); otherwise PATH wins, then
# the standard user install location. jq (to read the JSON) and a timeout binary
# (to bound the call) are both required, so either one missing counts as "graph
# unavailable" rather than a separate failure mode.
fm_graph_cli() {
  local cli=${FM_GRAPH_CLI:-}
  command -v jq >/dev/null 2>&1 || return 1
  fm_graph_timeout_bin >/dev/null || return 1
  if [ -n "$cli" ]; then
    [ -x "$cli" ] || command -v "$cli" >/dev/null 2>&1 || return 1
    printf '%s\n' "$cli"
    return 0
  fi
  if command -v codebase-memory-mcp >/dev/null 2>&1; then
    printf '%s\n' codebase-memory-mcp
    return 0
  fi
  if [ -x "$HOME/.local/bin/codebase-memory-mcp" ]; then
    printf '%s\n' "$HOME/.local/bin/codebase-memory-mcp"
    return 0
  fi
  return 1
}

# --- knobs ------------------------------------------------------------------

# Effective index mode: FM_GRAPH_REINDEX_MODE -> config/graph-reindex-mode -> full.
# `full` is the default deliberately: on thecompany, `moderate` silently excluded
# tools/, scripts/, and the migration and terraform-fixture trees - 9,080 nodes
# against full's 14,735 - and a graph that silently lacks the code being asked
# about is worse than no graph. `off` is the feature's kill switch: it disables
# both the refresh and the brief's graph guidance, so firstmate neither maintains
# the graph nor points crews at one it is not maintaining. An unrecognized value
# warns and falls back to full.
fm_graph_mode() {
  local cfg val
  val=${FM_GRAPH_REINDEX_MODE:-}
  if [ -z "$val" ]; then
    cfg="${FM_CONFIG_OVERRIDE:-${FM_HOME:-${FM_ROOT:-.}}/config}/graph-reindex-mode"
    if [ -f "$cfg" ]; then
      val=$(grep -vE '^[[:space:]]*(#|$)' "$cfg" 2>/dev/null | head -1 | tr -d '[:space:]') || true
    fi
  fi
  [ -n "$val" ] || val=full
  case "$val" in
    full|moderate|fast|cross-repo-intelligence|off) printf '%s\n' "$val" ;;
    *)
      echo "graph: unknown index mode '$val'; using full" >&2
      printf '%s\n' full
      ;;
  esac
}

# Seconds a single CLI call may take before it is killed. Two bounds because the
# two callers have very different budgets: a lookup sits in front of a brief
# scaffold, a reindex does real work. Measured: list_projects 0.12-0.16s; on a
# 14,735-node clone, cold index 4.0s. On the 58,268-node optiroq clone with the box
# loaded, an incremental reindex spent 58-67s in its passes alone, so the old 60s
# bound killed every refresh. A healthy refresh takes 20-30s, so the 480s reindex
# bound exists only to stop a hung CLI, never to cut a slow refresh short.
# It must stay below the 600s the optiroq-workstation pipeline closeout gives this
# whole script: that caller kills only the script, so a bound past its budget
# would orphan the CLI and skip the restore fm_graph_reindex owes the graph.
fm_graph_lookup_timeout() { printf '%s\n' "${FM_GRAPH_LOOKUP_TIMEOUT_SECS:-10}"; }
fm_graph_reindex_timeout() { printf '%s\n' "${FM_GRAPH_REINDEX_TIMEOUT_SECS:-480}"; }

# --- the graph's own files --------------------------------------------------

# The directory the binary keeps one SQLite database per project in.
fm_graph_cache_dir() { printf '%s\n' "${CBM_CACHE_DIR:-$HOME/.cache/codebase-memory-mcp}"; }

# fm_graph_held_before <name>: true when the graph cache holds a database for
# <name> but list_projects holds no entry by that name. The binary never deletes
# that file on a failed index, so it outlives a wiped project row and marks a
# project the graph indexed before. An entry that still exists by that name
# belongs to some other clone with the same basename, and is never taken over.
fm_graph_held_before() {
  local json
  [ -n "${1:-}" ] && [ -f "$(fm_graph_cache_dir)/$1.db" ] || return 1
  json=$(fm_graph_call "$(fm_graph_lookup_timeout)" list_projects) || return 1
  printf '%s\n' "$json" | jq -e --arg n "$1" '[.projects[]? | select(.name == $n)] | length == 0' >/dev/null 2>&1
}

# fm_graph_snapshot <name>: copy <name>'s database (and a non-empty WAL) aside as
# <name>.db.fm-prev/, so fm_graph_restore can put it back. A snapshot left by a
# run that was killed before it could restore or clear it is KEPT, not refreshed:
# the database beside it is the one that run may have wiped.
fm_graph_snapshot() {
  local db prev
  db="$(fm_graph_cache_dir)/$1.db"
  prev="$db.fm-prev"
  [ -f "$db" ] || return 0
  [ ! -d "$prev" ] || return 0
  rm -rf "$prev.tmp"
  mkdir "$prev.tmp" && cp -p "$db" "$prev.tmp/db" \
    && { [ ! -s "$db-wal" ] || cp -p "$db-wal" "$prev.tmp/db-wal"; } \
    && mv "$prev.tmp" "$prev" && return 0
  rm -rf "$prev.tmp"
  return 1
}

# fm_graph_restore <name>: put the snapshot back in place of whatever the failed
# call left. The stale -shm goes too: it indexes a WAL that no longer exists.
fm_graph_restore() {
  local db prev
  db="$(fm_graph_cache_dir)/$1.db"
  prev="$db.fm-prev"
  [ -d "$prev" ] || return 0
  rm -f "$db" "$db-wal" "$db-shm"
  mv "$prev/db" "$db" || return 1
  [ ! -f "$prev/db-wal" ] || mv "$prev/db-wal" "$db-wal" || return 1
  rm -rf "$prev"
}

# fm_graph_drop_snapshot <name>: the refresh succeeded, so the snapshot is stale.
fm_graph_drop_snapshot() { rm -rf "$(fm_graph_cache_dir)/$1.db.fm-prev"; }

# --- naming the cause of a failure ------------------------------------------

# fm_graph_note_error <text>: record why the call that just failed failed, so a
# caller can name the cause instead of reporting a bare "failed". Silent unless
# FM_GRAPH_ERR_FILE names a writable path, and the last failure wins.
#
# WHY A FILE AND NOT A GLOBAL: every caller reads these helpers through a command
# substitution, so a variable set here would die with the subshell that set it. A
# file whose path arrives by environment crosses that boundary; a variable cannot.
#
# THE BRACES ARE LOAD-BEARING: bash applies redirections left to right, so a
# `2>/dev/null` written after `> $FM_GRAPH_ERR_FILE` arrives too late to silence
# that redirection's own failure, and an unwritable path - the one case the guard
# exists for - prints raw bash noise onto fm-fleet-sync's stderr.
fm_graph_note_error() {
  [ -n "${FM_GRAPH_ERR_FILE:-}" ] || return 0
  { printf '%s\n' "$1" > "$FM_GRAPH_ERR_FILE"; } 2>/dev/null || true
}

# fm_graph_distill <stderr-file>: the CLI's own words, cut down to one line fit to
# embed in a warning. Every call logs several `level=info` progress lines, so those
# are dropped and the last two remaining lines are kept - on a tool error the CLI
# writes both a plain reason and its JSON error payload to stderr, and the reason
# alone is often the more useful of the two. Only `level=info` is filtered, so the
# `level=warn` line 0.9.0 emits alongside a failure rides in as that reason.
fm_graph_distill() {
  local msg
  msg=$(grep -v 'level=info' "$1" 2>/dev/null \
    | awk 'NF' \
    | tail -2 \
    | awk '{ printf "%s%s", sep, $0; sep = " | " } END { printf "\n" }')
  [ -n "$msg" ] || msg="no diagnostic output"
  printf '%s\n' "${msg:0:400}"
}

# --- calling the CLI --------------------------------------------------------

# fm_graph_call <timeout-secs> <tool> [json-args]: run one graph tool and print
# its JSON payload on stdout. <json-args> is the single positional JSON object every
# version of the CLI has taken (see the header); omit it for a tool that needs none.
# Returns non-zero when the binary is unavailable, the call fails or times out, or
# the output holds no JSON object, and notes the cause via fm_graph_note_error.
# Leading non-JSON lines (the mem.init log) are dropped rather than assumed away.
fm_graph_call() {
  local secs=$1 tool=$2 cli tmo err out json rc=0
  shift 2
  if ! cli=$(fm_graph_cli); then
    fm_graph_note_error "the codebase-memory CLI is unavailable (binary, jq, or timeout(1) missing)"
    return 1
  fi
  # Unreachable while fm_graph_cli requires a timeout binary of its own, but a
  # silent return is exactly the failure this change exists to remove, so it notes
  # a cause rather than relying on a reader proving the branch dead.
  if ! tmo=$(fm_graph_timeout_bin); then
    fm_graph_note_error "no timeout(1) binary, so the call could not be bounded"
    return 1
  fi
  if ! err=$(mktemp "${TMPDIR:-/tmp}/fm-graph-err.XXXXXX"); then
    fm_graph_note_error "could not create a temp file to capture the CLI's diagnostics"
    return 1
  fi
  out=$("$tmo" "$secs" "$cli" cli "$tool" "$@" 2>"$err") || rc=$?
  if [ "$rc" -ne 0 ]; then
    # timeout(1) reports a killed command as 124; the stderr file holds only the
    # progress logging in that case, so the bound is the more honest cause.
    if [ "$rc" -eq 124 ]; then
      fm_graph_note_error "$tool timed out after ${secs}s"
    else
      fm_graph_note_error "$tool exited $rc: $(fm_graph_distill "$err")"
    fi
    rm -f "$err"
    return 1
  fi
  json=$(printf '%s\n' "$out" | awk '/^[[:space:]]*[{[]/ { found = 1 } found { print }')
  if [ -z "$json" ] || ! printf '%s\n' "$json" | jq -e . >/dev/null 2>&1; then
    fm_graph_note_error "$tool returned no JSON payload: $(fm_graph_distill "$err")"
    rm -f "$err"
    return 1
  fi
  rm -f "$err"
  printf '%s\n' "$json"
}

# --- project lookup ---------------------------------------------------------

# fm_graph_project_for_path <dir>: echo the graph's project NAME for the repo at
# <dir>. Matches on the resolved path, not the name: the graph derives a name from
# the path (e.g. /home/u/projects/allma-core -> home-u-projects-allma-core), so the
# directory name is not a reliable key. Both root_path and the git block's
# canonical_root are accepted, since a graph entry may be pinned to either.
#
# Two distinct failures, because they mean opposite things to a caller: 1 is "the
# graph does not hold this project", which is a normal opt-out, and 2 is "the
# lookup itself failed", which is a broken graph wearing a not-indexed disguise.
# Reporting the second as the first is how a broken CLI stays invisible.
fm_graph_project_for_path() {
  local dir=$1 abs json name
  abs=$(cd "$dir" 2>/dev/null && pwd -P) || return 1
  json=$(fm_graph_call "$(fm_graph_lookup_timeout)" list_projects) || return 2
  name=$(printf '%s\n' "$json" | jq -r --arg root "$abs" '
    [ .projects[]?
      | select((.root_path == $root) or (.git.canonical_root == $root))
      | .name ] | first // empty' 2>/dev/null) || return 2
  [ -n "$name" ] || return 1
  printf '%s\n' "$name"
}

# --- reindex ----------------------------------------------------------------

# fm_graph_reindex <dir> <project-name>: re-index an already-indexed project in
# place, so the refresh updates the recorded entry instead of creating a second
# one. Echoes the node count on success; returns 1 on any failure, having noted
# the cause via fm_graph_note_error. Never passes persistence true (see header).
#
# It passes the RESOLVED path AND the name the lookup read out of the graph (the
# header owns why the name is what addresses an entry), then checks the project the
# CLI says it wrote. Aiming and landing are not interchangeable: the name aims the
# refresh, only the response proves it arrived, and a binary that ignored the name
# fails here by name instead of refreshing some other entry quietly.
# The proof is REQUIRED, not merely checked when offered: a response carrying no
# project is a landing nothing verified, and a green line for one is the unearned
# reassurance both of docs/graph-cli-backend.md's incidents are about.
fm_graph_reindex() {
  local dir=$1 name=$2 abs mode args json nodes
  mode=$(fm_graph_mode)
  [ "$mode" != off ] || return 1
  # Enforced here rather than trusted to the caller: an empty name is not "refresh
  # nothing", it is the unnamed call that slugs the path and can create an entry.
  if [ -z "$name" ]; then
    fm_graph_note_error "no project name given, so nothing identifies the entry to refresh"
    return 1
  fi
  if ! abs=$(cd "$dir" 2>/dev/null && pwd -P); then
    fm_graph_note_error "could not resolve '$dir' to a directory"
    return 1
  fi
  # jq builds the argument, so a path holding a space, a quote, or a backslash is
  # carried as data rather than concatenated into a string the CLI must re-parse.
  if ! args=$(jq -nc --arg repo_path "$abs" --arg name "$name" --arg mode "$mode" \
    '{repo_path: $repo_path, name: $name, mode: $mode, persistence: false}'); then
    fm_graph_note_error "could not build the index_repository arguments"
    return 1
  fi
  if ! fm_graph_snapshot "$name"; then
    fm_graph_note_error "could not snapshot the graph database for '$name' in $(fm_graph_cache_dir), so a failed refresh could wipe it"
    return 1
  fi
  if ! json=$(fm_graph_call "$(fm_graph_reindex_timeout)" index_repository "$args") \
      || ! nodes=$(fm_graph_check_landing "$json" "$name"); then
    if ! fm_graph_restore "$name"; then
      fm_graph_note_error "$(cat "${FM_GRAPH_ERR_FILE:-/dev/null}" 2>/dev/null); and the snapshot could not be put back, so it is kept at $(fm_graph_cache_dir)/$name.db.fm-prev"
    fi
    return 1
  fi
  fm_graph_drop_snapshot "$name"
  printf '%s\n' "$nodes"
}

# fm_graph_check_landing <json> <name>: echo the node count when the response
# proves the refresh landed on <name>; otherwise note why and return 1.
fm_graph_check_landing() {
  local json=$1 name=$2 status project nodes
  status=$(printf '%s\n' "$json" | jq -r '.status // empty' 2>/dev/null)
  if [ "$status" != indexed ]; then
    fm_graph_note_error "index_repository reported status='${status:-none}'$(
      printf '%s\n' "$json" | jq -r 'if .hint then " (" + .hint + ")" else "" end' 2>/dev/null)"
    return 1
  fi
  project=$(printf '%s\n' "$json" | jq -r '.project // empty' 2>/dev/null)
  if [ -z "$project" ]; then
    fm_graph_note_error "the CLI reported no project for the refresh, so nothing proves '$name' is the entry it wrote"
    return 1
  fi
  if [ "$project" != "$name" ]; then
    fm_graph_note_error "the refresh landed on project '$project', not the recorded '$name', so '$name' is still stale"
    return 1
  fi
  nodes=$(printf '%s\n' "$json" | jq -r '.nodes // empty' 2>/dev/null)
  printf '%s\n' "$nodes"
}
