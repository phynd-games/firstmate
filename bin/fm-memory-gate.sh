#!/usr/bin/env bash
# Refuse to start a NEW worker while this Mac is already short on memory.
# Usage: fm-memory-gate.sh --task <id> [--config <dir>] [--skip]
#   Called by bin/fm-spawn.sh for fresh ship and scout spawns only, before any
#   backlog transition, worktree, lock, or endpoint exists. --relaunch, recovery
#   relaunch, secondmate spawns, and scout promotion never call it.
#   Read-only: it reads two kernel readings and never changes a setting or kills
#   anything. It takes a few milliseconds.
#
# Signals (macOS only; either one trips the gate):
#   - memory pressure: sysctl kern.memorystatus_vm_pressure_level, a kernel
#     enum (1 normal, 2 warn, 4 critical). warn and critical trip.
#   - swap used: sysctl vm.swapusage, compared with the swap limit below.
#
# Swap limit: 20 GB by default. The local, gitignored config/memory-gate file
#   may change it or switch the check off; docs/configuration.md "Memory gate"
#   owns the file format and the opt-in RAM-scaled limit.
#
# Exit codes:
#   0   start may proceed (healthy, skipped, switched off, non-macOS, or a
#       reading could not be taken - each non-healthy proceed prints one note
#       line on stderr)
#   75  refused: the readings trip the gate (FM_MEMORY_GATE_REFUSED_EXIT)
#   2   usage error
#
# On refusal stderr carries a one-paragraph plain message and then exactly one
# machine-readable line, stable for callers that surface the refusal elsewhere:
#   FM_SPAWN_MEMORY_REFUSED: task=<id> swap_used_gb=<n> limit_gb=<n> pressure=<normal|warn|critical|unknown>
# swap_used_gb is "unknown" when the swap reading could not be taken. Both
# gigabyte figures use one decimal place, or none for a whole number of GB.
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
DEFAULT_LIMIT_GB=20

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

TASK=
CONFIG_DIR=
SKIP=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --task) [ $# -ge 2 ] || { echo "error: --task requires a value" >&2; exit 2; }; TASK=$2; shift 2 ;;
    --config) [ $# -ge 2 ] || { echo "error: --config requires a value" >&2; exit 2; }; CONFIG_DIR=$2; shift 2 ;;
    --skip) SKIP=1; shift ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done
[ -n "$TASK" ] || { echo "error: --task is required" >&2; exit 2; }

note() { echo "note: memory check $1; starting anyway" >&2; }

if [ "$SKIP" -eq 1 ]; then
  echo "note: memory check skipped (--skip-memory-check)" >&2
  exit 0
fi

# Local setting: key=value lines in config/memory-gate; blank lines and #
# comments are ignored. A malformed line is reported and ignored so a typo
# never blocks a start or silently turns the check off.
ENABLED=1
LIMIT_GB=$DEFAULT_LIMIT_GB
RAM_PERCENT=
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
        if printf '%s' "$val" | grep -Eq '^[0-9]+(\.[0-9]+)?$' && [ "$(awk -v v="$val" 'BEGIN{print (v>0)}')" = 1 ]; then LIMIT_GB=$val
        else echo "note: ignoring invalid swap-limit-gb in config/memory-gate" >&2; fi ;;
      swap-limit-ram-percent=*)
        if printf '%s' "$val" | grep -Eq '^[0-9]+(\.[0-9]+)?$' && [ "$(awk -v v="$val" 'BEGIN{print (v>0)}')" = 1 ]; then RAM_PERCENT=$val
        else echo "note: ignoring invalid swap-limit-ram-percent in config/memory-gate" >&2; fi ;;
      *) echo "note: ignoring unrecognized line in config/memory-gate: $key" >&2 ;;
    esac
  done < "$CONFIG_DIR/memory-gate"
fi
[ "$ENABLED" -eq 1 ] || exit 0

OS=${FM_MEMORY_GATE_TEST_OS:-$(uname -s 2>/dev/null || true)}
if [ "$OS" != Darwin ]; then
  note "unavailable on ${OS:-this OS} (macOS only)"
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

# fmt_gb <number>: one decimal place, or none for a whole number.
fmt_gb() {
  awk -v v="$1" 'BEGIN { r = sprintf("%.1f", v); sub(/\.0$/, "", r); print r }'
}

# The opt-in RAM-scaled limit replaces the fixed one only when physical RAM can
# be read; otherwise the fixed limit stands and one note says so.
if [ -n "$RAM_PERCENT" ]; then
  if memsize=$(read_memsize_bytes) && printf '%s' "$memsize" | grep -Eq '^[0-9]+$' && [ "$memsize" -gt 0 ]; then
    LIMIT_GB=$(awk -v m="$memsize" -v p="$RAM_PERCENT" 'BEGIN { printf "%.4f", m / 1073741824 * p / 100 }')
  else
    echo "note: physical RAM could not be read, so swap-limit-ram-percent is ignored and the fixed $(fmt_gb "$LIMIT_GB") GB limit applies" >&2
  fi
fi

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

if [ "$swap_tripped" -eq 0 ] && [ "$pressure_tripped" -eq 0 ]; then
  [ "$swap_ok" -eq 1 ] || note "could not read swap usage"
  [ "$pressure_ok" -eq 1 ] || note "could not read memory pressure"
  exit 0
fi

if [ "$swap_ok" -eq 1 ]; then
  swap_gb=$(fmt_gb "$(awk -v s="$SWAP_MB" 'BEGIN { printf "%.4f", s / 1024 }')")
  swap_phrase="swap used is $swap_gb GB"
else
  swap_gb=unknown
  swap_phrase="swap used could not be read"
fi
limit_gb=$(fmt_gb "$LIMIT_GB")
pressure_word=${PRESSURE:-unknown}
echo "Not starting a new worker: $swap_phrase (limit $limit_gb GB), memory pressure is $pressure_word. Start it anyway with --skip-memory-check, or free memory first." >&2
echo "FM_SPAWN_MEMORY_REFUSED: task=$TASK swap_used_gb=$swap_gb limit_gb=$limit_gb pressure=$pressure_word" >&2
exit "$FM_MEMORY_GATE_REFUSED_EXIT"
