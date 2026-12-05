#!/usr/bin/env bash
# Report whether firstmate is in autonomous mode or working-hours mode right now.
# Usage: fm-autonomous-mode.sh [--config <dir>] [status]
#        fm-autonomous-mode.sh [--config <dir>] is-autonomous
#
# This is the ONE owner of the autonomous-mode concept. Any behavior that should
# differ between the captain's working hours and the rest of the day asks this
# script; nothing else reads the clock, the window, or the config file for that
# purpose. Read-only: it never changes a setting or a record.
#
# Working-hours mode: the captain is expected to be at the keyboard, so a
#   consumer should suggest and ask rather than act on its own.
# Autonomous mode: outside the working-hours window, or on a non-working day, a
#   consumer may act on its own within its own standing authority.
# This script only reports the mode. It grants no authority: what a consumer may
# do in either mode is that consumer's own documented contract.
#
# Defaults: working hours 08:30-17:00, Monday to Friday, in America/Los_Angeles.
#   The start is inside the window and the end is outside it, so 08:30:00 is
#   working hours and 17:00:00 is autonomous. The zone's own daylight-saving
#   rules apply, so the window stays 08:30-17:00 on the wall clock all year.
#   The local, gitignored config/autonomous-mode file changes the window, the
#   days, the zone, or pins the mode; docs/configuration.md "Autonomous mode"
#   owns the file format.
#
# status (the default) prints exactly one line on stdout:
#   FM_AUTONOMOUS_MODE: mode=<autonomous|working-hours> source=<schedule|pinned|fallback> timezone=<zone> working_hours=<HH:MM-HH:MM> working_days=<list> local_time=<YYYY-MM-DDTHH:MM> local_day=<mon..sun>
#   source  schedule  decided from the clock and the window
#           pinned    config/autonomous-mode sets mode=autonomous or
#                     mode=working-hours
#           fallback  the local time could not be read, so the careful answer
#                     (working-hours) is reported
#
# is-autonomous prints nothing and answers with its exit code.
#
# Exit codes:
#   0  status printed; or is-autonomous and the mode is autonomous
#   1  is-autonomous and the mode is working-hours
#   2  usage error
#
# A malformed config line is reported on stderr and ignored, so a typo never
# silently switches the mode.
#
# Test injection (read only when set; nothing else in firstmate sets it):
#   FM_AUTONOMOUS_MODE_TEST_NOW  the current time as whole epoch seconds
set -eu

DEFAULT_HOURS=08:30-17:00
DEFAULT_DAYS=mon,tue,wed,thu,fri
DEFAULT_TIMEZONE=America/Los_Angeles

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
VERB=status
verb_set=0
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --config) [ $# -ge 2 ] || { echo "error: --config requires a value" >&2; exit 2; }; CONFIG_DIR=$2; shift 2 ;;
    status|is-autonomous)
      [ "$verb_set" -eq 0 ] || { echo "error: only one of status or is-autonomous may be given" >&2; exit 2; }
      VERB=$1; verb_set=1; shift ;;
    *) echo "error: unknown argument: $1" >&2; exit 2 ;;
  esac
done

note() { echo "note: $1" >&2; }

# minutes_of <HH:MM>: prints minutes since midnight, or fails.
minutes_of() {
  local h m
  printf '%s' "$1" | grep -Eq '^[0-9]{1,2}:[0-9]{2}$' || return 1
  h=${1%%:*}
  m=${1#*:}
  h=$((10#$h))
  m=$((10#$m))
  [ "$h" -le 24 ] && [ "$m" -le 59 ] || return 1
  [ "$h" -lt 24 ] || [ "$m" -eq 0 ] || return 1
  printf '%s\n' $((h * 60 + m))
}

# valid_hours <HH:MM-HH:MM>: a same-day window whose start is before its end.
valid_hours() {
  local start end
  case "$1" in *-*) ;; *) return 1 ;; esac
  start=$(minutes_of "${1%%-*}") || return 1
  end=$(minutes_of "${1#*-}") || return 1
  [ "$start" -lt "$end" ]
}

# valid_days <list>: a comma-separated list of mon..sun, or "none".
valid_days() {
  local day rest=$1
  [ -n "$rest" ] || return 1
  [ "$rest" != none ] || return 0
  while [ -n "$rest" ]; do
    day=${rest%%,*}
    case "$day" in mon|tue|wed|thu|fri|sat|sun) ;; *) return 1 ;; esac
    case "$rest" in *,*) rest=${rest#*,} ;; *) rest= ;; esac
  done
}

# valid_timezone <zone>: an IANA zone name this machine has rules for. An
# unknown name is otherwise read as UTC without any error, which would move the
# window silently.
valid_timezone() {
  local zone=$1 dir
  case "$zone" in
    ''|/*|*..*|*[!A-Za-z0-9_+/-]*) return 1 ;;
  esac
  for dir in "${FM_AUTONOMOUS_MODE_ZONEINFO:-}" /usr/share/zoneinfo /var/db/timezone/zoneinfo /usr/share/lib/zoneinfo; do
    [ -n "$dir" ] || continue
    [ -f "$dir/$zone" ] && return 0
  done
  return 1
}

HOURS=$DEFAULT_HOURS
DAYS=$DEFAULT_DAYS
TIMEZONE=$DEFAULT_TIMEZONE
PINNED=auto
if [ -f "$CONFIG_DIR/autonomous-mode" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [ -n "$line" ] || continue
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      working-hours)
        if valid_hours "$val"; then HOURS=$val
        else note "ignoring invalid working-hours in config/autonomous-mode (expected HH:MM-HH:MM with the start before the end)"; fi ;;
      working-days)
        val=$(printf '%s' "$val" | tr '[:upper:]' '[:lower:]')
        if valid_days "$val"; then DAYS=$val
        else note "ignoring invalid working-days in config/autonomous-mode (expected a comma-separated list of mon to sun, or none)"; fi ;;
      timezone)
        if valid_timezone "$val"; then TIMEZONE=$val
        else note "ignoring unknown timezone in config/autonomous-mode: $val"; fi ;;
      mode)
        case "$val" in
          auto|autonomous|working-hours) PINNED=$val ;;
          *) note "ignoring invalid mode in config/autonomous-mode (expected auto, autonomous, or working-hours)" ;;
        esac ;;
      *) note "ignoring unrecognized line in config/autonomous-mode: $key" ;;
    esac
  done < "$CONFIG_DIR/autonomous-mode"
fi

# local_now: prints "<YYYY-MM-DD> <HH> <MM> <mon..sun>" in TIMEZONE, or fails.
local_now() {
  local epoch=${FM_AUTONOMOUS_MODE_TEST_NOW:-} out
  if [ -n "$epoch" ]; then
    case "$epoch" in *[!0-9]*) return 1 ;; esac
    # BSD date reads an epoch with -r, GNU date with -d @epoch.
    out=$(TZ="$TIMEZONE" LC_ALL=C date -r "$epoch" '+%Y-%m-%d %H %M %a' 2>/dev/null) \
      || out=$(TZ="$TIMEZONE" LC_ALL=C date -d "@$epoch" '+%Y-%m-%d %H %M %a' 2>/dev/null) \
      || return 1
  else
    out=$(TZ="$TIMEZONE" LC_ALL=C date '+%Y-%m-%d %H %M %a' 2>/dev/null) || return 1
  fi
  printf '%s' "$out" | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2} [0-9]{2} [A-Za-z]{3}$' || return 1
  printf '%s\n' "$out" | tr '[:upper:]' '[:lower:]'
}

MODE=working-hours
SOURCE=fallback
LOCAL_TIME=unknown
LOCAL_DAY=unknown
if now=$(local_now); then
  read -r now_date now_hour now_minute now_day <<EOF
$now
EOF
  LOCAL_TIME="${now_date}T${now_hour}:${now_minute}"
  LOCAL_DAY=$now_day
  minute_of_day=$((10#$now_hour * 60 + 10#$now_minute))
  start=$(minutes_of "${HOURS%%-*}")
  end=$(minutes_of "${HOURS#*-}")
  MODE=autonomous
  SOURCE=schedule
  case ",$DAYS," in
    *",$now_day,"*)
      if [ "$minute_of_day" -ge "$start" ] && [ "$minute_of_day" -lt "$end" ]; then
        MODE=working-hours
      fi ;;
  esac
else
  note "the local time in $TIMEZONE could not be read, so working-hours mode is reported"
fi
case "$PINNED" in
  autonomous|working-hours) MODE=$PINNED; SOURCE=pinned ;;
esac

case "$VERB" in
  status)
    printf 'FM_AUTONOMOUS_MODE: mode=%s source=%s timezone=%s working_hours=%s working_days=%s local_time=%s local_day=%s\n' \
      "$MODE" "$SOURCE" "$TIMEZONE" "$HOURS" "$DAYS" "$LOCAL_TIME" "$LOCAL_DAY"
    ;;
  is-autonomous)
    [ "$MODE" = autonomous ]
    ;;
esac
