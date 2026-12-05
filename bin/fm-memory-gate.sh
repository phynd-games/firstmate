#!/usr/bin/env bash
# Refuse to start a NEW worker while this Mac is already short on memory, and
# report the current memory level to the memory queue.
# Usage: fm-memory-gate.sh --task <id> [--config <dir>] [--skip]
#        fm-memory-gate.sh --status [--config <dir>]
#   The --task form is called by bin/fm-spawn.sh for fresh ship and scout spawns
#   only, before any backlog transition, worktree, lock, or endpoint exists.
#   --relaunch, recovery relaunch, secondmate spawns, and scout promotion never
#   call it.
#   The --status form is called by bin/fm-memory-queue.sh. It applies the same
#   readings and the same limit, never refuses, and prints one line (below).
#   Read-only: it reads two kernel readings and never changes a setting or kills
#   anything. It takes a few milliseconds.
#
# Signals (macOS only; either one trips the gate):
#   - memory pressure: sysctl kern.memorystatus_vm_pressure_level, a kernel
#     enum (1 normal, 2 warn, 4 critical). warn and critical trip.
#   - swap used: sysctl vm.swapusage, compared with the swap limit below.
#
# Swap limit: 40 percent of physical RAM by default (hw.memsize), never below
#   4 GB, and a fixed 20 GB when physical RAM cannot be read. The local,
#   gitignored config/memory-gate file may change it or switch the check off;
#   docs/configuration.md "Memory gate" owns the file format, every key, and
#   the defaults.
#
# Resume threshold: a percentage of the swap limit (85 by default). Waiting
#   work resumes only at or below it with normal pressure, so a reading that
#   hovers at the limit does not start and refuse workers in turn.
#
# Exit codes:
#   0   start may proceed (healthy, skipped, switched off, non-macOS, or a
#       reading could not be taken - each non-healthy proceed prints one note
#       line on stderr); --status always exits 0
#   75  refused: the readings trip the gate (FM_MEMORY_GATE_REFUSED_EXIT)
#   2   usage error
#
# On refusal stderr carries a one-paragraph plain message and then exactly one
# machine-readable line, stable for callers that surface the refusal elsewhere:
#   FM_SPAWN_MEMORY_REFUSED: task=<id> swap_used_gb=<n> limit_gb=<n> pressure=<normal|warn|critical|unknown>
# swap_used_gb is "unknown" when the swap reading could not be taken. Both
# gigabyte figures use one decimal place, or none for a whole number of GB.
#
# --status prints exactly one line on stdout and nothing on stderr:
#   FM_MEMORY_STATUS: level=<clear|tight|refuse|off|unavailable> swap_used_gb=<n|unknown> limit_gb=<n> resume_gb=<n> pressure=<normal|warn|critical|unknown> queue=<on|off> dwell_secs=<n> spacing_secs=<n> stuck_secs=<n> reclaim=<on|off> reclaim_after_secs=<n> reclaim_batch=<n>
#   level  refuse       the readings trip the gate; a start would be refused
#          tight        a start would pass, but swap is above the resume
#                       threshold, so waiting work stays waiting
#          clear        at or below the resume threshold with normal pressure
#          off          the check is switched off (enabled=off)
#          unavailable  not macOS, or neither reading could be taken
#   The remaining fields are the resolved queue settings from the same file, so
#   config/memory-gate has exactly one parser.
#
# Override: --skip (bin/fm-spawn.sh spells it --skip-memory-check) starts the
#   worker without reading anything.
#
# Test injection (read only when set; tests use these so no real squeeze is
# needed, and nothing else in firstmate sets them):
#   FM_MEMORY_GATE_TEST_OS            replaces `uname -s`
#   FM_MEMORY_GATE_TEST_SWAP_USED_MB  swap used in MB, or "unreadable"
#   FM_MEMORY_GATE_TEST_PRESSURE      normal|warn|critical, or "unreadable"
#   FM_MEMORY_GATE_TEST_MEMSIZE_BYTES physical RAM in bytes, or "unreadable"
set -eu

FM_MEMORY_GATE_REFUSED_EXIT=75
# Built-in limit: DEFAULT_RAM_PERCENT of physical RAM, never below
# DEFAULT_FLOOR_GB, and FALLBACK_LIMIT_GB when physical RAM cannot be read.
DEFAULT_RAM_PERCENT=40
DEFAULT_FLOOR_GB=4
FALLBACK_LIMIT_GB=20

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

TASK=
CONFIG_DIR=
SKIP=0
STATUS=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --task) [ $# -ge 2 ] || { echo "error: --task requires a value" >&2; exit 2; }; TASK=$2; shift 2 ;;
    --config) [ $# -ge 2 ] || { echo "error: --config requires a value" >&2; exit 2; }; CONFIG_DIR=$2; shift 2 ;;
    --skip) SKIP=1; shift ;;
    --status) STATUS=1; shift ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done
if [ "$STATUS" -eq 1 ]; then
  [ -z "$TASK" ] && [ "$SKIP" -eq 0 ] || { echo "error: --status takes only --config" >&2; exit 2; }
else
  [ -n "$TASK" ] || { echo "error: --task is required" >&2; exit 2; }
fi

# --status is silent on stderr: its caller runs every few seconds, and the one
# status line already names an unreadable value.
note() { [ "$STATUS" -eq 1 ] || echo "note: memory check $1; starting anyway" >&2; }
config_note() { [ "$STATUS" -eq 1 ] || echo "note: $1" >&2; }

if [ "$SKIP" -eq 1 ]; then
  echo "note: memory check skipped (--skip-memory-check)" >&2
  exit 0
fi

# Local setting: key=value lines in config/memory-gate; blank lines and #
# comments are ignored. A malformed line is reported and ignored so a typo
# never blocks a start or silently turns the check off.
ENABLED=1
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

is_positive_number() {
  printf '%s' "$1" | grep -Eq '^[0-9]+(\.[0-9]+)?$' && [ "$(awk -v v="$1" 'BEGIN{print (v>0)}')" = 1 ]
}
is_whole_number() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 9 ]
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
      *) config_note "ignoring unrecognized line in config/memory-gate: $key" ;;
    esac
  done < "$CONFIG_DIR/memory-gate"
fi

# fmt_gb <number>: one decimal place, or none for a whole number.
fmt_gb() {
  awk -v v="$1" 'BEGIN { r = sprintf("%.1f", v); sub(/\.0$/, "", r); print r }'
}

# status_line <level> <swap_gb> <limit_gb> <resume_gb> <pressure>
status_line() {
  printf 'FM_MEMORY_STATUS: level=%s swap_used_gb=%s limit_gb=%s resume_gb=%s pressure=%s queue=%s dwell_secs=%s spacing_secs=%s stuck_secs=%s reclaim=%s reclaim_after_secs=%s reclaim_batch=%s\n' \
    "$1" "$2" "$3" "$4" "$5" "$QUEUE" "$DWELL_SECS" "$SPACING_SECS" "$STUCK_SECS" "$RECLAIM" "$RECLAIM_AFTER_SECS" "$RECLAIM_BATCH"
}

if [ "$ENABLED" -ne 1 ]; then
  [ "$STATUS" -eq 0 ] || status_line off unknown unknown unknown unknown
  exit 0
fi

OS=${FM_MEMORY_GATE_TEST_OS:-$(uname -s 2>/dev/null || true)}
if [ "$OS" != Darwin ]; then
  note "unavailable on ${OS:-this OS} (macOS only)"
  [ "$STATUS" -eq 0 ] || status_line unavailable unknown unknown unknown unknown
  exit 0
fi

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

# The limit, in order: an explicit swap-limit-ram-percent, an explicit
# swap-limit-gb, then the built-in RAM-scaled default with its floor. A
# percentage needs physical RAM; when that cannot be read the fixed limit
# stands (the explicit swap-limit-gb, else FALLBACK_LIMIT_GB) and one note says
# so.
memsize=
if memsize=$(read_memsize_bytes) && printf '%s' "$memsize" | grep -Eq '^[0-9]+$' && [ "$memsize" -gt 0 ]; then :; else memsize=; fi
if [ -n "$RAM_PERCENT" ]; then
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
RESUME_GB=$(awk -v l="$LIMIT_GB" -v p="$RESUME_PERCENT" 'BEGIN { printf "%.4f", l * p / 100 }')

SWAP_MB=
PRESSURE=
swap_ok=1
pressure_ok=1
SWAP_MB=$(read_swap_used_mb) || { swap_ok=0; SWAP_MB=; }
PRESSURE=$(read_pressure) || { pressure_ok=0; PRESSURE=; }

swap_tripped=0
if [ "$swap_ok" -eq 1 ]; then
  swap_tripped=$(awk -v s="$SWAP_MB" -v l="$LIMIT_GB" 'BEGIN { print (s / 1024 > l) ? 1 : 0 }')
fi
pressure_tripped=0
case "$PRESSURE" in warn|critical) pressure_tripped=1 ;; esac

if [ "$swap_ok" -eq 1 ]; then
  swap_gb=$(fmt_gb "$(awk -v s="$SWAP_MB" 'BEGIN { printf "%.4f", s / 1024 }')")
  swap_phrase="swap used is $swap_gb GB"
else
  swap_gb=unknown
  swap_phrase="swap used could not be read"
fi
limit_gb=$(fmt_gb "$LIMIT_GB")
pressure_word=${PRESSURE:-unknown}

if [ "$STATUS" -eq 1 ]; then
  if [ "$swap_ok" -eq 0 ] && [ "$pressure_ok" -eq 0 ]; then
    level=unavailable
  elif [ "$swap_tripped" -eq 1 ] || [ "$pressure_tripped" -eq 1 ]; then
    level=refuse
  elif [ "$swap_ok" -eq 1 ] && [ "$(awk -v s="$SWAP_MB" -v r="$RESUME_GB" 'BEGIN { print (s / 1024 > r) ? 1 : 0 }')" = 1 ]; then
    level=tight
  else
    level=clear
  fi
  status_line "$level" "$swap_gb" "$limit_gb" "$(fmt_gb "$RESUME_GB")" "$pressure_word"
  exit 0
fi

if [ "$swap_tripped" -eq 0 ] && [ "$pressure_tripped" -eq 0 ]; then
  [ "$swap_ok" -eq 1 ] || note "could not read swap usage"
  [ "$pressure_ok" -eq 1 ] || note "could not read memory pressure"
  exit 0
fi

echo "Not starting a new worker: $swap_phrase (limit $limit_gb GB), memory pressure is $pressure_word. Start it anyway with --skip-memory-check, or free memory first." >&2
echo "FM_SPAWN_MEMORY_REFUSED: task=$TASK swap_used_gb=$swap_gb limit_gb=$limit_gb pressure=$pressure_word" >&2
exit "$FM_MEMORY_GATE_REFUSED_EXIT"
