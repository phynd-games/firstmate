#!/usr/bin/env bash
# fm-alert-snooze-lib.sh - the repeat-alert snooze: single owner of the rule that
# stops one worker's identical alert from re-surfacing forever.
#
# Callers source this and ask fm_snooze_gate before queueing a REPEAT alert about
# one worker. The gate counts consecutive occurrences of the same alert identity
# (worker + alert class + reason with digits normalized, so age counters never
# split an identity) that nothing has answered, delivers up to the threshold, and
# suppresses the rest until something changes.
#
# Unanswered means, since the previous delivery of that alert, ALL of:
#   - the worker appended no status line         (state/<id>.status size)
#   - firstmate sent it no steer                 (count of state/<id>.inbox/{,handled/}*.msg)
#   - its crew state class did not change        (bin/fm-crew-state.sh `state:` word)
#   - its recorded PR did not change state or head (pr=/pr_head= in state/<id>.meta
#     and state/<id>.pr-poll-merge-notified)
# A wake-queue drain acknowledgement changes none of these and is never an answer.
#
# Contract:
#   fm_snooze_gate <task> <class> <identity> <reason> [<crew-state-class>]
#     <crew-state-class> is the worker's bin/fm-crew-state.sh `state:` word when
#     the caller already holds it; otherwise the gate reads it.
#     return 0  deliver; the text to deliver is in FM_SNOOZE_REASON (the reason
#               itself, the reason plus the last-alert marker on the threshold
#               occurrence, or the digest-style reminder for an alert that is
#               already snoozed, at most one per worker per day however many of
#               its alerts are snoozed)
#     return 1  snoozed: queue nothing, wake nothing
#   The first occurrence of an identity always delivers. A threshold below 1, an
#   empty task, or an unreadable record directory delivers (fail open: an alert
#   is never lost to a bookkeeping fault).
#   fm_snooze_identity <reason>   a reason with every digit run normalized to #
#   fm_snooze_list                one tab-separated line per live snooze:
#                                 task, class, since-epoch, suppressed-count, alert
#
# Callers must never gate done/blocked/needs-decision/failed signals, a dead or
# missing endpoint, memory-queue events, captain inbox notes, procevent results,
# custom checks, or a first-time alert of any class; those paths do not call the
# gate at all.
#
# State is home-scoped under $STATE/.alert-snooze/<task>.<identity-hash>, one
# small key=value record per (worker, identity), written by atomic rename so it
# survives a watcher restart. bin/fm-teardown.sh removes a task's records.
# Settings (docs/configuration.md "Watcher settings"):
#   FM_ALERT_SNOOZE_AFTER=5  occurrences delivered before the rest are snoozed;
#                            0 disables snoozing; 1 is raised to 2, so the first
#                            occurrence is never the last alert
# shellcheck shell=bash

FM_ALERT_SNOOZE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_SNOOZE_REASON=

fm_snooze_dir() { printf '%s/.alert-snooze' "$STATE"; }

fm_snooze_threshold() {
  local n=${FM_ALERT_SNOOZE_AFTER:-5}
  case "$n" in ''|*[!0-9]*) n=5 ;; esac
  [ "$n" -eq 0 ] || [ "$n" -ge 2 ] || n=2
  printf '%s' "$n"
}

fm_snooze_identity() {  # <reason>
  printf '%s' "$1" | LC_ALL=C sed -e 's/[0-9][0-9]*/#/g' | LC_ALL=C tr '\t\r\n' '   '
}

# Filesystem-safe task component. Task ids are already [a-z0-9-]; anything else
# is mapped to _ so a record path can never escape the snooze directory.
fm_snooze_task_part() { printf '%s' "$1" | LC_ALL=C tr -c 'A-Za-z0-9_-' '_'; }

fm_snooze_hash() { printf '%s' "$1" | cksum | awk '{print $1 "-" $2}'; }

fm_snooze_record_path() {  # <task> <class> <identity>
  printf '%s/%s.%s' "$(fm_snooze_dir)" "$(fm_snooze_task_part "$1")" "$(fm_snooze_hash "$2|$3")"
}

# Everything but the crew state class: cheap file reads only, so the wake drain
# can recheck a listed snooze without spawning the crew-state reader.
fm_snooze_cheap_fp() {  # <task>
  local task=$1 status_bytes inbox_count pr_part merged_part
  status_bytes=$(wc -c < "$STATE/$task.status" 2>/dev/null | tr -d '[:space:]')
  inbox_count=$(find "$STATE/$task.inbox" -name '*.msg' 2>/dev/null | wc -l | tr -d '[:space:]')
  pr_part=$(grep -E '^(pr|pr_head)=' "$STATE/$task.meta" 2>/dev/null || true)
  merged_part=$(cat "$STATE/$task.pr-poll-merge-notified" 2>/dev/null || true)
  fm_snooze_hash "s=${status_bytes:-0}|i=${inbox_count:-0}|p=$pr_part|m=$merged_part"
}

fm_snooze_crew_class() {  # <task>
  local bin=${FM_CREW_STATE_BIN:-$FM_ALERT_SNOOZE_LIB_DIR/fm-crew-state.sh} line
  line=$("$bin" "$1" 2>/dev/null) || line=
  line=${line#state: }
  line=${line%% *}
  printf '%s' "${line:-unknown}"
}

# Epoch to a readable UTC stamp; BSD date takes -r, GNU date takes -d @.
fm_snooze_when() {  # <epoch>
  TZ=UTC LC_ALL=C date -r "$1" '+%Y-%m-%d %H:%MZ' 2>/dev/null \
    || TZ=UTC LC_ALL=C date -d "@$1" '+%Y-%m-%d %H:%MZ' 2>/dev/null \
    || printf '%s' "$1"
}

fm_snooze_field() {  # <record> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1
}

fm_snooze_write() {  # <path> <task> <class> <identity> <alert> <cfp> <cls> <count> <first> <snoozed> <reminded> <suppressed>
  local path=$1 tmp
  mkdir -p "$(dirname "$path")" 2>/dev/null || return 1
  tmp="$path.tmp.$$"
  {
    printf 'task=%s\nclass=%s\nidentity=%s\nalert=%s\ncfp=%s\ncls=%s\n' \
      "$2" "$3" "$4" "$5" "$6" "$7"
    printf 'count=%s\nfirst=%s\nsnoozed=%s\nreminded=%s\nsuppressed=%s\n' \
      "$8" "$9" "${10}" "${11}" "${12}"
  } > "$tmp" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
  mv -f "$tmp" "$path" 2>/dev/null || { rm -f "$tmp" 2>/dev/null; return 1; }
}

# Drop every record for <task> that no longer matches the worker's current
# fingerprint: the worker was answered, so each of its snoozes ends at once.
fm_snooze_purge_answered() {  # <task> <cfp> <cls>
  local task=$1 cfp=$2 cls=$3 part f
  part=$(fm_snooze_task_part "$task")
  for f in "$(fm_snooze_dir)/$part".*; do
    [ -f "$f" ] || continue
    case "$f" in *.tmp.*) continue ;; esac
    [ "$(fm_snooze_field "$f" task)" = "$task" ] || continue
    if [ "$(fm_snooze_field "$f" cfp)" != "$cfp" ] || [ "$(fm_snooze_field "$f" cls)" != "$cls" ]; then
      rm -f "$f" 2>/dev/null || true
    fi
  done
}

# The latest reminder (or last-alert delivery) across every live snooze of
# <task>: the daily reminder is throttled per worker, not per alert.
fm_snooze_task_reminded() {  # <task>
  local task=$1 part f r latest=0
  part=$(fm_snooze_task_part "$task")
  for f in "$(fm_snooze_dir)/$part".*; do
    [ -f "$f" ] || continue
    case "$f" in *.tmp.*) continue ;; esac
    [ "$(fm_snooze_field "$f" task)" = "$task" ] || continue
    r=$(fm_snooze_field "$f" reminded)
    case "$r" in ''|*[!0-9]*) continue ;; esac
    [ "$r" -le "$latest" ] || latest=$r
  done
  printf '%s' "$latest"
}

# shellcheck disable=SC2034 # FM_SNOOZE_REASON is read by the sourcing caller.
fm_snooze_gate() {  # <task> <class> <identity> <reason> [<crew-state-class>]
  local task=$1 class=$2 identity=$3 reason=$4 known_cls=${5:-}
  local threshold now path cfp cls alert count first snoozed reminded suppressed since
  FM_SNOOZE_REASON=$reason
  threshold=$(fm_snooze_threshold)
  [ "$threshold" -gt 0 ] || return 0
  [ -n "$task" ] || return 0
  now=$(date +%s)
  cfp=$(fm_snooze_cheap_fp "$task")
  cls=${known_cls:-$(fm_snooze_crew_class "$task")}
  fm_snooze_purge_answered "$task" "$cfp" "$cls"
  path=$(fm_snooze_record_path "$task" "$class" "$identity")
  alert=$(printf '%s' "$reason" | LC_ALL=C tr '\t\r\n' '   ' | cut -c 1-300)

  if [ -f "$path" ]; then
    count=$(fm_snooze_field "$path" count)
    first=$(fm_snooze_field "$path" first)
    snoozed=$(fm_snooze_field "$path" snoozed)
    reminded=$(fm_snooze_field "$path" reminded)
    suppressed=$(fm_snooze_field "$path" suppressed)
    case "$count" in ''|*[!0-9]*) count=0 ;; esac
    case "$first" in ''|*[!0-9]*) first=$now ;; esac
    case "$suppressed" in ''|*[!0-9]*) suppressed=0 ;; esac
  else
    count=0 first=$now snoozed='' reminded='' suppressed=0
  fi

  if [ -n "$snoozed" ]; then
    suppressed=$((suppressed + 1))
    case "$reminded" in ''|*[!0-9]*) reminded=$snoozed ;; esac
    if [ $((now - $(fm_snooze_task_reminded "$task"))) -ge 86400 ]; then
      since=$(fm_snooze_when "$snoozed")
      FM_SNOOZE_REASON="${reason%% (*} (snoozed alert reminder: the same alert has repeated $((count + suppressed)) times unanswered, snoozed since $since with $suppressed repeats suppressed; it stays snoozed until the worker writes a status line, firstmate steers it, its state changes, or its PR changes)"
      fm_snooze_write "$path" "$task" "$class" "$identity" "$alert" "$cfp" "$cls" "$count" "$first" "$snoozed" "$now" "$suppressed" || true
      return 0
    fi
    fm_snooze_write "$path" "$task" "$class" "$identity" "$alert" "$cfp" "$cls" "$count" "$first" "$snoozed" "$reminded" "$suppressed" || true
    return 1
  fi

  count=$((count + 1))
  if [ "$count" -ge "$threshold" ]; then
    snoozed=$now
    reminded=$now
    FM_SNOOZE_REASON="$reason [last alert: $count unanswered repeats, further repeats snoozed until something changes]"
  fi
  fm_snooze_write "$path" "$task" "$class" "$identity" "$alert" "$cfp" "$cls" "$count" "$first" "$snoozed" "$reminded" "$suppressed" || true
  return 0
}

# One line per live snooze, for the wake drain and session-start digest. A record
# whose cheap fingerprint no longer matches was answered and is hidden here; the
# gate deletes it on that worker's next evaluation, and a crew state class change
# alone is applied there too, because reading it needs the crew-state reader.
fm_snooze_list() {
  local f task class snoozed suppressed alert
  [ "$(fm_snooze_threshold)" -gt 0 ] || return 0
  for f in "$(fm_snooze_dir)"/*; do
    [ -f "$f" ] || continue
    case "$f" in *.tmp.*) continue ;; esac
    snoozed=$(fm_snooze_field "$f" snoozed)
    [ -n "$snoozed" ] || continue
    task=$(fm_snooze_field "$f" task)
    [ -n "$task" ] || continue
    [ "$(fm_snooze_field "$f" cfp)" = "$(fm_snooze_cheap_fp "$task")" ] || continue
    class=$(fm_snooze_field "$f" class)
    suppressed=$(fm_snooze_field "$f" suppressed)
    alert=$(fm_snooze_field "$f" alert)
    printf '%s\t%s\t%s\t%s\t%s\n' "$task" "$class" "$snoozed" "${suppressed:-0}" "$alert"
  done
}

fm_snooze_clear_task() {  # <task>
  local part f
  part=$(fm_snooze_task_part "$1")
  for f in "$(fm_snooze_dir)/$part".*; do
    [ -f "$f" ] || continue
    [ "$(fm_snooze_field "$f" task)" = "$1" ] && rm -f "$f"
  done
  return 0
}
