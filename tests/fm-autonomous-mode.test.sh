#!/usr/bin/env bash
# Behavior tests for bin/fm-autonomous-mode.sh, the one owner of the
# working-hours versus autonomous-mode answer.
#
# The clock is supplied through the script's documented
# FM_AUTONOMOUS_MODE_TEST_NOW variable as an exact instant, and every case reads
# the script's own status line or exit code.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

MODE="$ROOT/bin/fm-autonomous-mode.sh"
TMP_ROOT=$(fm_test_tmproot fm-autonomous-mode)

# Instants in America/Los_Angeles.
FRI_0829_59=1796401799   # Friday 2026-12-04 08:29:59 PST
FRI_0830_00=1796401800   # Friday 2026-12-04 08:30:00 PST
FRI_1659_59=1796432399   # Friday 2026-12-04 16:59:59 PST
FRI_1700_00=1796432400   # Friday 2026-12-04 17:00:00 PST
SAT_1000=1796493600      # Saturday 2026-12-05 10:00 PST
SUMMER_MON_0829=1783351740  # Monday 2026-07-06 08:29 PDT
SUMMER_MON_0830=1783351800  # Monday 2026-07-06 08:30 PDT
SUMMER_MON_1659=1783382340  # Monday 2026-07-06 16:59 PDT
SUMMER_MON_1700=1783382400  # Monday 2026-07-06 17:00 PDT
SPRING_MON_0829=1773070140  # Monday 2026-03-09 08:29 PDT, the day after clocks change
SPRING_MON_0830=1773070200  # Monday 2026-03-09 08:30 PDT

new_config() {  # <name> [lines...] -> echoes a config dir
  local dir="$TMP_ROOT/$1/config"
  mkdir -p "$dir"
  shift
  [ $# -eq 0 ] || printf '%s\n' "$@" > "$dir/autonomous-mode"
  printf '%s\n' "$dir"
}

# mode_at <config-dir> <epoch>: status line in $out, stderr in $err, status in $rc.
mode_at() {
  local errfile="$TMP_ROOT/stderr"
  rc=0
  out=$(FM_AUTONOMOUS_MODE_TEST_NOW="$2" "$MODE" --config "$1" 2>"$errfile") || rc=$?
  err=$(cat "$errfile")
}

field() {  # <name>: one field of the last status line
  printf '%s\n' "$out" | tr ' ' '\n' | sed -n "s/^$1=//p"
}

expect_mode() {  # <config-dir> <epoch> <mode> <msg>
  mode_at "$1" "$2"
  expect_code 0 "$rc" "status should succeed: $err"
  [ "$(field mode)" = "$3" ] || fail "$4: expected $3, got: $out"
}

test_default_window_boundaries() {
  local cfg
  cfg=$(new_config defaults)
  expect_mode "$cfg" "$FRI_0829_59" autonomous "08:29:59 is before working hours"
  expect_mode "$cfg" "$FRI_0830_00" working-hours "08:30:00 is the first working second"
  expect_mode "$cfg" "$FRI_1659_59" working-hours "16:59:59 is the last working second"
  expect_mode "$cfg" "$FRI_1700_00" autonomous "17:00:00 is after working hours"
  [ "$(field source)" = schedule ] || fail "the default answer comes from the schedule: $out"
  [ "$(field timezone)" = America/Los_Angeles ] || fail "the default zone is Pacific: $out"
  [ "$(field working_hours)" = 08:30-17:00 ] || fail "the default window is 08:30-17:00: $out"
  [ "$(field working_days)" = mon,tue,wed,thu,fri ] || fail "the default days are Monday to Friday: $out"
  [ "$(field local_time)" = 2026-12-04T17:00 ] || fail "the local time should be reported: $out"
  [ "$(field local_day)" = fri ] || fail "the local day should be reported: $out"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "status prints exactly one line"
  pass "autonomous mode: the default window is 08:30:00 inclusive to 17:00:00 exclusive, Pacific"
}

test_weekend_is_autonomous() {
  local cfg
  cfg=$(new_config weekend)
  expect_mode "$cfg" "$SAT_1000" autonomous "Saturday mid-morning is not a working day"
  [ "$(field local_day)" = sat ] || fail "the local day should read Saturday: $out"
  cfg=$(new_config weekend-working "working-days=sat,sun")
  expect_mode "$cfg" "$SAT_1000" working-hours "a configured Saturday working day counts"
  expect_mode "$cfg" "$FRI_0830_00" autonomous "Friday is not a working day once the days are changed"
  cfg=$(new_config no-days "working-days=none")
  expect_mode "$cfg" "$FRI_0830_00" autonomous "with no working days every hour is autonomous"
  pass "autonomous mode: non-working days are autonomous, and the working days are configurable"
}

test_window_follows_daylight_saving() {
  local cfg
  cfg=$(new_config dst)
  # The same wall-clock boundary holds in winter (PST) and summer (PDT), though
  # the two instants sit at different UTC times of day.
  expect_mode "$cfg" "$SUMMER_MON_0829" autonomous "08:29 in summer is before working hours"
  expect_mode "$cfg" "$SUMMER_MON_0830" working-hours "08:30 in summer begins working hours"
  expect_mode "$cfg" "$SUMMER_MON_1659" working-hours "16:59 in summer is inside working hours"
  expect_mode "$cfg" "$SUMMER_MON_1700" autonomous "17:00 in summer ends working hours"
  expect_mode "$cfg" "$SPRING_MON_0829" autonomous "08:29 the day after clocks change is before working hours"
  expect_mode "$cfg" "$SPRING_MON_0830" working-hours "08:30 the day after clocks change begins working hours"
  [ $(( (FRI_0830_00 % 86400) - (SUMMER_MON_0830 % 86400) )) -eq 3600 ] \
    || fail "the winter and summer 08:30 instants should differ by one hour of UTC time"
  pass "autonomous mode: the window stays on the Pacific wall clock across daylight-saving changes"
}

test_window_and_zone_are_configurable() {
  local cfg
  cfg=$(new_config window "working-hours=09:00-12:00")
  expect_mode "$cfg" "$FRI_0830_00" autonomous "08:30 is outside a 09:00 start"
  expect_mode "$cfg" $((FRI_0830_00 + 1800)) working-hours "09:00 begins the configured window"
  expect_mode "$cfg" $((FRI_0830_00 + 12600)) autonomous "12:00 ends the configured window"
  # 08:30 Pacific is 11:30 in New York: inside 08:30-17:00 there.
  cfg=$(new_config zone "timezone=America/New_York" "  # a comment" "")
  expect_mode "$cfg" "$FRI_0829_59" working-hours "11:29 New York time is inside working hours"
  [ "$(field timezone)" = America/New_York ] || fail "the configured zone should be reported: $out"
  [ "$(field local_time)" = 2026-12-04T11:29 ] || fail "the local time should be in the configured zone: $out"
  expect_mode "$cfg" "$FRI_1659_59" autonomous "19:59 New York time is after working hours"
  cfg=$(new_config spaced " working-hours = 09:00-12:00 # mornings only")
  expect_mode "$cfg" "$FRI_0830_00" autonomous "spaces and a trailing comment are tolerated"
  [ "$(field working_hours)" = 09:00-12:00 ] || fail "the spaced value should be read: $out"
  pass "autonomous mode: the window, days, and zone come from config/autonomous-mode"
}

test_mode_can_be_pinned() {
  local cfg
  cfg=$(new_config pin-auto "mode=autonomous")
  expect_mode "$cfg" "$FRI_0830_00" autonomous "a pinned autonomous mode holds during working hours"
  [ "$(field source)" = pinned ] || fail "a pinned answer should say so: $out"
  cfg=$(new_config pin-work "mode=working-hours")
  expect_mode "$cfg" "$SAT_1000" working-hours "a pinned working-hours mode holds on a weekend"
  [ "$(field source)" = pinned ] || fail "a pinned answer should say so: $out"
  cfg=$(new_config pin-none "mode=auto")
  expect_mode "$cfg" "$SAT_1000" autonomous "mode=auto follows the schedule"
  [ "$(field source)" = schedule ] || fail "mode=auto is the schedule: $out"
  pass "autonomous mode: config can pin either mode, and mode=auto follows the schedule"
}

test_malformed_config_never_switches_the_mode() {
  local cfg
  cfg=$(new_config malformed "working-hours=17:00-08:30" "working-days=mon,funday" \
    "timezone=Mars/Olympus" "mode=always" "colour=blue")
  expect_mode "$cfg" "$FRI_0830_00" working-hours "malformed lines must leave the defaults in force"
  [ "$(field working_hours)" = 08:30-17:00 ] || fail "an invalid window must be ignored: $out"
  [ "$(field working_days)" = mon,tue,wed,thu,fri ] || fail "invalid days must be ignored: $out"
  [ "$(field timezone)" = America/Los_Angeles ] || fail "an unknown zone must be ignored: $out"
  [ "$(field source)" = schedule ] || fail "an invalid pin must be ignored: $out"
  assert_contains "$err" "ignoring invalid working-hours" "an invalid window should be reported"
  assert_contains "$err" "ignoring invalid working-days" "invalid days should be reported"
  assert_contains "$err" "ignoring unknown timezone" "an unknown zone should be reported"
  assert_contains "$err" "ignoring invalid mode" "an invalid pin should be reported"
  assert_contains "$err" "ignoring unrecognized line" "an unknown key should be reported"
  expect_mode "$cfg" "$FRI_1700_00" autonomous "the default window still ends at 17:00"
  cfg=$(new_config badhours "working-hours=25:00-26:00")
  expect_mode "$cfg" "$FRI_0830_00" working-hours "an impossible time must be ignored"
  cfg=$(new_config traversal "timezone=../../etc/passwd")
  expect_mode "$cfg" "$FRI_0830_00" working-hours "a path is not a zone name"
  [ "$(field timezone)" = America/Los_Angeles ] || fail "a path must never be used as a zone: $out"
  pass "autonomous mode: a malformed setting is reported and ignored, never silently applied"
}

test_unreadable_clock_reports_the_careful_answer() {
  local cfg
  cfg=$(new_config fallback)
  mode_at "$cfg" not-a-time
  expect_code 0 "$rc" "status should still succeed"
  [ "$(field mode)" = working-hours ] || fail "an unreadable clock must report working hours: $out"
  [ "$(field source)" = fallback ] || fail "the fallback should be labelled: $out"
  assert_contains "$err" "could not be read" "the fallback should be explained"
  rc=0
  FM_AUTONOMOUS_MODE_TEST_NOW=not-a-time "$MODE" --config "$cfg" is-autonomous 2>/dev/null || rc=$?
  expect_code 1 "$rc" "an unreadable clock must never read as autonomous"
  cfg=$(new_config fallback-pinned "mode=autonomous")
  mode_at "$cfg" not-a-time
  [ "$(field mode)" = autonomous ] || fail "an explicit pin still holds when the clock cannot be read: $out"
  pass "autonomous mode: when the time cannot be read the answer is working hours, so nothing acts on its own"
}

test_is_autonomous_answers_with_its_exit_code() {
  local cfg rc out
  cfg=$(new_config exitcode)
  rc=0
  out=$(FM_AUTONOMOUS_MODE_TEST_NOW="$FRI_1700_00" "$MODE" --config "$cfg" is-autonomous 2>&1) || rc=$?
  expect_code 0 "$rc" "17:00 should answer autonomous"
  [ -z "$out" ] || fail "is-autonomous prints nothing, got: $out"
  rc=0
  out=$(FM_AUTONOMOUS_MODE_TEST_NOW="$FRI_0830_00" "$MODE" --config "$cfg" is-autonomous 2>&1) || rc=$?
  expect_code 1 "$rc" "08:30 should answer working hours"
  [ -z "$out" ] || fail "is-autonomous prints nothing, got: $out"
  pass "autonomous mode: is-autonomous is silent and answers 0 or 1"
}

test_usage_errors_and_real_clock() {
  local cfg rc out
  cfg=$(new_config usage)
  rc=0; out=$("$MODE" --config "$cfg" sometimes 2>&1) || rc=$?
  expect_code 2 "$rc" "an unknown verb is a usage error"
  rc=0; out=$("$MODE" --config 2>&1) || rc=$?
  expect_code 2 "$rc" "--config needs a value"
  rc=0; out=$("$MODE" --config "$cfg" status is-autonomous 2>&1) || rc=$?
  expect_code 2 "$rc" "two verbs are a usage error"
  rc=0; out=$("$MODE" --help 2>&1) || rc=$?
  expect_code 0 "$rc" "--help should succeed"
  assert_contains "$out" "is-autonomous" "help should describe the verbs"
  # With no injected time the real clock is read and a schedule answer comes back.
  rc=0; out=$(env -u FM_AUTONOMOUS_MODE_TEST_NOW "$MODE" --config "$cfg" 2>&1) || rc=$?
  expect_code 0 "$rc" "status on the real clock should succeed"
  [ "$(field source)" = schedule ] || fail "the real clock should give a schedule answer: $out"
  case "$(field mode)" in autonomous|working-hours) ;; *) fail "unexpected mode: $out" ;; esac
  pass "autonomous mode: usage errors exit 2, and the real clock yields a schedule answer"
}

test_default_window_boundaries
test_weekend_is_autonomous
test_window_follows_daylight_saving
test_window_and_zone_are_configurable
test_mode_can_be_pinned
test_malformed_config_never_switches_the_mode
test_unreadable_clock_reports_the_careful_answer
test_is_autonomous_answers_with_its_exit_code
test_usage_errors_and_real_clock
