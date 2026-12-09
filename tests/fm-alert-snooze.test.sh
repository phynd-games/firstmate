#!/usr/bin/env bash
# tests/fm-alert-snooze.test.sh - the repeat-alert snooze (bin/fm-alert-snooze-lib.sh).
#
# Two layers, both in isolated temp homes (never this live home's watcher):
#   1. the gate itself, each call a fresh bash process so the counter surviving a
#      watcher restart is proved by construction: the 5th unanswered repeat is
#      delivered once with a last-alert marker, the 6th and later are silent,
#      each of a new status line / a steer / a crew state change / a PR change
#      re-arms it, a drain acknowledgement does not, a different alert and the
#      first occurrence are never snoozed, a threshold of 1 acts as 2, and the
#      daily reminder fires at most once per day per worker, which also gets one
#      SNOOZED row however many of its alerts are snoozed.
#   2. the real bin/fm-watch.sh, bin/fm-wake-drain.sh and bin/fm-session-start.sh:
#      a captain-held re-surface goes quiet after the threshold, a steer re-arms
#      it, the SNOOZED section appears in the drain and the digest, and a repeated
#      done/blocked signal is never snoozed.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
LIB="$ROOT/bin/fm-alert-snooze-lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-alert-snooze-tests)

# --- layer 1: the gate ------------------------------------------------------

new_home() {  # <name> -> prints the isolated state dir
  local dir=$TMP_ROOT/$1
  mkdir -p "$dir/state" "$dir/bin"
  # shellcheck disable=SC2016 # the fake crew-state script expands its own command substitution.
  printf '#!/usr/bin/env bash\nprintf "state: %%s · source: fake\\n" "$(cat "%s/crewclass" 2>/dev/null || echo working)"\n' "$dir" > "$dir/bin/fm-crew-state.sh"
  chmod +x "$dir/bin/fm-crew-state.sh"
  : > "$dir/state/w1.status"
  printf 'window=t:w1\nkind=ship\npr=https://github.com/o/r/pull/7\npr_head=%s\n' "$(printf 'a%.0s' $(seq 1 40))" > "$dir/state/w1.meta"
  printf '%s\n' "$dir/state"
}

# gate <state> <task> <identity> <reason> [env assignments...]; fresh process each
# call. Prints "<rc>|<delivered text>".
gate() {
  local state=$1 task=$2 identity=$3 reason=$4
  shift 4
  # shellcheck disable=SC2016 # the inner bash expands its own arguments.
  env "$@" STATE="$state" FM_CREW_STATE_BIN="$(dirname "$state")/bin/fm-crew-state.sh" \
    bash -c '. "$1"; if fm_snooze_gate "$2" stale "$3" "$4"; then rc=0; else rc=1; fi; printf "%s|%s\n" "$rc" "$FM_SNOOZE_REASON"' _ "$LIB" "$task" "$identity" "$reason"
}

rc_of() { printf '%s' "${1%%|*}"; }
text_of() { printf '%s' "${1#*|}"; }

ALERT='stale: t:w1 (paused 3600s, awaiting external - declared pause)'
ID=$(bash -c '. "$1"; fm_snooze_identity "$2"' _ "$LIB" "$ALERT")

# Feed <n> identical unanswered alerts and leave the results in R1..Rn.
feed() {  # <state> <n> [env...]
  local state=$1 n=$2 i=1
  shift 2
  while [ "$i" -le "$n" ]; do
    eval "R$i=\$(gate \"\$state\" w1 \"\$ID\" \"\$ALERT\" \"\$@\")"
    i=$((i + 1))
  done
}

test_threshold_delivers_five_then_silences() {
  local state
  state=$(new_home threshold)
  feed "$state" 8
  [ "$(rc_of "$R1")" = 0 ] && [ "$(text_of "$R1")" = "$ALERT" ] || fail "the first occurrence was not delivered untouched: $R1"
  for r in "$R2" "$R3" "$R4"; do
    [ "$(rc_of "$r")" = 0 ] && [ "$(text_of "$r")" = "$ALERT" ] || fail "repeats before the threshold must deliver untouched: $r"
  done
  [ "$(rc_of "$R5")" = 0 ] || fail "the 5th unanswered repeat was not delivered"
  case "$(text_of "$R5")" in
    "$ALERT [last alert: "*"further repeats snoozed until something changes]") ;;
    *) fail "the 5th delivery lacks the last-alert marker: $R5" ;;
  esac
  for r in "$R6" "$R7" "$R8"; do
    [ "$(rc_of "$r")" = 1 ] || fail "the 6th and later unanswered repeats must be silent: $r"
  done
  pass "the 5th unanswered repeat is delivered once with the last-alert marker and the 6th and later are silent"
}

test_age_counters_do_not_split_an_identity() {
  local state i out
  state=$(new_home age-counters)
  for i in 1 2 3 4 5 6; do
    out=$(gate "$state" w1 "$(bash -c '. "$1"; fm_snooze_identity "$2"' _ "$LIB" "stale: t:w1 (paused ${i}000s, awaiting external)")" \
      "stale: t:w1 (paused ${i}000s, awaiting external)")
  done
  [ "$(rc_of "$out")" = 1 ] || fail "growing age counters split one alert into six identities: $out"
  pass "age counters in the reason do not split an alert identity"
}

test_threshold_is_configurable() {
  local state a b c
  state=$(new_home configurable)
  a=$(gate "$state" w1 "$ID" "$ALERT" FM_ALERT_SNOOZE_AFTER=2)
  b=$(gate "$state" w1 "$ID" "$ALERT" FM_ALERT_SNOOZE_AFTER=2)
  c=$(gate "$state" w1 "$ID" "$ALERT" FM_ALERT_SNOOZE_AFTER=2)
  [ "$(rc_of "$a")" = 0 ] || fail "threshold 2 snoozed the first occurrence"
  case "$(text_of "$b")" in *"[last alert:"*) ;; *) fail "threshold 2 did not mark the 2nd as the last alert: $b" ;; esac
  [ "$(rc_of "$c")" = 1 ] || fail "threshold 2 did not silence the 3rd"
  state=$(new_home disabled)
  feed "$state" 9 FM_ALERT_SNOOZE_AFTER=0
  [ "$(rc_of "$R9")" = 0 ] && [ "$(text_of "$R9")" = "$ALERT" ] || fail "threshold 0 must disable snoozing: $R9"
  pass "the threshold is configurable and 0 disables snoozing"
}

test_threshold_of_one_is_raised_to_two() {
  local state a b c
  state=$(new_home threshold-one)
  a=$(gate "$state" w1 "$ID" "$ALERT" FM_ALERT_SNOOZE_AFTER=1)
  b=$(gate "$state" w1 "$ID" "$ALERT" FM_ALERT_SNOOZE_AFTER=1)
  c=$(gate "$state" w1 "$ID" "$ALERT" FM_ALERT_SNOOZE_AFTER=1)
  [ "$(rc_of "$a")" = 0 ] && [ "$(text_of "$a")" = "$ALERT" ] || fail "threshold 1 marked or silenced the first occurrence: $a"
  case "$(text_of "$b")" in *"[last alert:"*) ;; *) fail "threshold 1 did not act as 2 on the 2nd occurrence: $b" ;; esac
  [ "$(rc_of "$c")" = 1 ] || fail "threshold 1 did not silence the 3rd occurrence: $c"
  pass "a threshold of 1 is raised to 2"
}

# Each answer, applied after the alert is already snoozed, must re-arm it: the
# next occurrence delivers untouched as a fresh first occurrence.
assert_rearms() {  # <label> <state>
  local label=$1 state=$2 first again
  first=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$first")" = 0 ] && [ "$(text_of "$first")" = "$ALERT" ] \
    || fail "$label: the snooze did not end: $first"
  feed "$state" 3
  [ "$(rc_of "$R3")" = 0 ] && [ "$(text_of "$R3")" = "$ALERT" ] || fail "$label: the count did not restart from one"
  again=$(gate "$state" w1 "$ID" "$ALERT")
  case "$(text_of "$again")" in *"[last alert:"*) ;; *) fail "$label: the restarted count did not reach the threshold on the 5th: $again" ;; esac
}

test_each_answer_rearms() {
  local state
  state=$(new_home answer-status); feed "$state" 6
  printf 'working: picked it back up\n' >> "$state/w1.status"
  assert_rearms "a new status line" "$state"

  state=$(new_home answer-steer); feed "$state" 6
  mkdir -p "$state/w1.inbox"; printf 'steer\n' > "$state/w1.inbox/001.msg"
  assert_rearms "a firstmate steer" "$state"

  state=$(new_home answer-state); feed "$state" 6
  printf 'parked\n' > "$(dirname "$state")/crewclass"
  assert_rearms "a crew state change" "$state"

  state=$(new_home answer-pr-head); feed "$state" 6
  sed -i.bak "s/^pr_head=.*/pr_head=$(printf 'b%.0s' $(seq 1 40))/" "$state/w1.meta"
  assert_rearms "a PR head change" "$state"

  state=$(new_home answer-pr-merged); feed "$state" 6
  printf 'https://github.com/o/r/pull/7\n' > "$state/w1.pr-poll-merge-notified"
  assert_rearms "a PR state change" "$state"
  pass "a new status line, a steer, a crew state change, and a PR head or state change each re-arm a snoozed alert"
}

test_a_steer_already_handled_still_counts_as_the_one_answer() {
  local state
  state=$(new_home handled-steer); feed "$state" 6
  mkdir -p "$state/w1.inbox/handled"; printf 'steer\n' > "$state/w1.inbox/handled/001.msg"
  assert_rearms "a steer the worker already acknowledged" "$state"
  pass "a steer already moved to handled/ is still a steer"
}

test_unanswered_alert_stays_snoozed_across_noise() {
  local state r
  state=$(new_home noise); feed "$state" 6
  : > "$state/w1.turn-ended"; : > "$state/.wake-queue"; : > "$state/unrelated.status"
  r=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$r")" = 1 ] || fail "unrelated file churn ended a snooze: $r"
  pass "unrelated churn does not end a snooze"
}

test_other_alerts_and_workers_are_never_snoozed() {
  local state other
  state=$(new_home others); feed "$state" 7
  other=$(gate "$state" w1 "other-identity" "stale: t:w1 (idle, a different alert)")
  [ "$(rc_of "$other")" = 0 ] && [ "$(text_of "$other")" = "stale: t:w1 (idle, a different alert)" ] \
    || fail "a different alert for a snoozed worker was suppressed or marked: $other"
  : > "$state/w2.status"
  other=$(gate "$state" w2 "$ID" "$ALERT")
  [ "$(rc_of "$other")" = 0 ] && [ "$(text_of "$other")" = "$ALERT" ] \
    || fail "another worker's first occurrence of the same alert was suppressed: $other"
  other=$(gate "$state" "" "$ID" "$ALERT")
  [ "$(rc_of "$other")" = 0 ] || fail "an alert with no worker identity must deliver"
  pass "a first occurrence, a different alert, another worker, and a worker-less alert are never snoozed"
}

test_counter_survives_a_watcher_restart() {
  local state r
  state=$(new_home restart)
  feed "$state" 3
  # A watcher restart is a fresh process; every gate call above and below is one.
  r=$(gate "$state" w1 "$ID" "$ALERT"); r=$(gate "$state" w1 "$ID" "$ALERT")
  case "$(text_of "$r")" in *"[last alert:"*) ;; *) fail "the count was lost across restarts: $r" ;; esac
  r=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$r")" = 1 ] || fail "the snooze was lost across a restart: $r"
  [ -d "$state/.alert-snooze" ] || fail "snooze state is not home-scoped under state/"
  pass "the unanswered count and the snooze survive watcher restarts"
}

test_daily_reminder_fires_at_most_once_per_day() {
  local state rec r
  state=$(new_home reminder); feed "$state" 6
  r=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$r")" = 1 ] || fail "a reminder fired before a day passed: $r"
  rec=$(ls "$state/.alert-snooze/"w1.*)
  sed -i.bak "s/^reminded=.*/reminded=$(( $(date +%s) - 90000 ))/" "$rec"
  rm -f "$rec.bak"
  r=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$r")" = 0 ] || fail "no reminder after a day: $r"
  case "$(text_of "$r")" in
    "stale: t:w1 (snoozed alert reminder: "*"repeats suppressed"*) ;;
    *) fail "the reminder is not one digest-style line naming the snooze: $r" ;;
  esac
  case "$(text_of "$r")" in *"[last alert:"*) fail "the reminder re-sent the full alert" ;; esac
  r=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$r")" = 1 ] || fail "a second reminder fired inside one day: $r"
  pass "the daily reminder fires at most once per day per snoozed alert"
}

OTHER_ALERT='stale: t:w1 (idle, possible wedge)'

backdate_reminders() {  # <state> <task>
  local rec
  for rec in "$1/.alert-snooze/$2".*; do
    sed -i.bak "s/^reminded=.*/reminded=$(( $(date +%s) - 90000 ))/" "$rec"
    rm -f "$rec.bak"
  done
}

test_two_snoozes_on_one_worker_share_one_reminder_and_one_row() {
  local state i r a b out rows
  state=$(new_home two-snoozes); feed "$state" 6
  for i in 1 2 3 4 5 6; do r=$(gate "$state" w1 "$OTHER_ALERT" "$OTHER_ALERT"); done
  [ "$(rc_of "$r")" = 1 ] || fail "the second alert did not snooze: $r"
  : > "$state/w2.status"
  for i in 1 2 3 4 5 6; do r=$(gate "$state" w2 "$ID" "$ALERT"); done
  backdate_reminders "$state" w1
  a=$(gate "$state" w1 "$ID" "$ALERT")
  b=$(gate "$state" w1 "$OTHER_ALERT" "$OTHER_ALERT")
  [ "$(rc_of "$a")" = 0 ] || fail "no reminder for a worker snoozed a day: $a"
  [ "$(rc_of "$b")" = 1 ] || fail "a worker with two snoozed alerts got two reminders in one day: $b"
  a=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$a")" = 1 ] || fail "a second reminder fired for the worker inside one day: $a"
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null)
  rows=$(printf '%s\n' "$out" | sed -n '/^SNOOZED/,$p' | sed 1d)
  [ "$(printf '%s\n' "$rows" | grep -c '^w1 ')" -eq 1 ] || fail "a worker with two snoozes must have one SNOOZED row: $out"
  printf '%s\n' "$rows" | grep '^w1 ' | grep -F 'awaiting external' | grep -F 'possible wedge' | grep -F 'snoozed since' >/dev/null \
    || fail "the worker's SNOOZED row does not list both alerts with since-when: $out"
  [ "$(printf '%s\n' "$rows" | grep -c '^w2 ')" -eq 1 ] || fail "another worker's snooze is not its own SNOOZED row: $out"
  pass "two snoozes on one worker share one daily reminder and one SNOOZED row"
}

# gate_known <state> <class-word>: the gate given the crew class, with a reader
# that records every spawn so the test can prove none happened.
gate_known() {
  local state=$1 cls=$2 spy
  spy="$(dirname "$state")/bin/spy-crew-state.sh"
  printf '#!/usr/bin/env bash\n: >> "%s/spawned"\nprintf "state: working\\n"\n' "$(dirname "$state")" > "$spy"
  chmod +x "$spy"
  # shellcheck disable=SC2016 # the inner bash expands its own arguments.
  STATE="$state" FM_CREW_STATE_BIN="$spy" \
    bash -c '. "$1"; if fm_snooze_gate "$2" stale "$3" "$4" "$5"; then rc=0; else rc=1; fi; printf "%s|%s\n" "$rc" "$FM_SNOOZE_REASON"' _ "$LIB" w1 "$ID" "$ALERT" "$cls"
}

test_a_known_crew_class_is_used_without_reading_it_again() {
  local state i r
  state=$(new_home known-class)
  for i in 1 2 3 4 5 6; do r=$(gate_known "$state" "done"); done
  [ "$(rc_of "$r")" = 1 ] || fail "a caller-supplied crew class did not snooze the 6th repeat: $r"
  [ ! -e "$(dirname "$state")/spawned" ] || fail "the gate read the crew state although the caller supplied it"
  r=$(gate_known "$state" failed)
  [ "$(rc_of "$r")" = 0 ] && [ "$(text_of "$r")" = "$ALERT" ] || fail "a changed caller-supplied crew class did not re-arm: $r"
  pass "a caller-supplied crew class drives the gate without a second crew-state read"
}

test_disabling_snoozes_hides_old_snoozed_rows() {
  local state out
  state=$(new_home disabled-after-snooze); feed "$state" 6
  out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null)
  printf '%s\n' "$out" | grep -F 'SNOOZED' >/dev/null || fail "a live snooze was not listed before disabling: $out"
  out=$(FM_ALERT_SNOOZE_AFTER=0 FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null)
  printf '%s\n' "$out" | grep -F 'SNOOZED' >/dev/null && fail "the drain listed a snooze while snoozing is disabled: $out"
  pass "with snoozing disabled the drain lists no SNOOZED rows"
}

test_drain_acknowledgement_is_not_an_answer() {
  local state err seq gen r
  state=$(new_home drain-ack); feed "$state" 5
  err="$state/.drain.err"
  STATE="$state" bash -c '. "$1"; fm_wake_append stale t:w1 "stale: t:w1 (queued)"' _ "$ROOT/bin/fm-wake-lib.sh" 2>/dev/null \
    || FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append stale t:w1 "stale: t:w1 (queued)"' _ "$ROOT/bin/fm-wake-lib.sh"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err"
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$seq" ] && [ -n "$gen" ] || fail "the drain did not ask for an acknowledgement: $(cat "$err")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1 \
    || fail "the drain acknowledgement failed"
  r=$(gate "$state" w1 "$ID" "$ALERT")
  [ "$(rc_of "$r")" = 1 ] || fail "a wake-queue acknowledgement ended the snooze: $r"
  pass "a wake-queue drain acknowledgement is bookkeeping, not an answer"
}

# --- layer 2: the real watcher, drain, and digest ----------------------------

HELD_WINDOW="test:fm-held"
HELD_KEY=$(printf '%s' "$HELD_WINDOW" | tr ':/.' '___')

backdate() {  # <path> <seconds>
  local back
  back=$(( $(date +%s) - $2 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$1"
  else touch -m -d "@$back" "$1"; fi
}

# A captain-held worker on a dead agent: the declared-wait re-surface is the
# bounded repeat alert this feature snoozes.
held_world() {  # <name>
  local dir state fakebin statusf
  dir=$(make_case "$1"); state="$dir/state"; fakebin="$dir/fakebin"; statusf="$state/held.status"
  printf 'idle bare shell after captain-held transfer\n' > "$dir/pane.txt"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$HELD_WINDOW" > "$state/held.meta"
  printf 'captain-held [key=route]: tracked by held-decision-route\n' > "$statusf"
  backdate "$statusf" 500
  printf '%s' "$(seen_sig_of "$statusf")" > "$state/.seen-held_status"
  printf '%s' "$(hash_text "idle bare shell after captain-held transfer")" > "$state/.hash-$HELD_KEY"
  printf '1\n' > "$state/.count-$HELD_KEY"
  printf '%s\n' "$dir"
}

# Helpers mirrored from tests/fm-watch-triage.test.sh so a primed .seen-* marker
# matches exactly what the watcher records for an already-reported status file.
file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

size_of() { LC_ALL=C wc -c < "$1" | tr -d '[:space:]'; }

seen_sig_of() {
  local reported size ident
  reported=$(status_observed_signature "$1")
  size=$(size_of "$1")
  ident=$(_fm_open_decisions_file_ident "$1")
  printf 'v2\t%s\t%s@%s' "$reported" "$size" "$ident"
}

# 0 once <pid>'s watcher completed a whole poll cycle, 1 if it exited first.
wait_poll_cycle() {  # <state> <pid>
  local state=$1 pid=$2 beat first now i=0 limit=300
  beat="$state/.last-watcher-beat"
  rm -f "$beat"
  first=""
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    first=$(file_mtime "$beat")
    [ -n "$first" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    now=$(file_mtime "$beat")
    if [ -n "$now" ] && [ "$now" != "$first" ]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# One watcher round. Returns 0 when the round delivered a stale wake for the held
# worker, 1 when it stayed silent about it. The round's own recovery bookkeeping
# (a killed watcher leaves a recovery marker the next one announces as
# `check: rearm-resurface`, which is not a worker alert) is acknowledged through
# the real drain afterwards, so only the worker alert is judged.
held_round() {  # <dir> [extra env...]
  local dir=$1 pid state="$1/state" out
  shift
  out="$dir/round.out"
  : > "$out"
  rm -f "$state/.paused-resurfaced-$HELD_KEY"
  PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$HELD_WINDOW" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: stopped · source: pane · bare shell' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  if wait_poll_cycle "$state" "$pid"; then
    reap "$pid"
  elif kill -0 "$pid" 2>/dev/null; then
    reap "$pid"
    fail "a watcher round neither completed a poll cycle nor delivered a wake"
  else
    wait "$pid" 2>/dev/null || true
  fi
  cat "$out" >> "$dir/watch.out"
  ack_through_drain "$state"
  grep -F "stale: $HELD_WINDOW" "$out" >/dev/null
}

reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

ack_through_drain() {  # <state>
  local state=$1 err seq gen
  err="$state/.round-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || true
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$seq" ] && [ -n "$gen" ] && FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1 || true
}

test_watcher_goes_quiet_after_five_and_a_steer_rearms() {
  local dir state i delivered=0 silent=0 drain_out
  dir=$(held_world watcher-quiet); state="$dir/state"
  for i in 1 2 3 4 5 6 7; do
    if held_round "$dir"; then delivered=$((delivered + 1)); else silent=$((silent + 1)); fi
    case "$i" in
      4) [ "$delivered" -eq 4 ] || fail "the first four re-surfaces must each wake (delivered=$delivered)" ;;
    esac
  done
  [ "$delivered" -eq 5 ] || fail "expected exactly 5 delivered re-surfaces, got $delivered"
  [ "$silent" -eq 2 ] || fail "expected the 6th and 7th re-surfaces to be silent, got $silent silent"
  grep -F '[last alert:' "$dir/watch.out" >/dev/null || fail "the 5th delivery carried no last-alert marker"
  [ "$(grep -c '\[last alert:' "$dir/watch.out")" -eq 1 ] || fail "the last-alert marker must be delivered exactly once"

  drain_out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null)
  printf '%s\n' "$drain_out" | grep -F 'SNOOZED' >/dev/null || fail "the drain did not print a SNOOZED section: $drain_out"
  printf '%s\n' "$drain_out" | grep -F 'held stale:' | grep -F 'snoozed since' | grep -F 'repeats suppressed' >/dev/null \
    || fail "the SNOOZED line does not name the worker, alert and since-when: $drain_out"

  # A firstmate steer ends the snooze: the next re-surface delivers again.
  mkdir -p "$state/held.inbox"; printf 'steer\n' > "$state/held.inbox/001.msg"
  held_round "$dir" || fail "a steer did not re-arm the snoozed re-surface"
  drain_out=$(FM_STATE_OVERRIDE="$state" "$DRAIN" 2>/dev/null)
  printf '%s\n' "$drain_out" | grep -F 'SNOOZED' >/dev/null && fail "a re-armed alert is still listed as SNOOZED: $drain_out"
  pass "the real watcher delivers five re-surfaces then goes quiet, lists the snooze in the drain, and a steer re-arms it"
}

test_digest_shows_the_snoozed_section() {
  local dir state out
  dir=$(held_world digest-snoozed); state="$dir/state"
  for _ in 1 2 3 4 5 6; do held_round "$dir" || true; done
  mkdir -p "$dir/data" "$dir/config" "$dir/projects"
  out=$(FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SESSION_START_READ_ONLY=1 PATH="$dir/fakebin:$PATH" "$ROOT/bin/fm-session-start.sh" 2>&1) || true
  printf '%s\n' "$out" | grep -F 'SNOOZED' >/dev/null || fail "the session-start digest did not print the SNOOZED section"
  printf '%s\n' "$out" | grep -F 'held stale:' >/dev/null || fail "the digest SNOOZED section does not name the worker alert"
  pass "the session-start digest carries the SNOOZED section"
}

test_repeated_signals_are_never_snoozed() {
  local dir state i delivered=0 verb
  for verb in 'done: shipped' 'blocked: need a credential' 'needs-decision: pick one'; do
    dir=$(make_case "signal-$(printf '%s' "${verb%%:*}")"); state="$dir/state"
    printf 'idle\n' > "$dir/pane.txt"
    printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$HELD_WINDOW" > "$state/held.meta"
    printf '%s\n' "$verb" > "$state/held.status"
    delivered=0
    for i in 1 2 3 4 5 6 7 8; do
      rm -f "$state/.seen-held_status"
      PATH="$dir/fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$HELD_WINDOW" FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
        FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
        FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$dir/watch.out" 2>/dev/null &
      pid=$!
      wait_for_exit "$pid" 100 || { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; fail "a repeated '${verb%%:*}' signal was not delivered on round $i"; }
      delivered=$((delivered + 1))
      ack_through_drain "$state"
    done
    [ "$delivered" -eq 8 ] || fail "a repeated '${verb%%:*}' signal was snoozed"
    [ ! -d "$state/.alert-snooze" ] || [ -z "$(ls "$state/.alert-snooze" 2>/dev/null)" ] \
      || fail "a '${verb%%:*}' signal reached the snooze gate"
  done
  pass "done, blocked, and needs-decision signals are never snoozed, however often they repeat"
}

test_teardown_forgets_a_workers_snoozes() {
  local state
  state=$(new_home teardown); feed "$state" 6
  STATE="$state" bash -c '. "$1"; fm_snooze_clear_task w1' _ "$LIB"
  [ -z "$(ls "$state/.alert-snooze/" 2>/dev/null)" ] || fail "snooze records outlived the worker"
  pass "clearing a worker removes its snooze records"
}

test_threshold_delivers_five_then_silences
test_age_counters_do_not_split_an_identity
test_threshold_is_configurable
test_threshold_of_one_is_raised_to_two
test_each_answer_rearms
test_a_steer_already_handled_still_counts_as_the_one_answer
test_unanswered_alert_stays_snoozed_across_noise
test_other_alerts_and_workers_are_never_snoozed
test_counter_survives_a_watcher_restart
test_daily_reminder_fires_at_most_once_per_day
test_two_snoozes_on_one_worker_share_one_reminder_and_one_row
test_a_known_crew_class_is_used_without_reading_it_again
test_disabling_snoozes_hides_old_snoozed_rows
test_drain_acknowledgement_is_not_an_answer
test_teardown_forgets_a_workers_snoozes
test_watcher_goes_quiet_after_five_and_a_steer_rearms
test_digest_shows_the_snoozed_section
test_repeated_signals_are_never_snoozed

echo "all alert snooze tests passed"
