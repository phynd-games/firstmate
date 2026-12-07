#!/usr/bin/env bash
# Refuse to start a NEW worker while this Mac is short on memory, and report
# the current memory level to the memory queue.
# Usage: fm-memory-gate.sh --task <id> [--config <dir>] [--skip]
#        fm-memory-gate.sh --status [--config <dir>]
#        fm-memory-gate.sh --reserve --task <id> [--config <dir>]
#        fm-memory-gate.sh --sample [--config <dir>]
#   The --task form is called by bin/fm-spawn.sh for fresh ship and scout spawns
#   only, before any backlog transition, worktree, lock, or endpoint exists.
#   --relaunch, recovery relaunch, secondmate spawns, and scout promotion never
#   call it. It reads and decides; it writes nothing.
#   The --status form is called by bin/fm-memory-queue.sh. It applies the same
#   readings and the same rule, never refuses, and prints one line (below).
#   The --reserve form is called by bin/fm-spawn.sh once a start has been let
#   through, and records that start in the admission record (below).
#   The --sample form is called by bin/fm-memory-queue.sh from the watcher's
#   poll loop, and appends one line to the sample record (below).
#   None of the forms changes a setting or stops anything, and each is a
#   handful of sysctl, vm_stat, and df reads with no waiting and no lock.
#   docs/memory-queue.md owns the design and its reasoning;
#   docs/configuration.md "Memory gate" owns the file format, every key, and
#   the defaults; this header owns the mechanics.
#
# Two rules, chosen by `policy` in the local, gitignored config/memory-gate:
#
# policy=headroom (the default). macOS only. Every reading is optional: one
#   that cannot be taken contributes nothing, and a start is never refused for
#   a missing reading.
#   refuse when any of these holds
#     pressure   sysctl kern.memorystatus_vm_pressure_level reads warn or
#                critical (1 normal, 2 warn, 4 critical).
#     squeeze    the kernel pushed memory out to disk for lack of RAM within
#                the last pressure-latch-secs. Two kernel counters say so:
#                sysctl vm.compressor.swapper.wakeups.swap_threshold_exceeded
#                rose between two readings at most 90 s apart, or
#                sysctl vm.compressor.swapper.swapouts_pressure grew by more
#                than swapout-refuse-ram-percent-per-min of physical RAM
#                within 60 s. The earlier readings come from the sample record.
#     headroom   the projected uncompressed share is below
#                headroom-refuse-percent. From vm_stat: uncompressed = free +
#                active + inactive + speculative pages, compressed = pages
#                occupied by the compressor, and
#                  projected = (uncompressed - 1.25 * worker-budget-gb *
#                               (1 + settling)) / (uncompressed + compressed)
#                where settling is the number of starts in the admission
#                record that are younger than settle-secs.
#     capacity   compressor segments in use (sysctl
#                vm.compressor.segment.total over vm.compressor.segment.limit)
#                are at or above compressor-space-refuse-percent, or free space
#                on the swap volume (df /System/Volumes/VM) is below
#                disk-free-min-gb.
#     swap       swap used (sysctl vm.swapusage) is above a swap ceiling. There
#                is a ceiling only when config/memory-gate sets swap-limit-gb
#                or swap-limit-ram-percent.
#   tight when none of those holds and the projected share is below
#     headroom-resume-percent, or compressor segments are within 20 points of
#     their refusal figure, or swap is above resume-percent of a set ceiling.
#   clear otherwise.
#
# policy=swap. The earlier rule, unchanged: refuse on warn or critical
#   pressure, or when swap used is above the swap limit. The limit is 40
#   percent of physical RAM (hw.memsize) by default, never below 4 GB, and a
#   fixed 20 GB when physical RAM cannot be read. tight is swap above
#   resume-percent of the limit (85 by default). This rule reads only those
#   two values and uses neither record.
#
# Records. Both live in the machine-wide directory bin/fm-memory-queue.sh owns
# (its header owns the layout and the default path; FM_MEMORY_QUEUE_ROOT
# overrides it), and only policy=headroom on macOS writes the samples and
# admissions records:
#   samples       one line per --sample, space-separated:
#                   <epoch> <crossings> <swapouts-mb> <uncompressed-mb> <compressed-mb>
#                 with `-` for a reading that could not be taken. Lines older
#                 than sample-keep-days are dropped about once a day.
#   sample-stamp  the epoch of the newest sample, so the caller can decide
#                 cheaply whether another is due. bin/fm-memory-queue.sh also
#                 writes it after every attempt, under any rule.
#   admissions    one line per start let through, tab-separated:
#                   <epoch> <home> <task>
#                 rewritten on each --reserve to hold only starts younger than
#                 settle-secs, one per home and task. A start does not count
#                 itself. The line is written when the check lets a start
#                 through, so a start that then fails for another reason still
#                 counts until it is settle-secs old; retrying the same task
#                 replaces its own line instead of adding one.
#   Writes take no lock: a sample line is one short append, and two homes that
#   reserve in the same instant can lose one of the two lines, which only
#   makes the next reading count one fewer settling start.
#
# Exit codes:
#   0   start may proceed (healthy, skipped, switched off, non-macOS, or a
#       reading could not be taken - each non-healthy proceed prints one note
#       line on stderr); --status, --reserve, and --sample always exit 0
#   75  refused: the readings trip the gate (FM_MEMORY_GATE_REFUSED_EXIT)
#   2   usage error
#
# On refusal stderr carries a one-paragraph plain message and then exactly one
# machine-readable line, stable for callers that surface the refusal elsewhere:
#   FM_SPAWN_MEMORY_REFUSED: task=<id> swap_used_gb=<n|unknown> limit_gb=<n|none> pressure=<normal|warn|critical|unknown> reason=<pressure|squeeze|headroom|capacity|swap> avail_ratio=<n|unknown>
# reason is the first rule that refused, in the order listed above; the plain
# message names every rule that did. Gigabyte figures use one decimal place, or
# none for a whole number of GB. limit_gb is `none` when no swap ceiling is set.
#
# --status prints exactly one line on stdout and nothing on stderr:
#   FM_MEMORY_STATUS: level=<clear|tight|refuse|off|unavailable> swap_used_gb=<n|unknown> limit_gb=<n|none|unknown> resume_gb=<n|none|unknown> pressure=<normal|warn|critical|unknown> queue=<on|off> dwell_secs=<n> spacing_secs=<n> stuck_secs=<n> reclaim=<on|off> reclaim_after_secs=<n> reclaim_batch=<n> policy=<headroom|swap> reason=<none|pressure|squeeze|headroom|capacity|swap> avail_ratio=<n|unknown> projected_ratio=<n|unknown> budget_gb=<n> settling=<n> squeeze_age_secs=<n|none|unknown> seg_percent=<n|unknown> disk_free_gb=<n|unknown>
#   level  refuse       the readings trip the gate; a start would be refused
#          tight        a start would pass, but waiting work stays waiting
#          clear        nothing above holds
#          off          the check is switched off (enabled=off)
#          unavailable  not macOS, or no reading could be taken
#   reason            the first rule behind a refuse or tight level
#   avail_ratio       uncompressed / (uncompressed + compressed), two decimals
#                     rounded down
#   projected_ratio   the same after one more worker and every settling start
#   squeeze_age_secs  seconds since the last squeeze; `none` when the counters
#                     were compared and did not move; `unknown` when there was
#                     nothing recent to compare them with
#   The queue, dwell, spacing, stuck, and reclaim fields are the resolved queue
#   settings from the same file, so config/memory-gate has exactly one parser.
#   Fields are read by name; new ones are appended.
#
# Override: --skip (bin/fm-spawn.sh spells it --skip-memory-check) starts the
#   worker without reading anything.
#
# Environment:
#   FM_HOME               names the home in the admission record
#   FM_MEMORY_QUEUE_ROOT  the machine-wide directory holding the records
# Test injection (read only when set; tests use these so no real squeeze is
# needed, and nothing else in firstmate sets them). Each accepts "unreadable":
#   FM_MEMORY_GATE_TEST_OS              replaces `uname -s`
#   FM_MEMORY_GATE_TEST_NOW             the current time as whole epoch seconds
#   FM_MEMORY_GATE_TEST_SWAP_USED_MB    swap used in MB
#   FM_MEMORY_GATE_TEST_PRESSURE        normal|warn|critical
#   FM_MEMORY_GATE_TEST_MEMSIZE_BYTES   physical RAM in bytes
#   FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB uncompressed memory in MB; set together
#   FM_MEMORY_GATE_TEST_COMPRESSOR_MB   with compressed memory in MB
#   FM_MEMORY_GATE_TEST_SWAP_CROSSINGS  the swap-threshold crossings counter
#   FM_MEMORY_GATE_TEST_SWAPOUT_MB      the pressure swap-out counter in MB
#   FM_MEMORY_GATE_TEST_SEG_PERCENT     compressor segments in use, percent
#   FM_MEMORY_GATE_TEST_DISK_FREE_MB    free space on the swap volume in MB
set -eu

FM_MEMORY_GATE_REFUSED_EXIT=75
# policy=swap built-in limit: DEFAULT_RAM_PERCENT of physical RAM, never below
# DEFAULT_FLOOR_GB, and FALLBACK_LIMIT_GB when physical RAM cannot be read.
DEFAULT_RAM_PERCENT=40
DEFAULT_FLOOR_GB=4
FALLBACK_LIMIT_GB=20
# policy=headroom constants that are not settings.
RESERVE_FACTOR=1.25       # room one worker budget needs once the compressor has grown to make it
SAMPLE_FRESH_SECS=90      # two counter readings further apart than this are not compared
SWAPOUT_WINDOW_SECS=60    # the swap-out burst is measured over this long
TIGHT_SEG_MARGIN=20       # tight begins this many points below the compressor refusal figure
DISK_FLOOR_GB=10          # default swap-volume floor: the larger of this and
DISK_RAM_PERCENT=20       # this share of physical RAM

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

TASK=
CONFIG_DIR=
SKIP=0
MODE=run
set_mode() {
  [ "$MODE" = run ] || { echo "error: --status, --reserve, and --sample cannot be combined" >&2; exit 2; }
  MODE=$1
}
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --task) [ $# -ge 2 ] || { echo "error: --task requires a value" >&2; exit 2; }; TASK=$2; shift 2 ;;
    --config) [ $# -ge 2 ] || { echo "error: --config requires a value" >&2; exit 2; }; CONFIG_DIR=$2; shift 2 ;;
    --skip) SKIP=1; shift ;;
    --status) set_mode status; shift ;;
    --reserve) set_mode reserve; shift ;;
    --sample) set_mode sample; shift ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done
case "$MODE" in
  status|sample)
    [ -z "$TASK" ] && [ "$SKIP" -eq 0 ] || { echo "error: --$MODE takes only --config" >&2; exit 2; } ;;
  reserve)
    [ -n "$TASK" ] || { echo "error: --task is required" >&2; exit 2; }
    [ "$SKIP" -eq 0 ] || { echo "error: --reserve takes only --task and --config" >&2; exit 2; } ;;
  *)
    [ -n "$TASK" ] || { echo "error: --task is required" >&2; exit 2; } ;;
esac

# Only the --task form speaks on stderr: the others run unattended, and the one
# status line already names an unreadable value.
note() { [ "$MODE" != run ] || echo "note: memory check $1; starting anyway" >&2; }
config_note() { [ "$MODE" != run ] || echo "note: $1" >&2; }

if [ "$SKIP" -eq 1 ]; then
  echo "note: memory check skipped (--skip-memory-check)" >&2
  exit 0
fi

# Local setting: key=value lines in config/memory-gate; blank lines and #
# comments are ignored. A malformed line is reported and ignored so a typo
# never blocks a start or silently turns the check off.
ENABLED=1
POLICY=headroom
LIMIT_GB=
RAM_PERCENT=
RESUME_PERCENT=85
QUEUE=on
DWELL_SECS=120
SPACING_SECS=90
STUCK_SECS=3600
RECLAIM=on
RECLAIM_AFTER_SECS=300
RECLAIM_BATCH=2
BUDGET_GB=2
HEADROOM_REFUSE_PERCENT=55
HEADROOM_RESUME_PERCENT=65
SETTLE_SECS=180
LATCH_SECS=180
SWAPOUT_RAM_PERCENT=0.25
SEG_REFUSE_PERCENT=80
DISK_MIN_GB=
KEEP_DAYS=14

is_positive_number() {
  printf '%s' "$1" | grep -Eq '^[0-9]+(\.[0-9]+)?$' && [ "$(awk -v v="$1" 'BEGIN{print (v>0)}')" = 1 ]
}
is_whole_number() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 9 ]
}
# is_count: a kernel counter or a size, any number of digits.
is_count() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}

if [ -n "$CONFIG_DIR" ] && [ -f "$CONFIG_DIR/memory-gate" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [ -n "$line" ] || continue
    key=${line%%=*}
    val=${line#*=}
    case "$key=$val" in
      enabled=off) ENABLED=0 ;;
      enabled=on) ENABLED=1 ;;
      policy=headroom|policy=swap) POLICY=$val ;;
      swap-limit-gb=*)
        if is_positive_number "$val"; then LIMIT_GB=$val
        else config_note "ignoring invalid swap-limit-gb in config/memory-gate"; fi ;;
      swap-limit-ram-percent=*)
        if is_positive_number "$val"; then RAM_PERCENT=$val
        else config_note "ignoring invalid swap-limit-ram-percent in config/memory-gate"; fi ;;
      resume-percent=*)
        if is_whole_number "$val" && [ "$val" -ge 1 ] && [ "$val" -le 100 ]; then RESUME_PERCENT=$val
        else config_note "ignoring invalid resume-percent in config/memory-gate"; fi ;;
      queue=on|queue=off) QUEUE=$val ;;
      resume-dwell-secs=*)
        if is_whole_number "$val"; then DWELL_SECS=$val
        else config_note "ignoring invalid resume-dwell-secs in config/memory-gate"; fi ;;
      dispatch-spacing-secs=*)
        if is_whole_number "$val"; then SPACING_SECS=$val
        else config_note "ignoring invalid dispatch-spacing-secs in config/memory-gate"; fi ;;
      stuck-alert-secs=*)
        if is_whole_number "$val" && [ "$val" -ge 1 ]; then STUCK_SECS=$val
        else config_note "ignoring invalid stuck-alert-secs in config/memory-gate"; fi ;;
      reclaim=on|reclaim=off) RECLAIM=$val ;;
      reclaim-after-secs=*)
        if is_whole_number "$val"; then RECLAIM_AFTER_SECS=$val
        else config_note "ignoring invalid reclaim-after-secs in config/memory-gate"; fi ;;
      reclaim-batch=*)
        if is_whole_number "$val" && [ "$val" -ge 1 ]; then RECLAIM_BATCH=$val
        else config_note "ignoring invalid reclaim-batch in config/memory-gate"; fi ;;
      worker-budget-gb=*)
        if is_positive_number "$val"; then BUDGET_GB=$val
        else config_note "ignoring invalid worker-budget-gb in config/memory-gate"; fi ;;
      headroom-refuse-percent=*)
        if is_whole_number "$val" && [ "$val" -ge 1 ] && [ "$val" -le 99 ]; then HEADROOM_REFUSE_PERCENT=$val
        else config_note "ignoring invalid headroom-refuse-percent in config/memory-gate"; fi ;;
      headroom-resume-percent=*)
        if is_whole_number "$val" && [ "$val" -ge 1 ] && [ "$val" -le 100 ]; then HEADROOM_RESUME_PERCENT=$val
        else config_note "ignoring invalid headroom-resume-percent in config/memory-gate"; fi ;;
      settle-secs=*)
        if is_whole_number "$val"; then SETTLE_SECS=$val
        else config_note "ignoring invalid settle-secs in config/memory-gate"; fi ;;
      pressure-latch-secs=*)
        if is_whole_number "$val"; then LATCH_SECS=$val
        else config_note "ignoring invalid pressure-latch-secs in config/memory-gate"; fi ;;
      swapout-refuse-ram-percent-per-min=*)
        if is_positive_number "$val"; then SWAPOUT_RAM_PERCENT=$val
        else config_note "ignoring invalid swapout-refuse-ram-percent-per-min in config/memory-gate"; fi ;;
      compressor-space-refuse-percent=*)
        if is_whole_number "$val" && [ "$val" -ge 1 ] && [ "$val" -le 100 ]; then SEG_REFUSE_PERCENT=$val
        else config_note "ignoring invalid compressor-space-refuse-percent in config/memory-gate"; fi ;;
      disk-free-min-gb=*)
        if is_positive_number "$val"; then DISK_MIN_GB=$val
        else config_note "ignoring invalid disk-free-min-gb in config/memory-gate"; fi ;;
      sample-keep-days=*)
        if is_whole_number "$val" && [ "$val" -ge 1 ]; then KEEP_DAYS=$val
        else config_note "ignoring invalid sample-keep-days in config/memory-gate"; fi ;;
      *) config_note "ignoring unrecognized line in config/memory-gate: $key" ;;
    esac
  done < "$CONFIG_DIR/memory-gate"
fi
# Waiting work must never resume below the figure that refuses a start.
if [ "$HEADROOM_RESUME_PERCENT" -lt "$HEADROOM_REFUSE_PERCENT" ]; then
  config_note "headroom-resume-percent is below headroom-refuse-percent in config/memory-gate, so $HEADROOM_REFUSE_PERCENT is used for both"
  HEADROOM_RESUME_PERCENT=$HEADROOM_REFUSE_PERCENT
fi

# fmt_gb <number>: one decimal place, or none for a whole number.
fmt_gb() {
  awk -v v="$1" 'BEGIN { r = sprintf("%.1f", v); sub(/\.0$/, "", r); print r }'
}

# The status fields. Each keeps its "not read" value until a reading sets it.
S_SWAP=unknown
S_LIMIT=unknown
S_RESUME=unknown
S_PRESSURE=unknown
S_REASON=none
S_AVAIL=unknown
S_PROJECTED=unknown
S_SETTLING=0
S_SQUEEZE=unknown
S_SEG=unknown
S_DISK=unknown

status_line() {  # <level>
  printf 'FM_MEMORY_STATUS: level=%s swap_used_gb=%s limit_gb=%s resume_gb=%s pressure=%s queue=%s dwell_secs=%s spacing_secs=%s stuck_secs=%s reclaim=%s reclaim_after_secs=%s reclaim_batch=%s policy=%s reason=%s avail_ratio=%s projected_ratio=%s budget_gb=%s settling=%s squeeze_age_secs=%s seg_percent=%s disk_free_gb=%s\n' \
    "$1" "$S_SWAP" "$S_LIMIT" "$S_RESUME" "$S_PRESSURE" "$QUEUE" "$DWELL_SECS" "$SPACING_SECS" "$STUCK_SECS" \
    "$RECLAIM" "$RECLAIM_AFTER_SECS" "$RECLAIM_BATCH" "$POLICY" "$S_REASON" "$S_AVAIL" "$S_PROJECTED" \
    "$(fmt_gb "$BUDGET_GB")" "$S_SETTLING" "$S_SQUEEZE" "$S_SEG" "$S_DISK"
}

if [ "$ENABLED" -ne 1 ]; then
  [ "$MODE" != status ] || status_line off
  exit 0
fi

OS=${FM_MEMORY_GATE_TEST_OS:-$(uname -s 2>/dev/null || true)}
if [ "$OS" != Darwin ]; then
  note "unavailable on ${OS:-this OS} (macOS only)"
  [ "$MODE" != status ] || status_line unavailable
  exit 0
fi

# --- readers: each prints its value, or fails ---------------------------------

now() {
  case "${FM_MEMORY_GATE_TEST_NOW:-}" in
    ''|*[!0-9]*) date +%s ;;
    *) printf '%s\n' "$FM_MEMORY_GATE_TEST_NOW" ;;
  esac
}

# read_swap_used_mb: prints swap used in MB, or fails.
read_swap_used_mb() {
  if [ -n "${FM_MEMORY_GATE_TEST_SWAP_USED_MB+x}" ]; then
    case "$FM_MEMORY_GATE_TEST_SWAP_USED_MB" in
      unreadable) return 1 ;;
      *) printf '%s\n' "$FM_MEMORY_GATE_TEST_SWAP_USED_MB"; return 0 ;;
    esac
  fi
  local raw
  raw=$(sysctl -n vm.swapusage 2>/dev/null) || return 1
  # "total = 2048.00M  used = 1024.50M  free = 1023.50M  (encrypted)"
  printf '%s\n' "$raw" | awk '
    { for (i = 1; i < NF; i++) if ($i == "used" && $(i + 1) == "=") {
        v = $(i + 2); u = substr(v, length(v)); n = substr(v, 1, length(v) - 1)
        if (n !~ /^[0-9]+(\.[0-9]+)?$/) exit 1
        if (u == "K") n = n / 1024; else if (u == "G") n = n * 1024; else if (u != "M") exit 1
        printf "%.2f\n", n; found = 1; exit 0 } }
    END { if (!found) exit 1 }'
}

# read_pressure: prints normal|warn|critical, or fails.
read_pressure() {
  local level
  if [ -n "${FM_MEMORY_GATE_TEST_PRESSURE+x}" ]; then
    case "$FM_MEMORY_GATE_TEST_PRESSURE" in
      normal|warn|critical) printf '%s\n' "$FM_MEMORY_GATE_TEST_PRESSURE"; return 0 ;;
      *) return 1 ;;
    esac
  fi
  level=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null) || return 1
  case "$level" in
    1) echo normal ;;
    2) echo warn ;;
    4) echo critical ;;
    *) return 1 ;;
  esac
}

read_memsize_bytes() {
  if [ -n "${FM_MEMORY_GATE_TEST_MEMSIZE_BYTES+x}" ]; then
    case "$FM_MEMORY_GATE_TEST_MEMSIZE_BYTES" in
      unreadable) return 1 ;;
      *) printf '%s\n' "$FM_MEMORY_GATE_TEST_MEMSIZE_BYTES"; return 0 ;;
    esac
  fi
  sysctl -n hw.memsize 2>/dev/null
}

# read_vm_mb: prints "<uncompressed-mb> <compressed-mb>", or fails.
read_vm_mb() {
  if [ -n "${FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB+x}" ] || [ -n "${FM_MEMORY_GATE_TEST_COMPRESSOR_MB+x}" ]; then
    is_count "${FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB:-}" || return 1
    is_count "${FM_MEMORY_GATE_TEST_COMPRESSOR_MB:-}" || return 1
    printf '%s %s\n' "$FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB" "$FM_MEMORY_GATE_TEST_COMPRESSOR_MB"
    return 0
  fi
  # "Mach Virtual Memory Statistics: (page size of 16384 bytes)"
  # "Pages free:                               12345."
  vm_stat 2>/dev/null | awk '
    /page size of [0-9]+ bytes/ { for (i = 1; i < NF; i++) if ($i == "of") ps = $(i + 1) }
    /^Pages (free|active|inactive|speculative):/ { v = $NF; sub(/\.$/, "", v); if (v !~ /^[0-9]+$/) bad = 1; nc += v; seen++ }
    /^Pages occupied by compressor:/ { v = $NF; sub(/\.$/, "", v); if (v !~ /^[0-9]+$/) bad = 1; c = v; cseen = 1 }
    END { if (bad || ps + 0 <= 0 || seen != 4 || !cseen) exit 1
          printf "%d %d\n", nc * ps / 1048576, c * ps / 1048576 }'
}

# read_crossings: the kernel's count of swap-threshold crossings.
read_crossings() {
  local v
  if [ -n "${FM_MEMORY_GATE_TEST_SWAP_CROSSINGS+x}" ]; then
    v=$FM_MEMORY_GATE_TEST_SWAP_CROSSINGS
  else
    v=$(sysctl -n vm.compressor.swapper.wakeups.swap_threshold_exceeded 2>/dev/null) || return 1
  fi
  is_count "$v" || return 1
  printf '%s\n' "$v"
}

# read_swapout_mb: memory the kernel has swapped out under pressure, in MB.
read_swapout_mb() {
  local pages size
  if [ -n "${FM_MEMORY_GATE_TEST_SWAPOUT_MB+x}" ]; then
    is_count "$FM_MEMORY_GATE_TEST_SWAPOUT_MB" || return 1
    printf '%s\n' "$FM_MEMORY_GATE_TEST_SWAPOUT_MB"
    return 0
  fi
  pages=$(sysctl -n vm.compressor.swapper.swapouts_pressure 2>/dev/null) || return 1
  size=$(sysctl -n hw.pagesize 2>/dev/null) || return 1
  is_count "$pages" && is_count "$size" || return 1
  awk -v p="$pages" -v s="$size" 'BEGIN { printf "%d\n", p * s / 1048576 }'
}

# read_seg_percent: compressor segments in use, as a whole percent of the limit.
read_seg_percent() {
  local total limit
  if [ -n "${FM_MEMORY_GATE_TEST_SEG_PERCENT+x}" ]; then
    is_count "$FM_MEMORY_GATE_TEST_SEG_PERCENT" || return 1
    printf '%s\n' "$FM_MEMORY_GATE_TEST_SEG_PERCENT"
    return 0
  fi
  total=$(sysctl -n vm.compressor.segment.total 2>/dev/null) || return 1
  limit=$(sysctl -n vm.compressor.segment.limit 2>/dev/null) || return 1
  is_count "$total" && is_count "$limit" && [ "$limit" != 0 ] || return 1
  awk -v t="$total" -v l="$limit" 'BEGIN { if (l + 0 <= 0) exit 1; printf "%d\n", t * 100 / l }'
}

# read_disk_free_mb: free space on the volume that holds the swap files.
read_disk_free_mb() {
  if [ -n "${FM_MEMORY_GATE_TEST_DISK_FREE_MB+x}" ]; then
    is_count "$FM_MEMORY_GATE_TEST_DISK_FREE_MB" || return 1
    printf '%s\n' "$FM_MEMORY_GATE_TEST_DISK_FREE_MB"
    return 0
  fi
  df -Pk /System/Volumes/VM 2>/dev/null | awk '
    NR == 2 && $4 ~ /^[0-9]+$/ { printf "%d\n", $4 / 1024; found = 1 }
    END { if (!found) exit 1 }'
}

memsize=
if memsize=$(read_memsize_bytes) && printf '%s' "$memsize" | grep -Eq '^[0-9]+$' && [ "$memsize" -gt 0 ]; then :; else memsize=; fi

# --- the two records ----------------------------------------------------------

MEM_ROOT="${FM_MEMORY_QUEUE_ROOT:-${XDG_STATE_HOME:-${HOME:-/nonexistent}/.local/state}/firstmate/memory-queue}"
SAMPLES="$MEM_ROOT/samples"
SAMPLE_STAMP="$MEM_ROOT/sample-stamp"
ADMISSIONS="$MEM_ROOT/admissions"
HOME_NAME=$(printf '%s' "${FM_HOME:-}" | tr '\t\r\n' '   ')
TASK_NAME=$(printf '%s' "$TASK" | tr '\t\r\n' '   ')

do_sample() {
  local t x so vm nc c first tmp
  t=$(now)
  x=$(read_crossings) || x=-
  so=$(read_swapout_mb) || so=-
  if vm=$(read_vm_mb); then nc=${vm% *}; c=${vm#* }; else nc=-; c=-; fi
  [ "$x$so$nc" != '---' ] || return 0
  mkdir -p "$MEM_ROOT" 2>/dev/null || return 0
  printf '%s %s %s %s %s\n' "$t" "$x" "$so" "$nc" "$c" >> "$SAMPLES" 2>/dev/null || return 0
  tmp="$SAMPLE_STAMP.$$"
  if printf '%s\n' "$t" > "$tmp" 2>/dev/null; then mv -f "$tmp" "$SAMPLE_STAMP" 2>/dev/null || rm -f "$tmp"; fi
  first=
  IFS=' ' read -r first _ < "$SAMPLES" 2>/dev/null || true
  if is_count "$first" && [ $((t - first)) -le $(((KEEP_DAYS + 1) * 86400)) ]; then return 0; fi
  tmp="$SAMPLES.$$"
  if awk -v min="$((t - KEEP_DAYS * 86400))" '$1 ~ /^[0-9]+$/ && $1 + 0 >= min' "$SAMPLES" > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$SAMPLES" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
}

do_reserve() {
  local t tmp
  t=$(now)
  mkdir -p "$MEM_ROOT" 2>/dev/null || return 0
  tmp=$(mktemp "$ADMISSIONS.XXXXXX" 2>/dev/null) || return 0
  if {
    if [ -f "$ADMISSIONS" ]; then
      awk -F'\t' -v min="$((t - SETTLE_SECS))" -v now="$t" -v h="$HOME_NAME" -v k="$TASK_NAME" \
        '$1 ~ /^[0-9]+$/ && $1 + 0 > min && $1 + 0 <= now && !($2 == h && $3 == k)' "$ADMISSIONS" || true
    fi
    printf '%s\t%s\t%s\n' "$t" "$HOME_NAME" "$TASK_NAME"
  } > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$ADMISSIONS" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
}

# count_settling <now>: starts let through within settle-secs, one per home and
# task, not counting the start being decided.
count_settling() {
  [ -f "$ADMISSIONS" ] || { echo 0; return 0; }
  awk -F'\t' -v min="$(($1 - SETTLE_SECS))" -v now="$1" -v h="$HOME_NAME" -v k="$TASK_NAME" '
    $1 ~ /^[0-9]+$/ && $1 + 0 > min && $1 + 0 <= now {
      if (k != "" && $2 == h && $3 == k) next
      key = $2 "\t" $3
      if (!(key in seen)) { seen[key] = 1; n++ } }
    END { print n + 0 }' "$ADMISSIONS" 2>/dev/null || echo 0
}

# squeeze_age <now> <crossings|-> <swapouts-mb|->: seconds since the kernel last
# pushed memory out to disk for lack of RAM, `none` when the counters were
# compared and did not move, `unknown` when nothing recent could be compared.
# A counter that went backwards (a reboot) is not a squeeze.
squeeze_age() {
  local lines threshold=
  lines=$(((LATCH_SECS + SAMPLE_FRESH_SECS) / 10 + 32))
  [ "$lines" -le 5000 ] || lines=5000
  if [ -n "$memsize" ]; then
    threshold=$(awk -v m="$memsize" -v p="$SWAPOUT_RAM_PERCENT" -v w="$SWAPOUT_WINDOW_SECS" \
      'BEGIN { printf "%.3f", m / 1048576 * p / 100 * w / 60 }')
  fi
  { if [ -f "$SAMPLES" ]; then tail -n "$lines" "$SAMPLES" 2>/dev/null || true; fi; } | awk \
    -v now="$1" -v cx="$2" -v cso="$3" -v latch="$LATCH_SECS" -v fresh="$SAMPLE_FRESH_SECS" \
    -v win="$SWAPOUT_WINDOW_SECS" -v thr="$threshold" '
    function num(v) { return v ~ /^[0-9]+$/ }
    function consider(t, x, so,    i) {
      if (pt != "" && t >= pt && t - pt <= fresh && num(x) && num(px)) {
        checked = t
        if (x + 0 > px + 0) ev = t
      }
      if (thr != "" && num(so)) {
        for (i = 1; i <= n; i++) {
          if (t >= T[i] && t - T[i] <= win && num(S[i])) {
            checked = t
            if (so - S[i] > thr + 0) ev = t
            break
          }
        }
      }
      n++; T[n] = t; S[n] = so; pt = t; px = x
    }
    num($1) && $1 + 0 >= now - latch - fresh && $1 + 0 <= now { consider($1 + 0, $2, $3) }
    END {
      if (cx != "-" || cso != "-") consider(now + 0, cx, cso)
      if (ev != "") print now - ev
      else if (checked != "" && now - checked <= fresh) print "none"
      else print "unknown"
    }' 2>/dev/null || echo unknown
}

if [ "$MODE" = sample ]; then
  [ "$POLICY" != headroom ] || do_sample
  exit 0
fi
if [ "$MODE" = reserve ]; then
  [ "$POLICY" != headroom ] || do_reserve
  exit 0
fi

# --- swap limit or ceiling -----------------------------------------------------

# The limit, in order: an explicit swap-limit-ram-percent, an explicit
# swap-limit-gb, then (policy=swap only) the built-in RAM-scaled default with
# its floor. A percentage needs physical RAM; when that cannot be read the
# fixed limit stands (the explicit swap-limit-gb, else FALLBACK_LIMIT_GB) and
# one note says so. policy=headroom has a ceiling only when one was set.
HAS_LIMIT=1
if [ "$POLICY" = headroom ] && [ -z "$RAM_PERCENT" ] && [ -z "$LIMIT_GB" ]; then
  HAS_LIMIT=0
elif [ -n "$RAM_PERCENT" ]; then
  if [ -n "$memsize" ]; then
    LIMIT_GB=$(awk -v m="$memsize" -v p="$RAM_PERCENT" 'BEGIN { printf "%.4f", m / 1073741824 * p / 100 }')
  else
    LIMIT_GB=${LIMIT_GB:-$FALLBACK_LIMIT_GB}
    config_note "physical RAM could not be read, so swap-limit-ram-percent is ignored and the fixed $(fmt_gb "$LIMIT_GB") GB limit applies"
  fi
elif [ -z "$LIMIT_GB" ]; then
  if [ -n "$memsize" ]; then
    LIMIT_GB=$(awk -v m="$memsize" -v p="$DEFAULT_RAM_PERCENT" -v f="$DEFAULT_FLOOR_GB" \
      'BEGIN { l = m / 1073741824 * p / 100; if (l < f) l = f; printf "%.4f", l }')
  else
    LIMIT_GB=$FALLBACK_LIMIT_GB
    config_note "physical RAM could not be read, so the fixed $(fmt_gb "$LIMIT_GB") GB swap limit applies"
  fi
fi
if [ "$HAS_LIMIT" -eq 1 ]; then
  RESUME_GB=$(awk -v l="$LIMIT_GB" -v p="$RESUME_PERCENT" 'BEGIN { printf "%.4f", l * p / 100 }')
  S_LIMIT=$(fmt_gb "$LIMIT_GB")
  S_RESUME=$(fmt_gb "$RESUME_GB")
else
  RESUME_GB=
  S_LIMIT=none
  S_RESUME=none
fi

# --- readings both rules take ---------------------------------------------------

SWAP_MB=
PRESSURE=
swap_ok=1
pressure_ok=1
SWAP_MB=$(read_swap_used_mb) || { swap_ok=0; SWAP_MB=; }
PRESSURE=$(read_pressure) || { pressure_ok=0; PRESSURE=; }

swap_tripped=0
swap_tight=0
if [ "$swap_ok" -eq 1 ] && [ "$HAS_LIMIT" -eq 1 ]; then
  swap_tripped=$(awk -v s="$SWAP_MB" -v l="$LIMIT_GB" 'BEGIN { print (s / 1024 > l) ? 1 : 0 }')
  swap_tight=$(awk -v s="$SWAP_MB" -v r="$RESUME_GB" 'BEGIN { print (s / 1024 > r) ? 1 : 0 }')
fi
pressure_tripped=0
case "$PRESSURE" in warn|critical) pressure_tripped=1 ;; esac

if [ "$swap_ok" -eq 1 ]; then
  S_SWAP=$(fmt_gb "$(awk -v s="$SWAP_MB" 'BEGIN { printf "%.4f", s / 1024 }')")
  swap_phrase="swap used is $S_SWAP GB"
else
  swap_phrase="swap used could not be read"
fi
S_PRESSURE=${PRESSURE:-unknown}

# --- policy=swap ------------------------------------------------------------------

if [ "$POLICY" = swap ]; then
  if [ "$pressure_tripped" -eq 1 ]; then S_REASON=pressure
  elif [ "$swap_tripped" -eq 1 ]; then S_REASON=swap
  fi
  if [ "$MODE" = status ]; then
    if [ "$swap_ok" -eq 0 ] && [ "$pressure_ok" -eq 0 ]; then
      level=unavailable
    elif [ "$swap_tripped" -eq 1 ] || [ "$pressure_tripped" -eq 1 ]; then
      level=refuse
    elif [ "$swap_tight" -eq 1 ]; then
      level=tight
      S_REASON=swap
    else
      level=clear
    fi
    status_line "$level"
    exit 0
  fi

  if [ "$swap_tripped" -eq 0 ] && [ "$pressure_tripped" -eq 0 ]; then
    [ "$swap_ok" -eq 1 ] || note "could not read swap usage"
    [ "$pressure_ok" -eq 1 ] || note "could not read memory pressure"
    exit 0
  fi

  echo "Not starting a new worker: $swap_phrase (limit $S_LIMIT GB), memory pressure is $S_PRESSURE. Start it anyway with --skip-memory-check, or free memory first." >&2
  echo "FM_SPAWN_MEMORY_REFUSED: task=$TASK swap_used_gb=$S_SWAP limit_gb=$S_LIMIT pressure=$S_PRESSURE reason=$S_REASON avail_ratio=unknown" >&2
  exit "$FM_MEMORY_GATE_REFUSED_EXIT"
fi

# --- policy=headroom --------------------------------------------------------------

NOW=$(now)

# Headroom: the uncompressed share now, and after one more worker plus every
# start that was let through too recently to show in the readings yet.
ratio_ok=0
headroom_refuse=0
headroom_tight=0
avail_pct=
projected_pct=
S_SETTLING=$(count_settling "$NOW")
is_count "$S_SETTLING" || S_SETTLING=0
if vm=$(read_vm_mb); then
  if calc=$(awk -v nc="${vm% *}" -v c="${vm#* }" -v w="$BUDGET_GB" -v n="$S_SETTLING" -v f="$RESERVE_FACTOR" \
    -v lo="$HEADROOM_REFUSE_PERCENT" -v hi="$HEADROOM_RESUME_PERCENT" 'BEGIN {
      total = nc + c
      if (total <= 0) exit 1
      r = nc / total
      p = (nc - f * w * 1024 * (1 + n)) / total
      if (p < 0) p = 0
      printf "%.2f %.2f %d %d %d %d\n", int(r * 100) / 100, int(p * 100) / 100, int(r * 100), int(p * 100), (p * 100 < lo), (p * 100 < hi)
    }'); then
    ratio_ok=1
    read -r S_AVAIL S_PROJECTED avail_pct projected_pct headroom_refuse headroom_tight <<EOF
$calc
EOF
  fi
fi

# Squeeze: did the kernel push memory out to disk for lack of RAM just now?
crossings=$(read_crossings) || crossings=-
swapout_mb=$(read_swapout_mb) || swapout_mb=-
S_SQUEEZE=$(squeeze_age "$NOW" "$crossings" "$swapout_mb")
squeeze_refuse=0
if is_count "$S_SQUEEZE" && [ "$S_SQUEEZE" -lt "$LATCH_SECS" ]; then squeeze_refuse=1; fi

# Capacity: room left in the compressor and on the swap volume.
seg_ok=0
seg_refuse=0
seg_tight=0
if seg=$(read_seg_percent); then
  seg_ok=1
  S_SEG=$seg
  [ "$seg" -lt "$SEG_REFUSE_PERCENT" ] || seg_refuse=1
  seg_tight_at=$((SEG_REFUSE_PERCENT - TIGHT_SEG_MARGIN))
  [ "$seg_tight_at" -gt 0 ] || seg_tight_at=$SEG_REFUSE_PERCENT
  [ "$seg" -lt "$seg_tight_at" ] || seg_tight=1
fi
if [ -z "$DISK_MIN_GB" ]; then
  DISK_MIN_GB=$DISK_FLOOR_GB
  if [ -n "$memsize" ]; then
    DISK_MIN_GB=$(awk -v m="$memsize" -v p="$DISK_RAM_PERCENT" -v f="$DISK_FLOOR_GB" \
      'BEGIN { l = m / 1073741824 * p / 100; if (l < f) l = f; printf "%.4f", l }')
  fi
fi
disk_ok=0
disk_refuse=0
if disk_mb=$(read_disk_free_mb); then
  disk_ok=1
  S_DISK=$(fmt_gb "$(awk -v d="$disk_mb" 'BEGIN { printf "%.4f", d / 1024 }')")
  disk_refuse=$(awk -v d="$disk_mb" -v l="$DISK_MIN_GB" 'BEGIN { print (d / 1024 < l) ? 1 : 0 }')
fi

# The refusal: every rule that holds is named, and the first is the reason.
why=
add_why() {  # <reason> <phrase>
  [ "$S_REASON" != none ] || S_REASON=$1
  why="${why:+$why; }$2"
}
[ "$pressure_tripped" -eq 0 ] || add_why pressure "macOS reports memory pressure is $S_PRESSURE"
[ "$squeeze_refuse" -eq 0 ] || add_why squeeze \
  "this Mac was pushing memory out to disk ${S_SQUEEZE}s ago and has not settled for ${LATCH_SECS}s yet"
if [ "$headroom_refuse" -eq 1 ]; then
  settling_phrase=
  [ "$S_SETTLING" -eq 0 ] || settling_phrase=" and the $S_SETTLING just started"
  add_why headroom "one more worker$settling_phrase would leave too little uncompressed memory (${avail_pct}% now, ${projected_pct}% after, needs ${HEADROOM_REFUSE_PERCENT}%)"
fi
[ "$seg_refuse" -eq 0 ] || add_why capacity "the memory compressor is ${S_SEG}% full (limit ${SEG_REFUSE_PERCENT}%)"
[ "$disk_refuse" -eq 0 ] || add_why capacity \
  "only $S_DISK GB is free on the swap disk (needs $(fmt_gb "$DISK_MIN_GB") GB)"
[ "$swap_tripped" -eq 0 ] || add_why swap "$swap_phrase (ceiling $S_LIMIT GB)"

if [ -n "$why" ]; then
  level=refuse
elif [ "$headroom_tight" -eq 1 ]; then
  level=tight
  S_REASON=headroom
elif [ "$seg_tight" -eq 1 ]; then
  level=tight
  S_REASON=capacity
elif [ "$swap_tight" -eq 1 ]; then
  level=tight
  S_REASON=swap
elif [ "$pressure_ok" -eq 0 ] && [ "$ratio_ok" -eq 0 ] && [ "$S_SQUEEZE" = unknown ] && [ "$seg_ok" -eq 0 ] \
  && [ "$disk_ok" -eq 0 ] && { [ "$HAS_LIMIT" -eq 0 ] || [ "$swap_ok" -eq 0 ]; }; then
  level=unavailable
else
  level=clear
fi

if [ "$MODE" = status ]; then
  status_line "$level"
  exit 0
fi

if [ "$level" != refuse ]; then
  missing=
  [ "$pressure_ok" -eq 1 ] || missing="memory pressure"
  [ "$ratio_ok" -eq 1 ] || missing="${missing:+$missing or }memory use"
  if [ "$HAS_LIMIT" -eq 1 ] && [ "$swap_ok" -eq 0 ]; then missing="${missing:+$missing or }swap usage"; fi
  [ -z "$missing" ] || note "could not read $missing"
  exit 0
fi

echo "Not starting a new worker: $why. Start it anyway with --skip-memory-check, or free memory first." >&2
echo "FM_SPAWN_MEMORY_REFUSED: task=$TASK swap_used_gb=$S_SWAP limit_gb=$S_LIMIT pressure=$S_PRESSURE reason=$S_REASON avail_ratio=$S_AVAIL" >&2
exit "$FM_MEMORY_GATE_REFUSED_EXIT"
