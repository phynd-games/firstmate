#!/usr/bin/env bash
# fm-control.sh exit --if-idle: the idle-only stop the low-memory policy uses
# to free memory (bin/fm-memory-queue.sh reclaim).
#
# Driven through the real spawn and control owners against the stateful fake
# Herdr shared with the launch-record suites, so the worker under test was
# really launched, really registered, and really carries the activity record
# the control plane reads. Each case proves both the verdict and what reached
# the worker's pane: an idle-only stop may send the exit command to a provably
# idle agent and must send nothing at all to any other.
set -u
# shellcheck source=tests/fm-launch-spawn.test.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-launch-spawn.test.sh" fixture-library

set_activity() {  # <busy|idle|unknown>: what the harness's own lifecycle hook records
  "$ROOT/bin/fm-busy-event.sh" apply "$CASE_DIR/home/state" "$CASE_ID" "$1" --current-gen \
    --source claude-hook --event "set-$1" >/dev/null || fail "the worker's activity could not be set to $1"
}

# launch_worker <case> <id>: a claude worker that registered, finished its
# launch turn, and reads idle.
launch_worker() {
  new_case "$1" "$2"
  printf idle > "$CASE_DIR/fake/agent-on-enter"
  FM_SPAWN_READY_SECS=3 spawn --harness claude
  expect_code 0 "$SPAWN_RC" "the worker fixture must launch: $SPAWN_OUT"
  set_activity idle
  : > "$CASE_DIR/fake/log"
}

# Everything typed or keyed into a pane since the log was last cleared.
pane_input() {
  fake_log | grep -E 'pane (send-text|send-keys|run)' || true
}

agent_running() {
  [ "$(jq '.agent_status | length' "$CASE_DIR/fake/state.json")" -gt 0 ]
}

control() {  # <args...> -> output in $out, status in $rc
  rc=0
  out=$(in_case "$ROOT/bin/fm-control.sh" "$CASE_ID" "$@" 2>&1) || rc=$?
}

test_if_idle_stops_an_idle_agent() {
  launch_worker ifidle-stop idle1
  control exit --if-idle
  expect_code 0 "$rc" "an idle agent should be stopped"$'\n'"$out"
  assert_contains "$out" "stopped idle1" "the outcome should say the agent was stopped"
  assert_contains "$(pane_input)" "/exit" "the exit command should reach an idle agent"
  agent_running && fail "the idle agent should no longer be running"
  [ "$(record launch.phase)" = stopped ] || fail "the stop should be recorded"
  [ -d "$CASE_DIR/wt" ] || fail "stopping the agent must keep its worktree"
  [ -f "$CASE_DIR/home/state/idle1.meta" ] || fail "stopping the agent must keep its task record"
  [ "$(fake_tabs)" -eq 1 ] || fail "stopping the agent must keep its endpoint"
  pass "fm-control exit --if-idle: an idle agent is stopped and its worktree, record, and endpoint are kept"
}

test_if_idle_refuses_a_busy_agent_without_sending_anything() {
  launch_worker ifidle-busy busy1
  set_activity busy
  control exit --if-idle
  expect_code 3 "$rc" "a busy agent must be refused with the not-idle code"$'\n'"$out"
  assert_contains "$out" "is not idle" "the refusal should say the agent is not idle"
  [ -z "$(pane_input)" ] || fail "nothing may be sent to a busy agent, got: $(pane_input)"
  agent_running || fail "the busy agent must still be running"
  [ "$(record launch.phase)" = ready ] || fail "a refused stop must not change the launch record"
  pass "fm-control exit --if-idle: a busy agent is refused before a single byte is sent"
}

test_if_idle_refuses_when_activity_is_unknown() {
  launch_worker ifidle-unknown unk1
  set_activity unknown
  control exit --if-idle
  expect_code 3 "$rc" "an agent with no idle proof must be refused"$'\n'"$out"
  [ -z "$(pane_input)" ] || fail "nothing may be sent to an agent of unknown activity, got: $(pane_input)"
  agent_running || fail "the agent of unknown activity must still be running"
  pass "fm-control exit --if-idle: an agent whose activity cannot be proven idle is refused"
}

test_if_idle_dry_run_sends_nothing() {
  launch_worker ifidle-dry dry1
  control exit --if-idle --dry-run
  expect_code 0 "$rc" "a dry run on an idle agent should succeed"$'\n'"$out"
  assert_contains "$out" "would-stop dry1" "the dry run should report what it would do"
  [ -z "$(pane_input)" ] || fail "a dry run must send nothing, got: $(pane_input)"
  agent_running || fail "a dry run must leave the agent running"
  [ "$(record launch.phase)" = ready ] || fail "a dry run must not change the launch record"
  set_activity busy
  control exit --if-idle --dry-run
  expect_code 3 "$rc" "a dry run on a busy agent should report not-idle"
  [ -z "$(pane_input)" ] || fail "a dry run on a busy agent must send nothing"
  pass "fm-control exit --if-idle --dry-run: reports the verdict and sends nothing"
}

test_if_idle_on_a_stopped_agent_is_idempotent() {
  launch_worker ifidle-stopped gone1
  control exit --if-idle
  expect_code 0 "$rc" "the first stop should succeed"$'\n'"$out"
  : > "$CASE_DIR/fake/log"
  control exit --if-idle
  expect_code 0 "$rc" "an already-stopped agent is success"$'\n'"$out"
  assert_contains "$out" "already-stopped gone1" "the outcome should say it was already stopped"
  [ -z "$(pane_input)" ] || fail "an already-stopped agent must receive nothing"
  pass "fm-control exit --if-idle: an already-stopped agent is idempotent success"
}

test_if_idle_flags_are_scoped() {
  launch_worker ifidle-flags flag1
  control exit --dry-run
  expect_code 1 "$rc" "--dry-run without --if-idle should be refused"
  assert_contains "$out" "valid only with --if-idle" "the refusal should name the missing flag"
  control interrupt --if-idle
  expect_code 1 "$rc" "--if-idle should not apply to interrupt"
  assert_contains "$out" "apply to 'exit' only" "the refusal should scope the flags"
  control relaunch --if-idle --note "carry on"
  expect_code 1 "$rc" "--if-idle should not apply to relaunch"
  [ -z "$(pane_input)" ] || fail "a refused flag combination must send nothing"
  agent_running || fail "a refused flag combination must leave the agent running"
  pass "fm-control: --if-idle and --dry-run belong to exit only, and --dry-run needs --if-idle"
}

# The low-memory policy's whole stop path against the real control plane. Only
# the worker's current-state read is substituted, so the eligibility rules, the
# idle-only stop, and the resume all run for real.
reclaim() {  # -> output in $out, status in $rc
  local crew="$CASE_DIR/crew-state"
  printf '#!/usr/bin/env bash\nprintf "state: done · source: status-log · finished\\n"\n' > "$crew"
  chmod +x "$crew"
  rc=0
  out=$(FM_MEMORY_QUEUE_ROOT="$CASE_DIR/queue" FM_MEMORY_QUEUE_TEST_CREW_STATE="$crew" \
    FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_MEMSIZE_BYTES=51539607552 \
    FM_MEMORY_GATE_TEST_SWAP_USED_MB=30000 FM_MEMORY_GATE_TEST_PRESSURE=normal \
    FM_AUTONOMOUS_MODE_TEST_NOW=1796493600 \
    in_case "$ROOT/bin/fm-memory-queue.sh" reclaim --apply 2>&1) || rc=$?
}

finish_worker() {  # the worker wrote its report and said it was done
  mkdir -p "$CASE_DIR/home/data/$CASE_ID"
  printf '# report\n\nDone.\n' > "$CASE_DIR/home/data/$CASE_ID/report.md"
  printf 'done: finished\n' >> "$CASE_DIR/home/state/$CASE_ID.status"
}

test_memory_reclaim_stops_an_idle_worker_and_it_can_be_resumed() {
  local first
  launch_worker reclaim-idle rec1
  finish_worker
  first=$(record launch.id)
  reclaim
  expect_code 0 "$rc" "reclaim should succeed"$'\n'"$out"
  assert_contains "$out" "stopped rec1" "an idle, finished worker should be stopped"$'\n'"$out"
  assert_contains "$out" "FM_MEMORY_RECLAIM: mode=autonomous applied=1 stopped=1" "the summary should count the stop"
  agent_running && fail "the reclaimed worker's agent should no longer be running"
  [ "$(record launch.phase)" = stopped ] || fail "the stop should be recorded"
  [ -d "$CASE_DIR/wt" ] || fail "the worker's worktree must be kept"
  [ -f "$CASE_DIR/home/state/rec1.meta" ] || fail "the worker's task record must be kept"
  [ -f "$CASE_DIR/home/data/rec1/brief.md" ] || fail "the worker's brief must be kept"
  [ -f "$CASE_DIR/home/state/rec1.memory-reclaim" ] || fail "the stop should be marked for the resume"
  [ "$(fake_tabs)" -eq 1 ] || fail "the worker's endpoint must be kept"
  # The resume path the policy relies on.
  printf idle > "$CASE_DIR/fake/agent-on-enter"
  out=$(FM_SPAWN_READY_SECS=3 in_case "$ROOT/bin/fm-control.sh" rec1 relaunch --note "memory recovered; carry on" 2>&1) \
    || fail "a worker stopped to free memory must be resumable: $out"
  assert_contains "$out" "relaunched rec1" "the resume should report success"
  [ "$(record launch.id)" != "$first" ] || fail "the resume should be a new launch of the same task"
  agent_running || fail "the resumed worker's agent should be running"
  [ ! -e "$CASE_DIR/home/state/rec1.memory-reclaim" ] || fail "a resumed worker must no longer be marked as stopped for memory"
  pass "memory reclaim stops an idle finished worker through the real control plane, keeps everything, and it resumes"
}

test_memory_reclaim_sends_nothing_to_a_busy_worker() {
  launch_worker reclaim-busy rec2
  finish_worker
  set_activity busy
  reclaim
  expect_code 0 "$rc" "reclaim with nothing safe to stop should still succeed"$'\n'"$out"
  assert_contains "$out" "skip rec2: it may be working" "a busy worker must be skipped"$'\n'"$out"
  assert_contains "$out" "stopped=0" "nothing should be stopped"
  [ -z "$(pane_input)" ] || fail "nothing at all may be sent to a busy worker, got: $(pane_input)"
  agent_running || fail "the busy worker must still be running"
  [ ! -e "$CASE_DIR/home/state/rec2.memory-reclaim" ] || fail "a worker left running must not be marked as stopped"
  pass "memory reclaim through the real control plane sends nothing to a busy worker"
}

test_if_idle_stops_an_idle_agent
test_if_idle_refuses_a_busy_agent_without_sending_anything
test_if_idle_refuses_when_activity_is_unknown
test_if_idle_dry_run_sends_nothing
test_if_idle_on_a_stopped_agent_is_idempotent
test_if_idle_flags_are_scoped
test_memory_reclaim_stops_an_idle_worker_and_it_can_be_resumed
test_memory_reclaim_sends_nothing_to_a_busy_worker
