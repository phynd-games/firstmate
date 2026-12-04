#!/usr/bin/env bash
# Behavior tests for the spawn memory gate (bin/fm-memory-gate.sh, called by
# bin/fm-spawn.sh for fresh ship and scout spawns).
#
# Readings are injected through the gate's documented FM_MEMORY_GATE_TEST_*
# variables, so no real memory squeeze is needed. The gate is driven through its
# own CLI for the full signal and setting matrix, and through fm-spawn.sh for
# the integration guarantees: a refusal creates nothing and leaves the backlog
# item queued, the skip flag and batch dispatch carry through, and --relaunch
# and --secondmate are never gated. FM_BACKEND is pinned empty so a start that
# passes the gate stops at the backend-identity refusal, before any endpoint or
# worktree exists, and these tests create neither.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-memory-gate.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-memory-gate)
REFUSED=75
GIB=1073741824

# gate <swap_mb> <pressure> [extra gate args...]: stdout+stderr, status in $rc.
gate() {
  local swap=$1 pressure=$2
  shift 2
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Darwin \
    FM_MEMORY_GATE_TEST_SWAP_USED_MB="$swap" \
    FM_MEMORY_GATE_TEST_PRESSURE="$pressure" \
    "$GATE" --task memgate-a-k3 "$@" 2>&1) || rc=$?
}

new_config() {
  local dir
  dir=$(mktemp -d "$TMP_ROOT/config.XXXXXX")
  printf '%s\n' "$1" > "$dir/memory-gate"
  printf '%s\n' "$dir"
}

test_healthy_readings_proceed_silently() {
  gate 1024 normal
  expect_code 0 "$rc" "healthy readings should proceed"
  [ -z "$out" ] || fail "healthy readings should print nothing, got: $out"
  gate 20480 normal
  expect_code 0 "$rc" "swap exactly at the limit is not above it"
  pass "healthy readings let the start proceed with no output"
}

test_swap_above_limit_refuses_with_readings_line_and_code() {
  gate 21811 normal
  expect_code "$REFUSED" "$rc" "swap above the limit should refuse"
  assert_contains "$out" 'Not starting a new worker: swap used is 21.3 GB (limit 20 GB), memory pressure is normal.' \
    "refusal should give the readings and the limit"
  assert_contains "$out" 'Start it anyway with --skip-memory-check, or free memory first.' "refusal should say how to override"
  assert_contains "$out" 'FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=21.3 limit_gb=20 pressure=normal' \
    "refusal should carry the machine-readable line"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_REFUSED: ')" = 1 ] || fail "exactly one machine-readable line expected"
  pass "swap above the limit refuses with the plain message, the machine line, and exit 75"
}

test_pressure_warn_and_critical_refuse_even_with_low_swap() {
  local level
  for level in warn critical; do
    gate 100 "$level"
    expect_code "$REFUSED" "$rc" "pressure $level should refuse"
    assert_contains "$out" "memory pressure is $level" "message should name pressure $level"
    assert_contains "$out" "FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=0.1 limit_gb=20 pressure=$level" \
      "machine line should name pressure $level"
  done
  pass "memory pressure warn or critical refuses on its own"
}

test_skip_starts_without_reading() {
  gate 99999 critical --skip
  expect_code 0 "$rc" "--skip should start anyway"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "skip must not print the refusal line"
  pass "the skip flag starts the worker despite tripping readings"
}

test_local_setting_changes_threshold_or_switches_off() {
  local cfg
  cfg=$(new_config 'swap-limit-gb=30')
  gate 25600 normal --config "$cfg"
  expect_code 0 "$rc" "raised limit should allow 25 GB"
  gate 31744 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "raised limit should still refuse above 30 GB"
  assert_contains "$out" 'limit_gb=30' "machine line should carry the configured limit"
  cfg=$(new_config 'swap-limit-gb=5')
  gate 6144 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "lowered limit should refuse 6 GB"
  cfg=$(new_config $'# memory gate\nenabled=off')
  gate 99999 critical --config "$cfg"
  expect_code 0 "$rc" "enabled=off should switch the check off"
  [ -z "$out" ] || fail "a switched-off check should print nothing, got: $out"
  cfg=$(new_config 'swap-limit-gb=banana')
  gate 21811 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "an invalid setting must not disable the check"
  assert_contains "$out" 'ignoring invalid swap-limit-gb' "invalid setting should be reported"
  pass "config/memory-gate changes the threshold or turns the check off, and a bad line is ignored loudly"
}

test_ram_scaled_threshold_is_opt_in() {
  local cfg
  cfg=$(new_config 'swap-limit-ram-percent=25')
  # 64 GiB of RAM at 25% is a 16 GB limit: 17 GB used refuses, though under the fixed 20 GB.
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_SWAP_USED_MB=17408 FM_MEMORY_GATE_TEST_PRESSURE=normal \
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES=$((64 * GIB)) "$GATE" --task memgate-a-k3 --config "$cfg" 2>&1) || rc=$?
  expect_code "$REFUSED" "$rc" "16 GB scaled limit should refuse 17 GB"
  assert_contains "$out" 'limit_gb=16' "scaled limit should be 16 GB on 64 GiB at 25%"
  # 128 GiB at 25% is 32 GB: 25 GB used proceeds, though over the fixed 20 GB.
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_SWAP_USED_MB=25600 FM_MEMORY_GATE_TEST_PRESSURE=normal \
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES=$((128 * GIB)) "$GATE" --task memgate-a-k3 --config "$cfg" 2>&1) || rc=$?
  expect_code 0 "$rc" "32 GB scaled limit should allow 25 GB"
  # Unreadable RAM falls back to the fixed limit with a note.
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_SWAP_USED_MB=25600 FM_MEMORY_GATE_TEST_PRESSURE=normal \
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES=unreadable "$GATE" --task memgate-a-k3 --config "$cfg" 2>&1) || rc=$?
  expect_code "$REFUSED" "$rc" "unreadable RAM should fall back to the fixed 20 GB limit"
  assert_contains "$out" 'physical RAM could not be read' "fallback should be noted"
  # Without the setting, RAM size is irrelevant: the fixed default stands.
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_SWAP_USED_MB=25600 FM_MEMORY_GATE_TEST_PRESSURE=normal \
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES=$((128 * GIB)) "$GATE" --task memgate-a-k3 2>&1) || rc=$?
  expect_code "$REFUSED" "$rc" "scaling must be off by default"
  pass "the RAM-scaled threshold works, falls back safely, and is off by default"
}

test_unreadable_or_non_macos_proceeds_with_one_note() {
  gate unreadable normal
  expect_code 0 "$rc" "unreadable swap should proceed"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "expected a one-line note, got: $out"
  assert_contains "$out" 'note: memory check could not read swap usage; starting anyway' "swap note"
  gate 100 unreadable
  expect_code 0 "$rc" "unreadable pressure should proceed"
  assert_contains "$out" 'could not read memory pressure' "pressure note"
  gate unreadable unreadable
  expect_code 0 "$rc" "both unreadable should proceed"
  # A reading that did arrive still refuses when it trips.
  gate unreadable warn
  expect_code "$REFUSED" "$rc" "a readable tripping signal still refuses"
  assert_contains "$out" 'swap used could not be read' "refusal should say which reading is missing"
  assert_contains "$out" 'swap_used_gb=unknown' "machine line should mark the missing reading"
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Linux FM_MEMORY_GATE_TEST_SWAP_USED_MB=99999 FM_MEMORY_GATE_TEST_PRESSURE=critical \
    "$GATE" --task memgate-a-k3 2>&1) || rc=$?
  expect_code 0 "$rc" "non-macOS should proceed"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "expected a one-line note, got: $out"
  assert_contains "$out" 'macOS only' "non-macOS note"
  pass "a reading failure or non-macOS host proceeds with a one-line note"
}

test_real_readings_run_read_only_and_fast() {
  if [ "$(uname -s)" != Darwin ]; then
    pass "real readings skipped off macOS (covered by the non-macOS case)"
    return 0
  fi
  local start end
  start=$(date +%s)
  rc=0
  out=$("$GATE" --task memgate-a-k3 2>&1) || rc=$?
  end=$(date +%s)
  case "$rc" in 0|"$REFUSED") : ;; *) fail "real readings should proceed or refuse, got exit $rc: $out" ;; esac
  [ $((end - start)) -le 2 ] || fail "real readings took too long"
  pass "real readings parse on this host (exit $rc)"
}

# --- fm-spawn.sh integration -------------------------------------------------

make_home() {
  local home="$TMP_ROOT/home.$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '# Backlog\n\n## Queued\n- memgate-a-k3 - a queued item\n' > "$home/data/backlog.md"
  printf '%s\n' "$home"
}

spawn_in() {
  local home=$1
  shift
  rc=0
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' \
    FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 FM_BACKEND='' \
    FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_SWAP_USED_MB="${SWAP:-21811}" \
    FM_MEMORY_GATE_TEST_PRESSURE="${PRESSURE:-warn}" \
    "$SPAWN" "$@" 2>&1) || rc=$?
}

test_spawn_refuses_ship_and_scout_and_creates_nothing() {
  local home before kind
  home=$(make_home refuse)
  before=$(cat "$home/data/backlog.md")
  for kind in ship scout; do
    if [ "$kind" = ship ]; then
      spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
    else
      spawn_in "$home" memgate-a-k3 "$home" --scout --harness codex
    fi
    expect_code "$REFUSED" "$rc" "$kind spawn should refuse with exit 75"
    assert_contains "$out" 'Not starting a new worker: swap used is 21.3 GB (limit 20 GB), memory pressure is warn.' \
      "$kind refusal message"
    assert_contains "$out" 'FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=21.3 limit_gb=20 pressure=warn' \
      "$kind machine line"
  done
  [ -z "$(ls -A "$home/state")" ] || fail "a refused spawn left state behind: $(ls -A "$home/state")"
  [ "$(cat "$home/data/backlog.md")" = "$before" ] || fail "a refused spawn changed the backlog"
  pass "a refused ship or scout spawn creates nothing and leaves the backlog item queued"
}

test_spawn_healthy_readings_are_not_gated() {
  local home
  home=$(make_home healthy)
  SWAP=512 PRESSURE=normal spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "healthy readings must not refuse: $out"
  assert_not_contains "$out" 'Not starting a new worker' "healthy readings must reach the ordinary spawn path"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "healthy readings must not print the refusal line"
  pass "healthy readings leave a spawn on its ordinary path"
}

test_spawn_skip_flag_and_local_setting() {
  local home
  home=$(make_home override)
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off --skip-memory-check
  [ "$rc" -ne "$REFUSED" ] || fail "--skip-memory-check must start anyway: $out"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "skip must not print the refusal line"
  printf 'enabled=off\n' > "$home/config/memory-gate"
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "config/memory-gate enabled=off must start anyway: $out"
  printf 'swap-limit-gb=30\n' > "$home/config/memory-gate"
  SWAP=21811 PRESSURE=normal spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "a raised limit must start anyway: $out"
  pass "the skip flag and config/memory-gate override the gate through fm-spawn"
}

test_spawn_gate_failure_fails_open() {
  local home
  home=$(make_home gatefail)
  printf 'swap-limit-gb=30\n' > "$home/config/memory-gate"
  chmod 000 "$home/config/memory-gate"
  if [ -r "$home/config/memory-gate" ]; then
    chmod 600 "$home/config/memory-gate"
    pass "skipped: config/memory-gate stays readable for this user"
    return
  fi
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  chmod 600 "$home/config/memory-gate"
  [ "$rc" -ne "$REFUSED" ] || fail "a failing gate must not refuse: $out"
  assert_contains "$out" 'note: memory check failed (exit ' "a failing gate should print one note"
  assert_contains "$out" 'starting anyway' "a failing gate should say the spawn proceeds"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "a failing gate must not print the refusal line"
  pass "a gate script failure other than a refusal lets the spawn proceed with one note"
}

test_relaunch_and_secondmate_are_never_gated() {
  local home
  home=$(make_home exempt)
  spawn_in "$home" memgate-a-k3 --relaunch
  [ "$rc" -ne "$REFUSED" ] || fail "--relaunch must never be gated: $out"
  assert_not_contains "$out" 'Not starting a new worker' "--relaunch reached the memory gate"
  assert_contains "$out" 'needs an existing task record' "--relaunch should fail on its own preconditions instead"
  spawn_in "$home" memgate-sm-k3 "$home" --secondmate
  [ "$rc" -ne "$REFUSED" ] || fail "--secondmate must never be gated: $out"
  assert_not_contains "$out" 'Not starting a new worker' "--secondmate reached the memory gate"
  pass "--relaunch and --secondmate spawns are never gated"
}

test_batch_passes_skip_and_keeps_the_refusal_code() {
  local home
  home=$(make_home batch)
  spawn_in "$home" memgate-a-k3="$home" memgate-b-k4="$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "a batch refused for memory should exit 75"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_REFUSED: ')" = 2 ] || fail "each pair should report its own refusal: $out"
  spawn_in "$home" memgate-a-k3="$home" memgate-b-k4="$home" --harness codex --mode no-mistakes --yolo off --skip-memory-check
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "the skip flag should reach every batch pair"
  pass "a batch carries the skip flag to every pair and keeps exit 75 when refused"
}

test_help_documents_the_flag_the_line_and_the_code() {
  local help
  help=$("$SPAWN" --help 2>&1)
  assert_contains "$help" '--skip-memory-check' "fm-spawn --help should document the flag"
  assert_contains "$help" 'FM_SPAWN_MEMORY_REFUSED:' "fm-spawn --help should document the line"
  assert_contains "$help" 'exit 75' "fm-spawn --help should document the exit code"
  help=$("$GATE" --help 2>&1)
  assert_contains "$help" 'FM_SPAWN_MEMORY_REFUSED: task=<id> swap_used_gb=<n> limit_gb=<n>' "gate --help should own the line format"
  pass "the flag, the machine line, and the exit code are documented in --help"
}

test_healthy_readings_proceed_silently
test_swap_above_limit_refuses_with_readings_line_and_code
test_pressure_warn_and_critical_refuse_even_with_low_swap
test_skip_starts_without_reading
test_local_setting_changes_threshold_or_switches_off
test_ram_scaled_threshold_is_opt_in
test_unreadable_or_non_macos_proceeds_with_one_note
test_real_readings_run_read_only_and_fast
test_spawn_refuses_ship_and_scout_and_creates_nothing
test_spawn_healthy_readings_are_not_gated
test_spawn_skip_flag_and_local_setting
test_spawn_gate_failure_fails_open
test_relaunch_and_secondmate_are_never_gated
test_batch_passes_skip_and_keeps_the_refusal_code
test_help_documents_the_flag_the_line_and_the_code

echo '# all fm-spawn-memory-gate tests passed'
