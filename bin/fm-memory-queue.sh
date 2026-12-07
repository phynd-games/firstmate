#!/usr/bin/env bash
# fm-memory-queue.sh - the machine-wide waiting-on-memory queue.
#
# Usage:
#   fm-memory-queue.sh enqueue --task <id> --kind <ship|scout> [--reason <text>] -- <fm-spawn args...>
#   fm-memory-queue.sh should-wait --task <id>
#   fm-memory-queue.sh tick [--now]
#   fm-memory-queue.sh dispatch
#   fm-memory-queue.sh list
#   fm-memory-queue.sh ack-notice
#   fm-memory-queue.sh prioritize <id> <n>
#   fm-memory-queue.sh retry <id>
#   fm-memory-queue.sh drop <id> --reason <text> [--home <path>]
#   fm-memory-queue.sh reclaim [--apply [--captain-approved]] [--task <id>]...
#
# Why this exists. bin/fm-memory-gate.sh refuses a fresh worker while this Mac
# is short on memory. A refusal alone loses the request: nothing restarts it.
# This script keeps every refused request durably and starts it again, in
# order, once memory recovers. docs/memory-queue.md owns the design and its
# reasoning; this header owns the mechanics.
#
# One queue per machine. Every firstmate home on this machine (the main home
# and each secondmate home) shares one queue directory:
#   ${FM_MEMORY_QUEUE_ROOT:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/memory-queue}
#     lock/                       the machine-wide lock (bin/fm-wake-lib.sh locks)
#     entries/<home-key>.<id>.entry   one waiting request, key=value lines
#     entries/<home-key>.<id>.argv    its recorded fm-spawn arguments, NUL-separated
#     homes/<home-key>            one home's last reading, heartbeat, and dwell clock
#     episode                     the current low-memory episode (notice and alert claims)
#     seq                         arrival counter
#     log                         append-only audit trail of every queue change
#     sample-attempts/<home>      when a home last asked for a sample that
#                                 was not taken
#     samples, sample-stamp, admissions   the memory check's own records, which
#                                 live here so every home shares them;
#                                 bin/fm-memory-gate.sh owns their format
#   It is under the user's state directory, not a temp directory, so a reboot
#   keeps it. An entry is written with a temp file and a rename, so a request
#   is either wholly recorded or absent, never torn.
#
# Ownership. An entry belongs to the home that enqueued it, and only that home
# starts it, retries it, or reprioritizes it, because only that home holds the
# brief and the backlog record. Every change to the queue happens under the
# machine-wide lock, so two homes can neither start the same request twice nor
# lose one. An entry leaves the queue only when its worker exists in its home
# (state/<id>.meta), or by an explicit `drop` with a reason.
#
# Order. Lowest priority number first (default 50, set with `prioritize`), then
# earliest arrival. One request starts at a time, machine-wide.
#
# When waiting work starts (hysteresis). bin/fm-memory-gate.sh --status owns the
# readings and every threshold, including what makes the level clear rather
# than only good enough for a new start. A request starts only when the level
# has been clear for the whole dwell
# period, and at least the spacing period after the previous start, so one
# start's memory cost is visible before the next. A fresh spawn that passes the
# gate while other requests are still waiting joins the queue behind them
# instead of jumping it.
#
# Verbs
#   enqueue      Called by bin/fm-spawn.sh on a memory refusal. Records the
#                request (idempotent per home and task: a repeat keeps the
#                original arrival time and takes the newest arguments). Prints
#                plain lines and then exactly one machine-readable line:
#                  FM_SPAWN_MEMORY_QUEUED: task=<id> position=<n> waiting=<n> notice=<owed|already-told>
#                notice=owed means this request opened a low-memory episode and
#                the captain has not been told yet; exactly one enqueue per
#                episode, machine-wide, gets it. With queue=off in
#                config/memory-gate nothing is recorded and the one line is
#                  FM_SPAWN_MEMORY_NOT_QUEUED: task=<id> reason=queue-off
#                (entries already queued still start in their turn).
#   should-wait  Called by bin/fm-spawn.sh after the gate passed. Exit 75 when
#                another request is waiting ahead of this one, else 0. Any error
#                answers 0, so a queue fault never blocks a start.
#   tick         Called by the watcher poll loop (bin/fm-watch.sh). Cheap and
#                silent unless something needs firstmate: it reconciles this
#                home's entries, records the reading, and appends a durable
#                `check:` wake for each of the events below. Runs at most once
#                per FM_MEMORY_QUEUE_TICK_SECS (default 30) per home; --now
#                skips that cadence. Prints one `actionable: <reason>` line per
#                wake appended; the watcher wakes firstmate when any is printed.
#                Before any of that, queue or no queue, it asks the memory check
#                for one machine-wide sample (`fm-memory-gate.sh --sample`) when
#                the last one is FM_MEMORY_QUEUE_SAMPLE_SECS old, so whichever
#                home ticks first takes it and the others skip it. A home whose
#                rule takes no sample (policy=swap, the check off, not macOS)
#                records its own attempt under sample-attempts/, so it asks
#                only once per cadence and never holds back another home's
#                sample.
#   dispatch     Run by firstmate on a `ready` wake. Starts the next request if
#                it belongs to this home and the conditions above still hold,
#                by re-running bin/fm-spawn.sh with the recorded arguments.
#                Prints the spawn's own output and then exactly one line:
#                  FM_MEMORY_QUEUE_DISPATCH: result=<started|refused|failed|none> [task=<id>] [reason=<text>] remaining=<n>
#                Exit 0 for started or none, 75 when memory refused it again
#                (it stays queued), 1 when the start failed for another reason
#                (it stays queued as failed until `retry` or `drop`).
#   list         The queue in order, this home's memory level, the current
#                mode, and this home's workers stopped to free memory.
#   ack-notice   Records that the captain was told about this episode.
#   prioritize   Sets one of this home's entries to priority <n> (0-999).
#   retry        Returns one of this home's failed entries to waiting.
#   drop         Removes an entry on purpose. --reason is required and logged.
#                --home names another home's entry, for a home that is gone.
#   reclaim      Lists this home's workers that are safe to stop to free
#                memory, oldest idle first, and why each other worker is not.
#                --apply stops them (up to reclaim-batch per run, or exactly the
#                --task ids given) with `bin/fm-control.sh <id> exit --if-idle`.
#                In working-hours mode --apply refuses unless --captain-approved
#                is given, which firstmate passes only after the captain named
#                the workers; in autonomous mode it acts on its own.
#                bin/fm-autonomous-mode.sh owns which mode applies.
#
# Wake reasons appended by tick (kind `check`, one durable record each):
#   memory-queue ready: ...           memory recovered and this home's request is next
#   memory-queue notice: ...          the captain has not yet been told work is waiting
#   memory-queue stuck: ...           nothing has started for stuck-alert-secs
#   memory-queue failed: ...          a queued start failed for a non-memory reason
#   memory-queue reclaim: ...         autonomous mode: stop idle workers now
#   memory-queue reclaim-suggest: ... working hours: ask the captain first
# notice and stuck are claimed once per episode machine-wide, by the main home
# when it is running and otherwise by whichever home sees them first.
#
# Reclaim eligibility. A worker is safe to stop only when ALL of these hold:
#   - it is a ship or scout worker of this home (never a secondmate);
#   - its agent is running and its activity reads exactly idle, as decided by
#     `bin/fm-control.sh <id> exit --if-idle --dry-run` (busy or unreadable
#     refuses);
#   - it is finished (bin/fm-crew-state.sh reads done), or it is waiting on a
#     decision with an open keyed decision record in its status log and no
#     validation run in flight;
#   - nothing would be lost: a ship worker's local copy has no uncommitted
#     change, and a finished ship worker's commits are pushed (or the task is
#     local-only, whose commits stay in the kept local copy); a finished scout
#     has written its report; a worker waiting on a decision has no
#     uncommitted change at all;
#   - its brief still exists, so `bin/fm-control.sh <id> relaunch` can bring it
#     back.
# Stopping a worker is only `fm-control.sh exit`: the endpoint, the local copy,
# the branch, the task record, and the decision record all stay. A stopped
# worker leaves state/<id>.memory-reclaim, which names why it stopped, and is
# resumed with `bin/fm-control.sh <id> relaunch --note <text>`; a successful
# relaunch (bin/fm-spawn.sh) or a teardown removes that marker.
#
# Per-home record of waiting work: state/.memory-queue-waiting holds this home's
# count of waiting entries and is absent at zero. bin/fm-supervision-lib.sh
# reads it so queued work counts as work that needs supervision.
#
# Fail-open. A queue that cannot be read or locked never blocks a start and
# never drops a request: should-wait answers "proceed", tick does nothing this
# cycle, and enqueue still records the request without the lock.
#
# Environment:
#   FM_MEMORY_QUEUE_ROOT           the queue directory (tests isolate with it)
#   FM_MEMORY_QUEUE_TICK_SECS      tick cadence per home (30)
#   FM_MEMORY_QUEUE_SAMPLE_SECS    memory sample cadence, machine-wide (30)
#   FM_MEMORY_QUEUE_HOME_FRESH_SECS  a home with no tick for this long is not
#                                  waited on for ordering (300)
#   FM_MEMORY_QUEUE_OFFER_SECS     a ready request its home has not started for
#                                  this long stops holding up others (600)
#   FM_MEMORY_QUEUE_NOTICE_GRACE_SECS  wait before re-raising an unacknowledged
#                                  notice as a wake (120)
#   FM_MEMORY_QUEUE_DISPATCH_TASK  set by dispatch for the spawn it runs
# Test injection (read only when set; nothing else in firstmate sets these):
#   FM_MEMORY_QUEUE_TEST_NOW         the current time as whole epoch seconds
#   FM_MEMORY_QUEUE_TEST_SPAWN       replaces bin/fm-spawn.sh in dispatch
#   FM_MEMORY_QUEUE_TEST_CONTROL     replaces bin/fm-control.sh in reclaim
#   FM_MEMORY_QUEUE_TEST_CREW_STATE  replaces bin/fm-crew-state.sh in reclaim
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

VERB=${1:-}
case "$VERB" in
  -h|--help) usage; exit 0 ;;
  '') usage >&2; exit 2 ;;
esac
shift

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
if [ -d "$FM_HOME" ]; then
  FM_HOME=$(cd "$FM_HOME" && pwd -P)
fi
export FM_HOME
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
QUEUE_ROOT="${FM_MEMORY_QUEUE_ROOT:-${XDG_STATE_HOME:-${HOME:-/nonexistent}/.local/state}/firstmate/memory-queue}"
ENTRIES="$QUEUE_ROOT/entries"
HOMES="$QUEUE_ROOT/homes"
EPISODE="$QUEUE_ROOT/episode"
QUEUE_LOCK="$QUEUE_ROOT/lock"
QUEUE_LOG="$QUEUE_ROOT/log"
WAITING_MIRROR="$STATE/.memory-queue-waiting"
REFUSED_EXIT=75
DEFAULT_PRIORITY=50
SPAWN_CMD="${FM_MEMORY_QUEUE_TEST_SPAWN:-$SCRIPT_DIR/fm-spawn.sh}"
CONTROL_CMD="${FM_MEMORY_QUEUE_TEST_CONTROL:-$SCRIPT_DIR/fm-control.sh}"
CREW_STATE_CMD="${FM_MEMORY_QUEUE_TEST_CREW_STATE:-$SCRIPT_DIR/fm-crew-state.sh}"

TICK_SECS=${FM_MEMORY_QUEUE_TICK_SECS:-30}
HOME_FRESH_SECS=${FM_MEMORY_QUEUE_HOME_FRESH_SECS:-300}
OFFER_SECS=${FM_MEMORY_QUEUE_OFFER_SECS:-600}
NOTICE_GRACE_SECS=${FM_MEMORY_QUEUE_NOTICE_GRACE_SECS:-120}
SAMPLE_SECS=${FM_MEMORY_QUEUE_SAMPLE_SECS:-30}
for _setting in TICK_SECS HOME_FRESH_SECS OFFER_SECS NOTICE_GRACE_SECS SAMPLE_SECS; do
  case "${!_setting}" in
    ''|*[!0-9]*) echo "fm-memory-queue: ${_setting} must be a whole number of seconds" >&2; exit 2 ;;
  esac
done

now() {
  case "${FM_MEMORY_QUEUE_TEST_NOW:-}" in
    ''|*[!0-9]*) date +%s ;;
    *) printf '%s\n' "$FM_MEMORY_QUEUE_TEST_NOW" ;;
  esac
}

# gate <args...>: bin/fm-memory-gate.sh for this home, on this script's clock.
gate() {
  FM_HOME="$FM_HOME" FM_MEMORY_GATE_TEST_NOW="${FM_MEMORY_QUEUE_TEST_NOW:-}" \
    "$SCRIPT_DIR/fm-memory-gate.sh" "$@" --config "$CONFIG"
}

# The watcher calls tick every poll cycle, so the empty-queue answer must cost
# almost nothing: no library is sourced and no lock is taken. Its one standing
# job is the machine-wide memory sample, taken by whichever home's tick first
# finds the last one SAMPLE_SECS old, queue or no queue, because the memory
# check compares kernel counters against it.
if [ "$VERB" = tick ]; then
  _stamp=
  if [ -f "$QUEUE_ROOT/sample-stamp" ]; then
    read -r _stamp < "$QUEUE_ROOT/sample-stamp" 2>/dev/null || _stamp=
  fi
  _now=$(now)
  _due=0
  case "$_stamp" in
    ''|*[!0-9]*|0?*) _due=1 ;;
    *)
      if [ $((_now - _stamp)) -ge "$SAMPLE_SECS" ] || [ "$_now" -lt "$_stamp" ]; then _due=1; fi ;;
  esac
  if [ "$_due" -eq 1 ]; then
    _attempt_dir="$QUEUE_ROOT/sample-attempts"
    _attempt="$_attempt_dir/${FM_HOME//[!A-Za-z0-9._-]/_}"
    _last=
    if [ -f "$_attempt" ]; then
      read -r _last < "$_attempt" 2>/dev/null || _last=
    fi
    case "$_last" in
      ''|*[!0-9]*|0?*) ;;
      *) if [ "$_now" -ge "$_last" ] && [ $((_now - _last)) -lt "$SAMPLE_SECS" ]; then _due=0; fi ;;
    esac
  fi
  if [ "$_due" -eq 1 ]; then
    gate --sample >/dev/null 2>&1 || true
    _stamp=
    if [ -f "$QUEUE_ROOT/sample-stamp" ]; then
      read -r _stamp < "$QUEUE_ROOT/sample-stamp" 2>/dev/null || _stamp=
    fi
    case "$_stamp" in
      ''|*[!0-9]*|0?*) _stamp=0 ;;
    esac
    if [ "$_stamp" -lt "$_now" ] && mkdir -p "$_attempt_dir" 2>/dev/null \
      && printf '%s\n' "$_now" > "$_attempt.$$" 2>/dev/null; then
      mv -f "$_attempt.$$" "$_attempt" 2>/dev/null || rm -f "$_attempt.$$"
    fi
  fi
  _any=0
  for _entry in "$ENTRIES"/*.entry; do
    [ -e "$_entry" ] && { _any=1; break; }
  done
  if [ "$_any" -eq 0 ] && [ ! -e "$EPISODE" ] && [ ! -e "$WAITING_MIRROR" ]; then
    exit 0
  fi
fi

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

die() {
  echo "fm-memory-queue: $1" >&2
  exit "${2:-1}"
}

clean() {  # one line, no tabs
  printf '%s' "$1" | tr '\t\r\n' '   ' | cut -c1-600
}

valid_id() {
  case "$1" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

home_key_of() {  # <home path>
  printf 'h%s' "$(printf '%s' "$1" | cksum | awk '{ print $1 }')"
}

HOME_KEY=$(home_key_of "$FM_HOME")
HOME_RECORD="$HOMES/$HOME_KEY"

# --- key=value records ------------------------------------------------------

kv_get() {  # <file> <key>
  [ -f "$1" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }' "$1" 2>/dev/null
}

# kv_set <file> <key> <value> [<key> <value>]...: replace or add keys, written
# through a temp file and a rename so a reader never sees a torn record.
kv_set() {
  local file=$1 tmp pairs
  shift
  pairs=$#
  [ -f "$file" ] || : > "$file" || return 1
  tmp=$(mktemp "$file.XXXXXX") || return 1
  if awk -v n="$pairs" '
      BEGIN {
        for (i = 1; i <= n; i += 2) { k = ARGV[i]; set[k] = ARGV[i + 1]; order[++c] = k; ARGV[i] = ""; ARGV[i + 1] = "" }
      }
      { k = $0; sub(/=.*/, "", k)
        if (k in set) { if (!(k in done)) { print k "=" set[k]; done[k] = 1 } next }
        print }
      END { for (i = 1; i <= c; i++) { k = order[i]; if (!(k in done)) print k "=" set[k] } }
    ' "$@" "$file" > "$tmp"; then
    mv -f "$tmp" "$file"
  else
    rm -f "$tmp"
    return 1
  fi
}

log_event() {  # <event> <task> <detail>
  mkdir -p "$QUEUE_ROOT" 2>/dev/null || return 0
  printf '%s\t%s\t%s\t%s\t%s\n' "$(now)" "$1" "$FM_HOME" "$2" "$(clean "$3")" >> "$QUEUE_LOG" 2>/dev/null || true
}

# --- machine-wide lock ------------------------------------------------------

LOCK_HELD=0
queue_lock() {  # <tries of 0.1s>
  mkdir -p "$QUEUE_ROOT" "$ENTRIES" "$HOMES" 2>/dev/null || return 1
  fm_lock_acquire_bounded "$QUEUE_LOCK" "$1" || return 1
  LOCK_HELD=1
}
queue_unlock() {
  [ "$LOCK_HELD" -eq 1 ] || return 0
  LOCK_HELD=0
  fm_lock_release "$QUEUE_LOCK" || true
}
trap queue_unlock EXIT

# --- memory status and settings ---------------------------------------------

LEVEL=unavailable
QUEUE_SETTING=on
DWELL_SECS=120
SPACING_SECS=90
STUCK_SECS=3600
RECLAIM_SETTING=on
RECLAIM_AFTER_SECS=300
RECLAIM_BATCH=2
STATUS_TEXT=

status_field() {  # <name>
  printf '%s\n' "$STATUS_TEXT" | tr ' ' '\n' | awk -F= -v k="$1" '$1 == k { print $2; exit }'
}

# read_status: one call to the gate's status form. A gate that cannot answer
# leaves the fail-open defaults above (level unavailable counts as clear).
read_status() {
  local value
  STATUS_TEXT=$(gate --status 2>/dev/null) || STATUS_TEXT=
  case "$STATUS_TEXT" in
    'FM_MEMORY_STATUS: '*) ;;
    *) STATUS_TEXT=; return 0 ;;
  esac
  value=$(status_field level); [ -z "$value" ] || LEVEL=$value
  value=$(status_field queue); [ -z "$value" ] || QUEUE_SETTING=$value
  value=$(status_field dwell_secs); case "$value" in ''|*[!0-9]*) ;; *) DWELL_SECS=$value ;; esac
  value=$(status_field spacing_secs); case "$value" in ''|*[!0-9]*) ;; *) SPACING_SECS=$value ;; esac
  value=$(status_field stuck_secs); case "$value" in ''|*[!0-9]*) ;; *) STUCK_SECS=$value ;; esac
  value=$(status_field reclaim); [ -z "$value" ] || RECLAIM_SETTING=$value
  value=$(status_field reclaim_after_secs); case "$value" in ''|*[!0-9]*) ;; *) RECLAIM_AFTER_SECS=$value ;; esac
  value=$(status_field reclaim_batch); case "$value" in ''|*[!0-9]*|0) ;; *) RECLAIM_BATCH=$value ;; esac
}

level_ok() {
  case "$LEVEL" in clear|off|unavailable) return 0 ;; esac
  return 1
}

# --- entries ----------------------------------------------------------------

entry_path() {  # <home-key> <id>
  printf '%s/%s.%s.entry' "$ENTRIES" "$1" "$2"
}

# entries_sorted: one TAB-separated line per entry, in queue order:
#   priority enqueued seq state home_key id claim_pid offered_first home file
entries_sorted() {
  local files=()
  local f
  for f in "$ENTRIES"/*.entry; do
    [ -f "$f" ] && files+=("$f")
  done
  [ "${#files[@]}" -gt 0 ] || return 0
  awk '
    function field(k) { return (k in v) ? v[k] : "" }
    function num(k, d) { return (field(k) ~ /^[0-9]+$/) ? field(k) : d }
    function emit() {
      if (field("id") == "" || field("home_key") == "") return
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", num("priority", 50), num("enqueued", 0), num("seq", 0), \
        (field("state") == "" ? "waiting" : field("state")), field("home_key"), field("id"), \
        (field("claim_pid") == "" ? "-" : field("claim_pid")), (field("offered_first") == "" ? "-" : field("offered_first")), \
        (field("home") == "" ? "-" : field("home")), file
    }
    FNR == 1 { if (file != "") emit(); file = FILENAME; split("", v) }
    { k = $0; sub(/=.*/, "", k); val = $0; sub(/^[^=]*=/, "", val); v[k] = val }
    END { if (file != "") emit() }
  ' "${files[@]}" 2>/dev/null | sort -t "$(printf '\t')" -k1,1n -k2,2n -k3,3n -k6,6
}

pid_alive() {
  case "$1" in ''|-|*[!0-9]*) return 1 ;; esac
  kill -0 "$1" 2>/dev/null
}

home_fresh() {  # <home-key> <now>
  local beat
  [ "$1" = "$HOME_KEY" ] && return 0
  beat=$(kv_get "$HOMES/$1" heartbeat)
  case "$beat" in ''|*[!0-9]*) return 1 ;; esac
  [ $(($2 - beat)) -lt "$HOME_FRESH_SECS" ]
}

# holds_order <home-key> <offered_first> <now>: whether a waiting entry must be
# started before any entry behind it. An entry whose home is not ticking, or
# whose home was told it is ready and has not started it within OFFER_SECS,
# stays queued but stops holding up everyone else.
holds_order() {
  home_fresh "$1" "$3" || return 1
  case "$2" in
    ''|-|*[!0-9]*) return 0 ;;
  esac
  [ $(($3 - $2)) -lt "$OFFER_SECS" ] || [ "$1" = "$HOME_KEY" ]
}

remove_entry() {  # <entry file>
  rm -f -- "$1" "${1%.entry}.argv"
}

# update_mirror: this home's waiting count, absent at zero.
update_mirror() {
  local count=0 f
  for f in "$ENTRIES/$HOME_KEY".*.entry; do
    [ -f "$f" ] || continue
    case "$(kv_get "$f" state)" in
      failed) ;;
      *) count=$((count + 1)) ;;
    esac
  done
  [ -d "$STATE" ] || return 0
  if [ "$count" -gt 0 ]; then
    printf '%s\n' "$count" > "$WAITING_MIRROR.tmp.$$" 2>/dev/null && mv -f "$WAITING_MIRROR.tmp.$$" "$WAITING_MIRROR"
  else
    rm -f "$WAITING_MIRROR"
  fi
}

# reconcile: repair claims and retire satisfied entries. Runs under the lock.
#   - a `dispatching` claim whose process is gone returns to waiting;
#   - one of this home's entries whose worker now exists has been satisfied,
#     whether the queue started it or firstmate started it directly.
reconcile() {
  local f state pid id
  for f in "$ENTRIES"/*.entry; do
    [ -f "$f" ] || continue
    state=$(kv_get "$f" state)
    pid=$(kv_get "$f" claim_pid)
    if [ "$state" = dispatching ]; then
      pid_alive "$pid" && continue
      kv_set "$f" state waiting claim_pid '' claim_started '' || true
      log_event claim-released "$(kv_get "$f" id)" "the starting process is gone"
    fi
    [ "$(kv_get "$f" home_key)" = "$HOME_KEY" ] || continue
    id=$(kv_get "$f" id)
    if [ -n "$id" ] && [ -f "$STATE/$id.meta" ]; then
      remove_entry "$f"
      progress_mark
      log_event satisfied "$id" "the worker exists in its home"
    fi
  done
  update_mirror
}

any_entries() {
  local f
  for f in "$ENTRIES"/*.entry; do
    [ -f "$f" ] && return 0
  done
  return 1
}

# any_active_entries: whether any entry is waiting or being started. A failed
# entry stays queued but does not keep a low-memory episode open.
any_active_entries() {
  local f
  for f in "$ENTRIES"/*.entry; do
    [ -f "$f" ] || continue
    case "$(kv_get "$f" state)" in failed) ;; *) return 0 ;; esac
  done
  return 1
}

# --- episode ----------------------------------------------------------------

episode_ensure() {  # <now>
  [ -f "$EPISODE" ] && return 0
  kv_set "$EPISODE" id "$1-$$" started "$1" last_progress "$1" last_dispatch 0 \
    notice_home '' notice_acked 0 notice_wake 0 stuck_alerted 0
  log_event episode-opened - "work is waiting for memory"
}

episode_close() {
  [ -f "$EPISODE" ] || return 0
  rm -f "$EPISODE"
  log_event episode-closed - "nothing is waiting for memory"
  if [ -f "$QUEUE_LOG" ] && [ "$(wc -l < "$QUEUE_LOG" | tr -d ' ')" -gt 4000 ]; then
    tail -n 2000 "$QUEUE_LOG" > "$QUEUE_LOG.tmp.$$" 2>/dev/null && mv -f "$QUEUE_LOG.tmp.$$" "$QUEUE_LOG"
  fi
}

progress_mark() {
  [ -f "$EPISODE" ] || return 0
  kv_set "$EPISODE" last_progress "$(now)" stuck_alerted 0 || true
}

# preferred_claimer <now>: whether this home should raise a machine-wide,
# once-per-episode message. The main home does when it is running; a secondmate
# home does only when no main home has ticked recently, so the message still
# reaches a firstmate that can pass it up.
preferred_claimer() {
  local f beat
  fm_root_is_secondmate_home "$FM_HOME" || return 0
  for f in "$HOMES"/h*; do
    [ -f "$f" ] || continue
    [ "$(kv_get "$f" secondmate)" = 0 ] || continue
    beat=$(kv_get "$f" heartbeat)
    case "$beat" in ''|*[!0-9]*) continue ;; esac
    [ $(($1 - beat)) -lt "$HOME_FRESH_SECS" ] && return 1
  done
  return 0
}

# --- wakes ------------------------------------------------------------------

export FM_WAKE_APPEND_LOCK_TRIES="${FM_WAKE_APPEND_LOCK_TRIES:-100}"
export FM_WAKE_QUEUED_KEYS_LOCK_TRIES="${FM_WAKE_QUEUED_KEYS_LOCK_TRIES:-100}"

wake_key_queued() {  # <key>
  local queued
  queued=$(fm_wake_queued_keys check 2>/dev/null || true)
  printf '%s\n' "$queued" | grep -Fx -- "$1" >/dev/null 2>&1
}

emit_wake() {  # <key> <reason>
  fm_wake_append check "$1" "$2" || return 1
  printf 'actionable: %s\n' "$2"
}

# --- verbs ------------------------------------------------------------------

cmd_enqueue() {
  local task='' kind='' reason='' argv_seen=0 file tmp existing=0 t seq position=0 waiting=0 notice=already-told
  local line state hk id
  while [ $# -gt 0 ]; do
    case "$1" in
      --task) [ $# -ge 2 ] || die "--task requires a value" 2; task=$2; shift 2 ;;
      --kind) [ $# -ge 2 ] || die "--kind requires a value" 2; kind=$2; shift 2 ;;
      --reason) [ $# -ge 2 ] || die "--reason requires a value" 2; reason=$2; shift 2 ;;
      --) shift; argv_seen=1; break ;;
      *) die "enqueue: unknown argument: $1" 2 ;;
    esac
  done
  valid_id "$task" || die "enqueue: --task must be a task id" 2
  case "$kind" in ship|scout) ;; *) die "enqueue: --kind must be ship or scout" 2 ;; esac
  [ "$argv_seen" -eq 1 ] && [ $# -gt 0 ] || die "enqueue: the fm-spawn arguments are required after --" 2
  read_status
  if [ "$QUEUE_SETTING" = off ]; then
    echo "Not queued: the memory queue is turned off in config/memory-gate (queue=off), so $task must be started again by hand once memory recovers."
    echo "FM_SPAWN_MEMORY_NOT_QUEUED: task=$task reason=queue-off"
    return 0
  fi
  mkdir -p "$QUEUE_ROOT" "$ENTRIES" "$HOMES" || die "the queue directory $QUEUE_ROOT could not be created"

  # The request is recorded even when the lock cannot be taken: the entry is one
  # atomic file per home and task, and losing it is the one outcome this script
  # exists to prevent. Only the arrival counter and the episode claim need the
  # lock, and both degrade safely without it.
  queue_lock 300 || echo "note: the memory queue lock was busy; recording the request without it" >&2
  t=$(now)
  file=$(entry_path "$HOME_KEY" "$task")
  if [ "$LOCK_HELD" -eq 1 ] && ! any_active_entries; then
    episode_close
  fi
  tmp=$(mktemp "${file%.entry}.argv.XXXXXX") || die "the request for $task could not be recorded in $ENTRIES"
  printf '%s\0' "$@" > "$tmp" || { rm -f "$tmp"; die "the request for $task could not be recorded in $ENTRIES"; }
  mv -f "$tmp" "${file%.entry}.argv" || { rm -f "$tmp"; die "the request for $task could not be recorded in $ENTRIES"; }
  if [ -f "$file" ]; then
    existing=1
    kv_set "$file" state waiting claim_pid '' claim_started '' failed_wake '' \
      offered_first '' offered_last '' reason "$(clean "$reason")" cwd "$PWD" kind "$kind" \
      || die "the request for $task could not be recorded in $ENTRIES"
  else
    seq=$(cat "$QUEUE_ROOT/seq" 2>/dev/null || echo 0)
    case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
    seq=$((seq + 1))
    [ "$LOCK_HELD" -eq 1 ] && printf '%s\n' "$seq" > "$QUEUE_ROOT/seq"
    tmp=$(mktemp "$file.XXXXXX") || die "the request for $task could not be recorded in $ENTRIES"
    {
      printf 'schema=fm-memory-queue-entry.v1\n'
      printf 'id=%s\n' "$task"
      printf 'home=%s\n' "$FM_HOME"
      printf 'home_key=%s\n' "$HOME_KEY"
      printf 'kind=%s\n' "$kind"
      printf 'priority=%s\n' "$DEFAULT_PRIORITY"
      printf 'enqueued=%s\n' "$t"
      printf 'seq=%s\n' "$seq"
      printf 'state=waiting\n'
      printf 'reason=%s\n' "$(clean "$reason")"
      printf 'cwd=%s\n' "$PWD"
      printf 'attempts=0\n'
    } > "$tmp" || { rm -f "$tmp"; die "the request for $task could not be recorded in $ENTRIES"; }
    mv -f "$tmp" "$file" || { rm -f "$tmp"; die "the request for $task could not be recorded in $ENTRIES"; }
  fi
  [ -f "$file" ] && [ -f "${file%.entry}.argv" ] || die "the request for $task could not be recorded in $ENTRIES"

  if [ "$LOCK_HELD" -eq 1 ]; then
    episode_ensure "$t"
    if [ -z "$(kv_get "$EPISODE" notice_home)" ]; then
      kv_set "$EPISODE" notice_home "$HOME_KEY" && notice=owed
    fi
  fi
  # A home that just queued work counts as present for ordering at once, before
  # its first tick.
  kv_set "$HOME_RECORD" home "$FM_HOME" heartbeat "$t" \
    secondmate "$(fm_root_is_secondmate_home "$FM_HOME" && echo 1 || echo 0)" || true
  update_mirror
  if [ "$existing" -eq 1 ]; then
    log_event re-enqueued "$task" "$reason"
  else
    log_event enqueued "$task" "$reason"
  fi
  while IFS=$'\t' read -r _ _ _ state hk id _; do
    [ "$state" = failed ] && continue
    waiting=$((waiting + 1))
    if [ "$hk" = "$HOME_KEY" ] && [ "$id" = "$task" ]; then position=$waiting; fi
  done <<EOF
$(entries_sorted)
EOF
  queue_unlock

  echo "Queued instead: $task will start on its own when memory recovers (position $position of $waiting waiting for memory)."
  if [ "$notice" = owed ]; then
    if fm_root_is_secondmate_home "$FM_HOME"; then
      echo "Report up once, through your status line, that this work is waiting for memory and will start on its own, so the main firstmate can tell the captain. Then run: bin/fm-memory-queue.sh ack-notice"
    else
      echo "Tell the captain once, in plain words, that this work is waiting for memory and will start on its own. Then run: bin/fm-memory-queue.sh ack-notice"
    fi
  else
    echo "The captain has already been told that work is waiting for memory; no new message is owed for this one."
  fi
  echo "Keep supervision running while it waits: the queue is started from the watcher."
  echo "FM_SPAWN_MEMORY_QUEUED: task=$task position=$position waiting=$waiting notice=$notice"
}

# should-wait: read-only and lock-free, so a busy or broken queue answers
# "proceed".
cmd_should_wait() {
  local task='' t line prio state hk id offered mine_seen=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --task) [ $# -ge 2 ] || exit 0; task=$2; shift 2 ;;
      *) exit 0 ;;
    esac
  done
  valid_id "$task" || exit 0
  any_entries || exit 0
  # With the queue turned off a new request could not join it, so it must not
  # be told to wait behind it either; with the memory check turned off nothing
  # is held back for memory at all.
  read_status
  [ "$QUEUE_SETTING" != off ] || exit 0
  [ "$LEVEL" != off ] || exit 0
  t=$(now)
  line=$(entries_sorted) || exit 0
  # A request already in the queue waits only for entries ahead of it; a new
  # one arrives at the default priority, behind every entry at or above it.
  if [ -f "$(entry_path "$HOME_KEY" "$task")" ]; then mine_seen=1; fi
  while IFS=$'\t' read -r prio _ _ state hk id _ offered _; do
    [ -n "$id" ] || continue
    if [ "$hk" = "$HOME_KEY" ] && [ "$id" = "$task" ]; then exit 0; fi
    [ "$state" = waiting ] || continue
    holds_order "$hk" "$offered" "$t" || continue
    if [ "$mine_seen" -eq 0 ] && [ "$prio" -gt "$DEFAULT_PRIORITY" ]; then continue; fi
    exit "$REFUSED_EXIT"
  done <<EOF
$line
EOF
  exit 0
}

# head_entry <now>: prints the entries_sorted line of the request that must
# start next, or nothing.
head_entry() {
  local line state hk offered
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    IFS=$'\t' read -r _ _ _ state hk _ _ offered _ <<EOF
$line
EOF
    [ "$state" = waiting ] || continue
    holds_order "$hk" "$offered" "$1" || continue
    printf '%s\n' "$line"
    return 0
  done <<EOF
$(entries_sorted)
EOF
  return 0
}

dispatch_in_flight() {
  local state pid
  while IFS=$'\t' read -r _ _ _ state _ _ pid _; do
    [ "$state" = dispatching ] && pid_alive "$pid" && return 0
  done <<EOF
$(entries_sorted)
EOF
  return 1
}

count_waiting() {
  local n=0 state
  while IFS=$'\t' read -r _ _ _ state _; do
    case "$state" in waiting|dispatching) n=$((n + 1)) ;; esac
  done <<EOF
$(entries_sorted)
EOF
  printf '%s\n' "$n"
}

oldest_waiting_epoch() {
  local oldest='' enq state
  while IFS=$'\t' read -r _ enq _ state _; do
    case "$state" in waiting|dispatching) ;; *) continue ;; esac
    case "$enq" in ''|*[!0-9]*) continue ;; esac
    if [ -z "$oldest" ] || [ "$enq" -lt "$oldest" ]; then oldest=$enq; fi
  done <<EOF
$(entries_sorted)
EOF
  printf '%s\n' "$oldest"
}

# ready_reason <now>: empty when the next request may start now, else why not.
ready_reason() {
  local t=$1 since last
  level_ok || { printf 'memory is still short (level %s)' "$LEVEL"; return 0; }
  since=$(kv_get "$HOME_RECORD" clear_since)
  case "$since" in
    ''|*[!0-9]*) printf 'memory has not yet read clear for %ss' "$DWELL_SECS"; return 0 ;;
  esac
  [ $((t - since)) -ge "$DWELL_SECS" ] || { printf 'memory has read clear for %ss of the required %ss' "$((t - since))" "$DWELL_SECS"; return 0; }
  last=$(kv_get "$EPISODE" last_dispatch)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((t - last)) -ge "$SPACING_SECS" ] || { printf 'the previous start was %ss ago and starts are spaced %ss apart' "$((t - last))" "$SPACING_SECS"; return 0; }
  dispatch_in_flight && { printf 'another queued request is starting right now'; return 0; }
  return 0
}

has_local_workers() {
  local meta kind
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    kind=$(kv_get "$meta" kind)
    case "$kind" in secondmate) continue ;; esac
    [ -z "$(kv_get "$meta" remote_host)" ] || continue
    return 0
  done
  return 1
}

autonomous_now() {
  "$SCRIPT_DIR/fm-autonomous-mode.sh" --config "$CONFIG" is-autonomous 2>/dev/null
}

cmd_tick() {
  local force=0 t last line head hk id file since started oldest waiting stamp
  local episode_id last_wake interval offered_last mode
  [ "${1:-}" = --now ] && force=1
  t=$(now)
  if [ "$force" -eq 0 ]; then
    last=$(kv_get "$HOME_RECORD" last_tick)
    case "$last" in
      ''|*[!0-9]*) ;;
      *) [ $((t - last)) -ge "$TICK_SECS" ] || [ "$t" -lt "$last" ] || return 0 ;;
    esac
  fi
  read_status
  queue_lock 20 || return 0
  reconcile
  for stamp in "$STATE"/*.memory-reclaim; do
    [ -f "$stamp" ] || continue
    [ -f "${stamp%.memory-reclaim}.meta" ] || rm -f "$stamp"
  done
  since=$(kv_get "$HOME_RECORD" clear_since)
  if level_ok; then
    case "$since" in ''|*[!0-9]*) since=$t ;; esac
  else
    since=
  fi
  kv_set "$HOME_RECORD" home "$FM_HOME" heartbeat "$t" last_tick "$t" level "$LEVEL" clear_since "$since" \
    secondmate "$(fm_root_is_secondmate_home "$FM_HOME" && echo 1 || echo 0)" || true

  if ! any_entries; then
    episode_close
    return 0
  fi
  if any_active_entries; then
    episode_ensure "$t"
  else
    episode_close
  fi
  episode_id=$(kv_get "$EPISODE" id)
  waiting=$(count_waiting)

  # A queued start that failed for a non-memory reason: one wake per failure.
  for file in "$ENTRIES/$HOME_KEY".*.entry; do
    [ -f "$file" ] || continue
    [ "$(kv_get "$file" state)" = failed ] || continue
    [ -z "$(kv_get "$file" failed_wake)" ] || continue
    id=$(kv_get "$file" id)
    if emit_wake "memory-queue-failed-$id-$(kv_get "$file" attempts)" \
      "check: memory-queue failed: the queued start of $id failed (exit $(kv_get "$file" last_rc)); it stays queued. Run bin/fm-memory-queue.sh list, then retry $id or drop $id --reason <why>"; then
      kv_set "$file" failed_wake "$t" || true
    fi
  done

  [ "$waiting" -gt 0 ] || return 0

  if preferred_claimer "$t"; then
    # The captain must hear, once, that work is waiting. The enqueue that
    # opened the episode told its own firstmate; this is the durable repeat for
    # a firstmate that restarted or never acknowledged.
    started=$(kv_get "$EPISODE" started)
    case "$started" in ''|*[!0-9]*) started=$t ;; esac
    if [ "$(kv_get "$EPISODE" notice_acked)" != 1 ] && [ "$(kv_get "$EPISODE" notice_wake)" != 1 ] \
      && [ $((t - started)) -ge "$NOTICE_GRACE_SECS" ]; then
      if emit_wake "memory-queue-notice-$episode_id" \
        "check: memory-queue notice: $waiting request(s) are waiting for memory and will start on their own. Tell the captain once in plain words, then run bin/fm-memory-queue.sh ack-notice"; then
        kv_set "$EPISODE" notice_wake 1 || true
      fi
    fi
    last=$(kv_get "$EPISODE" last_progress)
    case "$last" in ''|*[!0-9]*) last=$started ;; esac
    if [ "$(kv_get "$EPISODE" stuck_alerted)" != 1 ] && [ $((t - last)) -ge "$STUCK_SECS" ]; then
      if emit_wake "memory-queue-stuck-$episode_id-$last" \
        "check: memory-queue stuck: $waiting request(s) have waited for memory and nothing has started for $(((t - last) / 60)) minutes. Tell the captain once; bin/fm-memory-queue.sh list shows what is waiting and why"; then
        kv_set "$EPISODE" stuck_alerted 1 || true
        log_event stuck-alert - "nothing started for $((t - last))s"
      fi
    fi
  fi

  # The next request is ready and belongs to this home.
  head=$(head_entry "$t")
  if [ -n "$head" ]; then
    IFS=$'\t' read -r _ _ _ _ hk id _ _ _ file <<EOF
$head
EOF
    if [ "$hk" = "$HOME_KEY" ]; then
      if [ -z "$(ready_reason "$t")" ]; then
        offered_last=$(kv_get "$file" offered_last)
        case "$offered_last" in ''|*[!0-9]*) offered_last=0 ;; esac
        if [ $((t - offered_last)) -ge "$OFFER_SECS" ] && ! wake_key_queued "memory-queue-ready-$id"; then
          if emit_wake "memory-queue-ready-$id" \
            "check: memory-queue ready: memory has recovered and $id is next. Run bin/fm-memory-queue.sh dispatch"; then
            [ -n "$(kv_get "$file" offered_first)" ] || kv_set "$file" offered_first "$t" || true
            kv_set "$file" offered_last "$t" || true
          fi
        fi
      elif ! level_ok; then
        [ -z "$(kv_get "$file" offered_first)" ] || kv_set "$file" offered_first '' offered_last '' || true
      fi
    fi
  fi

  # Freeing memory. Only while work has waited long enough, memory is still
  # short, and this home has workers that could be stopped.
  if [ "$RECLAIM_SETTING" = on ] && ! level_ok && has_local_workers; then
    oldest=$(oldest_waiting_epoch)
    case "$oldest" in ''|*[!0-9]*) oldest=$t ;; esac
    if [ $((t - oldest)) -ge "$RECLAIM_AFTER_SECS" ]; then
      last_wake=$(kv_get "$HOME_RECORD" reclaim_wake)
      case "$last_wake" in ''|*[!0-9]*) last_wake=0 ;; esac
      interval=300
      [ "$(kv_get "$HOME_RECORD" reclaim_last_stopped)" != 0 ] || interval=1800
      if autonomous_now; then mode=autonomous; else mode=working-hours; fi
      if [ "$mode" = autonomous ]; then
        if [ $((t - last_wake)) -ge "$interval" ]; then
          if emit_wake "memory-queue-reclaim-$t" \
            "check: memory-queue reclaim: $waiting request(s) are waiting for memory and it is autonomous mode. Run bin/fm-memory-queue.sh reclaim --apply to stop idle workers that are safe to stop"; then
            kv_set "$HOME_RECORD" reclaim_wake "$t" || true
          fi
        fi
      elif [ "$(kv_get "$HOME_RECORD" reclaim_suggested)" != "$episode_id" ]; then
        if emit_wake "memory-queue-reclaim-suggest-$episode_id" \
          "check: memory-queue reclaim-suggest: $waiting request(s) are waiting for memory and it is working hours. Run bin/fm-memory-queue.sh reclaim, then ask the captain which of the listed idle workers to stop"; then
          kv_set "$HOME_RECORD" reclaim_suggested "$episode_id" || true
        fi
      fi
    fi
  fi
  return 0
}

cmd_dispatch() {
  local t head hk id file why rc=0 cwd remaining attempts
  local argv=()
  local arg
  t=$(now)
  read_status
  queue_lock 100 || die "the memory queue lock is busy; try again"
  reconcile
  if ! any_active_entries; then
    episode_close
    queue_unlock
    echo "FM_MEMORY_QUEUE_DISPATCH: result=none reason=nothing-is-waiting remaining=0"
    return 0
  fi
  episode_ensure "$t"
  head=$(head_entry "$t")
  if [ -z "$head" ]; then
    remaining=$(count_waiting)
    queue_unlock
    echo "FM_MEMORY_QUEUE_DISPATCH: result=none reason=no-request-is-startable remaining=$remaining"
    return 0
  fi
  IFS=$'\t' read -r _ _ _ _ hk id _ _ _ file <<EOF
$head
EOF
  if [ "$hk" != "$HOME_KEY" ]; then
    remaining=$(count_waiting)
    queue_unlock
    echo "The next request ($id) belongs to another firstmate home, which starts it itself." >&2
    echo "FM_MEMORY_QUEUE_DISPATCH: result=none reason=next-belongs-to-another-home remaining=$remaining"
    return 0
  fi
  why=$(ready_reason "$t")
  if [ -n "$why" ]; then
    remaining=$(count_waiting)
    queue_unlock
    echo "Not starting $id yet: $why." >&2
    echo "FM_MEMORY_QUEUE_DISPATCH: result=none task=$id reason=not-ready remaining=$remaining"
    return 0
  fi
  [ -f "${file%.entry}.argv" ] || {
    kv_set "$file" state failed last_rc missing-arguments failed_wake '' || true
    update_mirror
    queue_unlock
    die "the recorded start arguments for $id are missing; it stays queued as failed"
  }
  while IFS= read -r -d '' arg; do
    argv+=("$arg")
  done < "${file%.entry}.argv"
  [ "${#argv[@]}" -gt 0 ] || {
    kv_set "$file" state failed last_rc missing-arguments failed_wake '' || true
    update_mirror
    queue_unlock
    die "the recorded start arguments for $id are empty; it stays queued as failed"
  }
  attempts=$(kv_get "$file" attempts)
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  kv_set "$file" state dispatching claim_pid "$$" claim_started "$t" attempts "$((attempts + 1))" \
    offered_first '' offered_last '' || { queue_unlock; die "the request for $id could not be claimed"; }
  kv_set "$EPISODE" last_dispatch "$t" || true
  cwd=$(kv_get "$file" cwd)
  queue_unlock

  echo "Starting queued request $id."
  (
    if [ -n "$cwd" ] && [ -d "$cwd" ]; then cd "$cwd" || exit 1; fi
    FM_MEMORY_QUEUE_DISPATCH_TASK="$id" exec "$SPAWN_CMD" "${argv[@]}"
  ) || rc=$?

  queue_lock 300 || echo "note: the memory queue lock was busy; recording the result without it" >&2
  t=$(now)
  if [ "$rc" -eq 0 ] || [ -f "$STATE/$id.meta" ]; then
    remove_entry "$file"
    kv_set "$EPISODE" last_dispatch "$t" last_progress "$t" stuck_alerted 0 || true
    if [ "$rc" -eq 0 ]; then
      log_event started "$id" "started from the queue"
    else
      log_event handed-over "$id" "the start exited $rc after the worker was recorded; its home's recovery owns it"
    fi
  elif [ "$rc" -eq "$REFUSED_EXIT" ]; then
    kv_set "$file" state waiting claim_pid '' claim_started '' || true
    kv_set "$HOME_RECORD" clear_since '' || true
    log_event refused-again "$id" "memory was short again at start"
  else
    kv_set "$file" state failed claim_pid '' claim_started '' last_rc "$rc" failed_wake '' || true
    log_event start-failed "$id" "exit $rc"
  fi
  update_mirror
  remaining=$(count_waiting)
  any_active_entries || episode_close
  queue_unlock

  if [ "$rc" -eq 0 ]; then
    echo "FM_MEMORY_QUEUE_DISPATCH: result=started task=$id remaining=$remaining"
    return 0
  elif [ -f "$STATE/$id.meta" ]; then
    echo "The start of $id exited $rc after its worker was recorded; handle it as any incomplete start." >&2
    echo "FM_MEMORY_QUEUE_DISPATCH: result=failed task=$id reason=exit-$rc-worker-recorded remaining=$remaining"
    return 1
  elif [ "$rc" -eq "$REFUSED_EXIT" ]; then
    echo "FM_MEMORY_QUEUE_DISPATCH: result=refused task=$id reason=memory-short-again remaining=$remaining"
    return "$REFUSED_EXIT"
  fi
  echo "The queued start of $id failed (exit $rc). It stays queued as failed: fix the cause and run bin/fm-memory-queue.sh retry $id, or remove it with drop $id --reason <why>." >&2
  echo "FM_MEMORY_QUEUE_DISPATCH: result=failed task=$id reason=exit-$rc remaining=$remaining"
  return 1
}

fmt_age() {  # <seconds>
  local s=$1
  if [ "$s" -lt 60 ]; then printf '%ss' "$s"
  elif [ "$s" -lt 3600 ]; then printf '%sm' "$((s / 60))"
  else printf '%sh%sm' "$((s / 3600))" "$(((s % 3600) / 60))"; fi
}

cmd_list() {
  local t line n=0 prio enq state hk id home file where stamp sid any=0 note why stopped_at
  t=$(now)
  read_status
  if [ -n "$STATUS_TEXT" ]; then echo "$STATUS_TEXT"; else echo "FM_MEMORY_STATUS: level=unavailable"; fi
  "$SCRIPT_DIR/fm-autonomous-mode.sh" --config "$CONFIG" status 2>/dev/null || true
  line=$(entries_sorted)
  if [ -z "$line" ]; then
    echo "Nothing is waiting for memory."
  else
    echo "Waiting for memory, in start order:"
    while IFS=$'\t' read -r prio enq _ state hk id _ _ home file; do
      [ -n "$id" ] || continue
      n=$((n + 1))
      if [ "$hk" = "$HOME_KEY" ]; then where="this home"; else where="home $home"; fi
      note=
      if [ "$state" = failed ]; then note=" last-exit=$(kv_get "$file" last_rc)"
      elif ! home_fresh "$hk" "$t"; then note=" (its home is not running supervision, so it is not holding up others)"; fi
      printf '  %s. %s  state=%s  waited=%s  priority=%s  %s%s\n' "$n" "$id" "$state" "$(fmt_age $((t - enq)))" "$prio" "$where" "$note"
    done <<EOF
$line
EOF
    why=$(ready_reason "$t")
    [ -z "$why" ] || echo "Not starting yet: $why."
  fi
  for stamp in "$STATE"/*.memory-reclaim; do
    [ -f "$stamp" ] || continue
    sid=$(basename "$stamp" .memory-reclaim)
    [ -f "$STATE/$sid.meta" ] || continue
    [ "$any" -eq 1 ] || { echo "Stopped to free memory (everything kept; resume with bin/fm-control.sh <id> relaunch --note <text>):"; any=1; }
    stopped_at=$(kv_get "$stamp" stopped)
    case "$stopped_at" in ''|*[!0-9]*) stopped_at=$t ;; esac
    printf '  %s  stopped=%s ago  why-safe=%s\n' "$sid" "$(fmt_age $((t - stopped_at)))" "$(kv_get "$stamp" category)"
  done
  return 0
}

cmd_ack_notice() {
  queue_lock 100 || die "the memory queue lock is busy; try again"
  if [ -f "$EPISODE" ]; then
    kv_set "$EPISODE" notice_acked 1 || die "the acknowledgement could not be recorded"
    log_event notice-acknowledged - "the captain was told"
    echo "Recorded: the captain has been told that work is waiting for memory."
  else
    echo "Nothing is waiting for memory, so no message was owed."
  fi
  queue_unlock
}

own_entry_or_die() {  # <id>
  valid_id "$1" || die "'$1' is not a task id" 2
  local file
  file=$(entry_path "$HOME_KEY" "$1")
  [ -f "$file" ] || die "this home has no queued request '$1' (bin/fm-memory-queue.sh list shows the queue)"
  printf '%s\n' "$file"
}

cmd_prioritize() {
  local id=${1:-} n=${2:-} file
  case "$n" in ''|*[!0-9]*) die "prioritize: <n> must be a whole number from 0 to 999" 2 ;; esac
  [ "${#n}" -le 3 ] || die "prioritize: <n> must be a whole number from 0 to 999" 2
  queue_lock 100 || die "the memory queue lock is busy; try again"
  file=$(own_entry_or_die "$id") || exit $?
  kv_set "$file" priority "$((10#$n))" || die "the priority could not be recorded"
  log_event prioritized "$id" "priority $((10#$n))"
  queue_unlock
  echo "Set $id to priority $((10#$n)); lower numbers start first."
}

cmd_retry() {
  local id=${1:-} file
  queue_lock 100 || die "the memory queue lock is busy; try again"
  file=$(own_entry_or_die "$id") || exit $?
  [ "$(kv_get "$file" state)" = failed ] || { queue_unlock; echo "$id is not marked failed; nothing to retry."; return 0; }
  kv_set "$file" state waiting claim_pid '' claim_started '' failed_wake '' last_rc '' || die "the retry could not be recorded"
  update_mirror
  log_event retried "$id" "returned to waiting"
  queue_unlock
  echo "$id is waiting again and will start in its turn."
}

cmd_drop() {
  local id=${1:-} reason='' other='' key file
  [ $# -gt 0 ] && shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) [ $# -ge 2 ] || die "--reason requires a value" 2; reason=$2; shift 2 ;;
      --home) [ $# -ge 2 ] || die "--home requires a value" 2; other=$2; shift 2 ;;
      *) die "drop: unknown argument: $1" 2 ;;
    esac
  done
  valid_id "$id" || die "drop: a task id is required" 2
  [ -n "$reason" ] || die "drop: --reason is required, because a dropped request will never start" 2
  key=$HOME_KEY
  if [ -n "$other" ]; then
    [ -d "$other" ] && other=$(cd "$other" && pwd -P)
    key=$(home_key_of "$other")
  fi
  queue_lock 100 || die "the memory queue lock is busy; try again"
  file=$(entry_path "$key" "$id")
  [ -f "$file" ] || die "there is no queued request '$id' for that home (bin/fm-memory-queue.sh list shows the queue)"
  [ "$(kv_get "$file" state)" != dispatching ] || ! pid_alive "$(kv_get "$file" claim_pid)" \
    || die "$id is being started right now; it cannot be dropped mid-start"
  remove_entry "$file"
  log_event dropped "$id" "$reason"
  update_mirror
  any_active_entries || episode_close
  queue_unlock
  echo "Dropped $id from the memory queue: $reason"
}

# --- reclaim ----------------------------------------------------------------

file_mtime() {
  if [ "$_FM_UNAME" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

idle_age() {  # <id> <now>
  local newest=0 f m
  for f in "$STATE/$1.meta" "$STATE/$1.status" "$STATE/$1.turn-ended"; do
    [ -e "$f" ] || continue
    m=$(file_mtime "$f")
    case "$m" in ''|*[!0-9]*) continue ;; esac
    [ "$m" -le "$newest" ] || newest=$m
  done
  [ "$newest" -gt 0 ] || { printf '0\n'; return 0; }
  [ "$2" -ge "$newest" ] && printf '%s\n' $(($2 - newest)) || printf '0\n'
}

# classify_worker <id>: prints "eligible<TAB><category><TAB><decision keys>" or
# "skip<TAB><reason>". Every check that can refuse runs before the control
# plane is asked, and the control plane has the final word on idleness.
classify_worker() {
  local id=$1 meta="$STATE/$1.meta" kind wt crew cstate csource category open keys mode probe prc=0
  kind=$(kv_get "$meta" kind)
  [ -n "$kind" ] || kind=ship
  wt=$(kv_get "$meta" worktree)
  [ -n "$wt" ] && [ -d "$wt" ] || { printf 'skip\tits local copy is missing\n'; return 0; }
  crew=$(fm_run_timed 30 "$CREW_STATE_CMD" "$id" 2>/dev/null) || crew=
  cstate=$(printf '%s\n' "$crew" | sed -n 's/^state: \([a-z-]*\).*/\1/p' | head -1)
  csource=$(printf '%s\n' "$crew" | sed -n 's/.*source: \([a-z-]*\).*/\1/p' | head -1)
  case "$cstate" in
    done) category=finished ;;
    parked|blocked)
      [ "$csource" != run-step ] || { printf 'skip\tits validation run is waiting on an answer, which a fresh agent cannot take over\n'; return 0; }
      # shellcheck source=bin/fm-classify-lib.sh
      . "$SCRIPT_DIR/fm-classify-lib.sh"
      open=$(status_open_decisions "$STATE/$id.status" 2>/dev/null) || open=
      keys=$(printf '%s\n' "$open" | awk -F '\t' 'NF >= 2 && $1 != "" { printf "%s%s", (n++ ? "," : ""), $1 }')
      [ -n "$keys" ] || { printf 'skip\tit is %s with no open keyed decision record to resume from\n' "$cstate"; return 0; }
      category='waiting-on-decision' ;;
    '') printf 'skip\tits current state could not be read\n'; return 0 ;;
    *) printf 'skip\tit is %s, not finished or waiting on a decision\n' "$cstate"; return 0 ;;
  esac
  [ -f "$DATA/$id/brief.md" ] || { printf 'skip\tits brief is missing, so it could not be brought back\n'; return 0; }
  if [ "$kind" = scout ] && [ "$category" = finished ]; then
    [ -s "$DATA/$id/report.md" ] || { printf 'skip\tit has not written its report\n'; return 0; }
  else
    if ! git -C "$wt" rev-parse --git-dir >/dev/null 2>&1; then
      printf 'skip\tits local copy could not be inspected\n'; return 0
    fi
    if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null | head -1)" ]; then
      printf 'skip\tit has uncommitted changes\n'; return 0
    fi
    if [ "$category" = finished ]; then
      mode=$(kv_get "$meta" mode)
      if [ "$mode" != local-only ] && [ -z "$(git -C "$wt" branch -r --contains HEAD 2>/dev/null | head -1)" ]; then
        printf 'skip\tits commits are not pushed\n'; return 0
      fi
    fi
  fi
  probe=$("$CONTROL_CMD" "$id" exit --if-idle --dry-run 2>/dev/null) || prc=$?
  case "$prc:$probe" in
    0:would-stop*) printf 'eligible\t%s\t%s\n' "$category" "${keys:-}" ;;
    0:already-stopped*) printf 'skip\tits agent is not running, so there is nothing to free\n' ;;
    3:*) printf 'skip\tit may be working (its activity does not read idle)\n' ;;
    *) printf 'skip\tits agent could not be checked safely\n' ;;
  esac
}

cmd_reclaim() {
  local apply=0 approved=0 t meta id kind verdict detail keys age mode stopped=0 limit n=0 out rc err errf
  local wanted=() eligible=() line found
  while [ $# -gt 0 ]; do
    case "$1" in
      --apply) apply=1; shift ;;
      --captain-approved) approved=1; shift ;;
      --task) [ $# -ge 2 ] || die "--task requires a value" 2; valid_id "$2" || die "'$2' is not a task id" 2; wanted+=("$2"); shift 2 ;;
      *) die "reclaim: unknown argument: $1" 2 ;;
    esac
  done
  [ "$approved" -eq 0 ] || [ "$apply" -eq 1 ] || die "--captain-approved is valid only with --apply" 2
  t=$(now)
  read_status
  if autonomous_now; then mode=autonomous; else mode=working-hours; fi
  if [ "$apply" -eq 1 ]; then
    # shellcheck source=bin/fm-gate-refuse-lib.sh
    . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
    fm_refuse_if_gate_agent
    if [ "$mode" != autonomous ] && [ "$approved" -eq 0 ]; then
      echo "Refused: it is working hours, so workers are stopped only on the captain's word. Run bin/fm-memory-queue.sh reclaim to list the candidates, ask the captain which to stop, then re-run with --apply --captain-approved --task <id> for each one named." >&2
      exit 4
    fi
    if [ "$approved" -eq 1 ] && [ "${#wanted[@]}" -eq 0 ]; then
      die "--captain-approved needs --task <id> for each worker the captain named" 2
    fi
  fi

  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    id=$(basename "$meta" .meta)
    valid_id "$id" || continue
    kind=$(kv_get "$meta" kind)
    [ "$kind" != secondmate ] || continue
    [ -z "$(kv_get "$meta" remote_host)" ] || continue
    if [ "${#wanted[@]}" -gt 0 ]; then
      found=0
      for line in "${wanted[@]}"; do [ "$line" = "$id" ] && found=1; done
      [ "$found" -eq 1 ] || continue
    fi
    verdict=$(classify_worker "$id")
    IFS=$'\t' read -r verdict detail keys <<EOF
$verdict
EOF
    if [ "$verdict" = eligible ]; then
      age=$(idle_age "$id" "$t")
      eligible+=("$(printf '%012d\t%s\t%s\t%s' "$age" "$id" "$detail" "$keys")")
      [ ! -f "$STATE/$id.memory-reclaim" ] || rm -f "$STATE/$id.memory-reclaim"
    else
      printf 'skip %s: %s\n' "$id" "${detail:-it could not be checked}"
    fi
  done
  for line in ${wanted[@]+"${wanted[@]}"}; do
    [ -f "$STATE/$line.meta" ] || printf 'skip %s: this home has no such worker\n' "$line"
  done

  if [ "${#eligible[@]}" -eq 0 ]; then
    echo "No worker is safe to stop right now."
    [ "$apply" -eq 0 ] || kv_set "$HOME_RECORD" reclaim_last_stopped 0 2>/dev/null || true
    echo "FM_MEMORY_RECLAIM: mode=$mode applied=$apply stopped=0 eligible=0"
    return 0
  fi
  limit=$RECLAIM_BATCH
  [ "${#wanted[@]}" -eq 0 ] || limit=${#wanted[@]}
  while IFS=$'\t' read -r age id detail keys; do
    [ -n "$id" ] || continue
    age=$((10#$age))
    if [ "$apply" -eq 0 ]; then
      printf 'safe-to-stop %s: %s, idle for %s\n' "$id" "$detail" "$(fmt_age "$age")"
      continue
    fi
    n=$((n + 1))
    if [ "$n" -gt "$limit" ]; then
      printf 'left-running %s: %s, idle for %s (one run stops at most %s)\n' "$id" "$detail" "$(fmt_age "$age")" "$limit"
      continue
    fi
    rc=0
    errf=$(mktemp "${TMPDIR:-/tmp}/fm-memory-reclaim.XXXXXX") || errf=/dev/null
    out=$("$CONTROL_CMD" "$id" exit --if-idle 2>"$errf") || rc=$?
    err=$(cat "$errf" 2>/dev/null || true)
    [ "$errf" = /dev/null ] || rm -f "$errf"
    case "$rc:$out" in
      0:stopped*)
        kv_set "$STATE/$id.memory-reclaim" schema fm-memory-reclaim.v1 id "$id" stopped "$(now)" \
          category "$detail" mode "$mode" decision_keys "$keys" || true
        log_event reclaimed "$id" "$detail, idle for ${age}s, $mode mode"
        stopped=$((stopped + 1))
        printf 'stopped %s: %s. Everything is kept; resume with bin/fm-control.sh %s relaunch --note <text>\n' "$id" "$detail" "$id"
        ;;
      0:already-stopped*) printf 'skip %s: its agent had already stopped\n' "$id" ;;
      3:*) printf 'skip %s: it started working again, so it was left alone\n' "$id" ;;
      *) printf 'skip %s: it could not be stopped safely (%s)\n' "$id" "$(clean "${out:+$out }$err")" ;;
    esac
  done <<EOF
$(printf '%s\n' "${eligible[@]}" | sort -r)
EOF
  [ "$apply" -eq 0 ] || kv_set "$HOME_RECORD" reclaim_last_stopped "$stopped" 2>/dev/null || true
  echo "FM_MEMORY_RECLAIM: mode=$mode applied=$apply stopped=$stopped eligible=${#eligible[@]}"
}

case "$VERB" in
  enqueue) cmd_enqueue "$@" ;;
  should-wait) cmd_should_wait "$@" ;;
  tick) cmd_tick "$@" ;;
  dispatch)
    # shellcheck source=bin/fm-gate-refuse-lib.sh
    . "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
    fm_refuse_if_gate_agent
    cmd_dispatch "$@" ;;
  list) cmd_list "$@" ;;
  ack-notice) cmd_ack_notice "$@" ;;
  prioritize) cmd_prioritize "$@" ;;
  retry) cmd_retry "$@" ;;
  drop) cmd_drop "$@" ;;
  reclaim) cmd_reclaim "$@" ;;
  *) echo "fm-memory-queue: unknown verb '$VERB'" >&2; usage >&2; exit 2 ;;
esac
