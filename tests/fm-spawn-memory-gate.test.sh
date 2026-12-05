#!/usr/bin/env bash
# Behavior tests for the spawn memory gate (bin/fm-memory-gate.sh, called by
# bin/fm-spawn.sh for fresh ship and scout spawns).
#
# Readings are injected through the gate's documented FM_MEMORY_GATE_TEST_*
# variables, so no real memory squeeze is needed. Physical RAM is pinned to
# 50 GiB unless a case says otherwise, which makes the built-in limit (40% of
# RAM) a round 20 GB. The gate is driven through its own CLI for the full
# signal and setting matrix, and through fm-spawn.sh for the integration
# guarantees: a refusal creates no worker, leaves the backlog item queued, and
# records the request in the waiting-on-memory queue with its exact arguments;
# the skip flag and batch dispatch carry through; and --relaunch and
# --secondmate are never gated. FM_BACKEND is pinned empty so a start that
# passes the gate stops at the backend-identity refusal, before any endpoint or
# worktree exists, and these tests create neither.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-memory-gate.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
QUEUE="$ROOT/bin/fm-memory-queue.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-memory-gate)
REFUSED=75
GIB=1073741824
RAM=$((50 * GIB))

# gate <swap_mb> <pressure> [extra gate args...]: stdout+stderr, status in $rc.
gate() {
  local swap=$1 pressure=$2
  shift 2
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Darwin \
    FM_MEMORY_GATE_TEST_SWAP_USED_MB="$swap" \
    FM_MEMORY_GATE_TEST_PRESSURE="$pressure" \
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES="${MEMSIZE:-$RAM}" \
    "$GATE" --task memgate-a-k3 "$@" 2>&1) || rc=$?
}

# status <swap_mb> <pressure> [extra gate args...]: the --status line in $out,
# stderr in $err, status in $rc.
status() {
  local swap=$1 pressure=$2 errfile="$TMP_ROOT/status.err"
  shift 2
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS="${OS_NAME:-Darwin}" \
    FM_MEMORY_GATE_TEST_SWAP_USED_MB="$swap" \
    FM_MEMORY_GATE_TEST_PRESSURE="$pressure" \
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES="${MEMSIZE:-$RAM}" \
    "$GATE" --status "$@" 2>"$errfile") || rc=$?
  err=$(cat "$errfile")
}

status_field() {  # <name>: one field of the last --status line
  printf '%s\n' "$out" | tr ' ' '\n' | sed -n "s/^$1=//p"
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

test_default_limit_scales_with_physical_ram() {
  # 16 GiB of RAM: 40% is a 6.4 GB limit, so 7 GB used refuses.
  MEMSIZE=$((16 * GIB)) gate 7168 normal
  expect_code "$REFUSED" "$rc" "a 16 GiB Mac should refuse at 7 GB of swap"
  assert_contains "$out" 'limit_gb=6.4' "the limit should be 40% of 16 GiB"
  MEMSIZE=$((16 * GIB)) gate 6144 normal
  expect_code 0 "$rc" "a 16 GiB Mac should allow 6 GB of swap"
  # 128 GiB of RAM: 40% is 51.2 GB, so 25 GB used proceeds.
  MEMSIZE=$((128 * GIB)) gate 25600 normal
  expect_code 0 "$rc" "a 128 GiB Mac should allow 25 GB of swap"
  MEMSIZE=$((128 * GIB)) gate 53248 normal
  expect_code "$REFUSED" "$rc" "a 128 GiB Mac should refuse at 52 GB of swap"
  assert_contains "$out" 'limit_gb=51.2' "the limit should be 40% of 128 GiB"
  # 8 GiB of RAM: 40% would be 3.2 GB, but the limit never drops below 4 GB.
  MEMSIZE=$((8 * GIB)) gate 3584 normal
  expect_code 0 "$rc" "the 4 GB floor should allow 3.5 GB on a small Mac"
  MEMSIZE=$((8 * GIB)) gate 4608 normal
  expect_code "$REFUSED" "$rc" "the 4 GB floor should refuse 4.5 GB on a small Mac"
  assert_contains "$out" 'limit_gb=4 ' "the floor should be 4 GB"
  # Unreadable RAM: the fixed 20 GB limit, with one note.
  MEMSIZE=unreadable gate 19456 normal
  expect_code 0 "$rc" "unreadable RAM should fall back to the fixed 20 GB limit"
  assert_contains "$out" 'physical RAM could not be read, so the fixed 20 GB swap limit applies' "the fallback should be noted"
  MEMSIZE=unreadable gate 21811 normal
  expect_code "$REFUSED" "$rc" "the fixed fallback limit should still refuse above 20 GB"
  assert_contains "$out" 'limit_gb=20 ' "the fallback limit should be 20 GB"
  pass "the built-in swap limit is 40% of physical RAM, never below 4 GB, and 20 GB when RAM cannot be read"
}

test_configured_limits_override_the_default() {
  local cfg
  # An explicit GB limit ignores RAM size entirely.
  cfg=$(new_config 'swap-limit-gb=10')
  MEMSIZE=$((128 * GIB)) gate 11264 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "an explicit 10 GB limit should refuse 11 GB on any Mac"
  assert_contains "$out" 'limit_gb=10 ' "the machine line should carry the explicit limit"
  # An explicit percentage replaces the built-in 40%.
  cfg=$(new_config 'swap-limit-ram-percent=25')
  MEMSIZE=$((64 * GIB)) gate 17408 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "25% of 64 GiB is a 16 GB limit, so 17 GB refuses"
  assert_contains "$out" 'limit_gb=16 ' "the scaled limit should be 16 GB on 64 GiB at 25%"
  MEMSIZE=$((128 * GIB)) gate 25600 normal --config "$cfg"
  expect_code 0 "$rc" "25% of 128 GiB is a 32 GB limit, so 25 GB proceeds"
  # The percentage wins when both are set, and the GB value is its fallback.
  cfg=$(new_config $'swap-limit-gb=10\nswap-limit-ram-percent=25')
  MEMSIZE=$((64 * GIB)) gate 12288 normal --config "$cfg"
  expect_code 0 "$rc" "the percentage should win over the GB value when RAM is readable"
  MEMSIZE=unreadable gate 12288 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "the GB value should apply when RAM cannot be read"
  assert_contains "$out" 'swap-limit-ram-percent is ignored and the fixed 10 GB limit applies' "the fallback should be noted"
  cfg=$(new_config 'swap-limit-ram-percent=lots')
  gate 21811 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "an invalid percentage must not disable the check"
  assert_contains "$out" 'ignoring invalid swap-limit-ram-percent' "an invalid percentage should be reported"
  pass "config/memory-gate can set the limit in GB or as a percentage of RAM, per workstation"
}

test_status_reports_the_level_without_refusing() {
  # 50 GiB of RAM: limit 20 GB, resume threshold 85% of it, 17 GB.
  status 1024 normal
  expect_code 0 "$rc" "--status always succeeds"
  [ -z "$err" ] || fail "--status must be silent on stderr, got: $err"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "--status prints exactly one line, got: $out"
  [ "$(status_field level)" = clear ] || fail "low swap should read clear: $out"
  [ "$(status_field limit_gb)" = 20 ] || fail "the limit should be reported: $out"
  [ "$(status_field resume_gb)" = 17 ] || fail "the resume threshold should be 85% of the limit: $out"
  [ "$(status_field swap_used_gb)" = 1 ] || fail "swap used should be reported: $out"
  status 17408 normal
  [ "$(status_field level)" = clear ] || fail "swap exactly at the resume threshold is clear: $out"
  status 17500 normal
  [ "$(status_field level)" = tight ] || fail "swap between the resume threshold and the limit is tight: $out"
  status 20480 normal
  [ "$(status_field level)" = tight ] || fail "swap exactly at the limit is tight, not refused: $out"
  status 20500 normal
  expect_code 0 "$rc" "--status never refuses"
  [ "$(status_field level)" = refuse ] || fail "swap above the limit reads refuse: $out"
  status 100 warn
  [ "$(status_field level)" = refuse ] || fail "memory pressure reads refuse on its own: $out"
  [ "$(status_field pressure)" = warn ] || fail "the pressure should be reported: $out"
  status unreadable normal
  [ "$(status_field level)" = clear ] || fail "one readable healthy signal is enough to read clear: $out"
  [ "$(status_field swap_used_gb)" = unknown ] || fail "an unreadable reading should be marked: $out"
  status unreadable unreadable
  [ "$(status_field level)" = unavailable ] || fail "no readings at all reads unavailable: $out"
  OS_NAME=Linux status 99999 critical
  [ "$(status_field level)" = unavailable ] || fail "a non-macOS host reads unavailable: $out"
  [ -z "$err" ] || fail "--status must stay silent off macOS, got: $err"
  status 99999 critical --config "$(new_config 'enabled=off')"
  [ "$(status_field level)" = off ] || fail "a switched-off check reads off: $out"
  rc=0; out=$("$GATE" --status --task memgate-a-k3 2>&1) || rc=$?
  expect_code 2 "$rc" "--status takes no task"
  pass "--status reports clear, tight, refuse, off, or unavailable in one line and never refuses"
}

test_status_carries_the_queue_settings() {
  local cfg
  status 1024 normal
  [ "$(status_field queue)" = on ] || fail "the queue is on by default: $out"
  [ "$(status_field dwell_secs)" = 120 ] || fail "default recovery wait: $out"
  [ "$(status_field spacing_secs)" = 90 ] || fail "default spacing between starts: $out"
  [ "$(status_field stuck_secs)" = 3600 ] || fail "default stuck alert is one hour: $out"
  [ "$(status_field reclaim)" = on ] || fail "freeing memory is on by default: $out"
  [ "$(status_field reclaim_after_secs)" = 300 ] || fail "default wait before freeing memory: $out"
  [ "$(status_field reclaim_batch)" = 2 ] || fail "default workers stopped per round: $out"
  cfg=$(new_config $'queue=off\nresume-percent=50\nresume-dwell-secs=0\ndispatch-spacing-secs=10\nstuck-alert-secs=600\nreclaim=off\nreclaim-after-secs=0\nreclaim-batch=5')
  status 10752 normal --config "$cfg"
  [ "$(status_field resume_gb)" = 10 ] || fail "resume-percent should move the resume threshold: $out"
  [ "$(status_field level)" = tight ] || fail "10.5 GB is above a 10 GB resume threshold: $out"
  [ "$(status_field queue)" = off ] || fail "queue=off should be reported: $out"
  [ "$(status_field dwell_secs)" = 0 ] || fail "resume-dwell-secs: $out"
  [ "$(status_field spacing_secs)" = 10 ] || fail "dispatch-spacing-secs: $out"
  [ "$(status_field stuck_secs)" = 600 ] || fail "stuck-alert-secs: $out"
  [ "$(status_field reclaim)" = off ] || fail "reclaim=off: $out"
  [ "$(status_field reclaim_after_secs)" = 0 ] || fail "reclaim-after-secs: $out"
  [ "$(status_field reclaim_batch)" = 5 ] || fail "reclaim-batch: $out"
  # Invalid values keep the defaults, and the plain form reports each one.
  cfg=$(new_config $'resume-percent=150\nresume-dwell-secs=soon\ndispatch-spacing-secs=-1\nstuck-alert-secs=0\nreclaim-after-secs=x\nreclaim-batch=0\nqueue=maybe')
  status 1024 normal --config "$cfg"
  [ -z "$err" ] || fail "--status must stay silent about config, got: $err"
  [ "$(status_field resume_gb)" = 17 ] || fail "an invalid resume-percent keeps the default: $out"
  [ "$(status_field dwell_secs)" = 120 ] || fail "an invalid dwell keeps the default: $out"
  [ "$(status_field spacing_secs)" = 90 ] || fail "an invalid spacing keeps the default: $out"
  [ "$(status_field stuck_secs)" = 3600 ] || fail "a zero stuck alert keeps the default: $out"
  [ "$(status_field reclaim_after_secs)" = 300 ] || fail "an invalid reclaim wait keeps the default: $out"
  [ "$(status_field reclaim_batch)" = 2 ] || fail "a zero batch keeps the default: $out"
  [ "$(status_field queue)" = on ] || fail "an invalid queue value keeps the default: $out"
  gate 1024 normal --config "$cfg"
  expect_code 0 "$rc" "invalid queue settings must not block a healthy start"
  assert_contains "$out" 'ignoring invalid resume-percent' "an invalid resume-percent should be reported"
  assert_contains "$out" 'ignoring invalid stuck-alert-secs' "an invalid stuck alert should be reported"
  assert_contains "$out" 'ignoring invalid reclaim-batch' "an invalid batch should be reported"
  assert_contains "$out" 'ignoring unrecognized line in config/memory-gate: queue' "an invalid queue value should be reported"
  pass "--status carries the resolved queue settings, and an invalid one keeps its default"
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
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES="$RAM" "$GATE" --task memgate-a-k3 2>&1) || rc=$?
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
  out=$(env -u FM_MEMORY_GATE_TEST_SWAP_USED_MB -u FM_MEMORY_GATE_TEST_PRESSURE -u FM_MEMORY_GATE_TEST_OS \
    -u FM_MEMORY_GATE_TEST_MEMSIZE_BYTES "$GATE" --task memgate-a-k3 2>&1) || rc=$?
  end=$(date +%s)
  case "$rc" in 0|"$REFUSED") : ;; *) fail "real readings should proceed or refuse, got exit $rc: $out" ;; esac
  [ $((end - start)) -le 2 ] || fail "real readings took too long"
  out=$(env -u FM_MEMORY_GATE_TEST_SWAP_USED_MB -u FM_MEMORY_GATE_TEST_PRESSURE -u FM_MEMORY_GATE_TEST_OS \
    -u FM_MEMORY_GATE_TEST_MEMSIZE_BYTES "$GATE" --status 2>&1) || fail "--status on real readings should succeed"
  case "$(status_field level)" in clear|tight|refuse) ;; *) fail "real readings should give a real level: $out" ;; esac
  printf '%s' "$(status_field limit_gb)" | grep -Eq '^[0-9]+(\.[0-9])?$' || fail "the real limit should be a number of GB: $out"
  pass "real readings parse on this host (exit $rc)"
}

# --- fm-spawn.sh integration -------------------------------------------------

# make_home <name>: a home with a queued backlog item and its own queue root.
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
    FM_MEMORY_QUEUE_ROOT="${QROOT:-$home.queue}" \
    FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_SWAP_USED_MB="${SWAP:-21811}" \
    FM_MEMORY_GATE_TEST_PRESSURE="${PRESSURE:-warn}" FM_MEMORY_GATE_TEST_MEMSIZE_BYTES="$RAM" \
    "$SPAWN" "$@" 2>&1) || rc=$?
}

# queue_in <home> <args...>: the waiting-on-memory queue for that home, with
# healthy readings unless SWAP or PRESSURE say otherwise.
queue_in() {
  local home=$1
  shift
  rc=0
  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' \
    FM_CONFIG_OVERRIDE='' FM_SPAWN_NO_GUARD=1 FM_BACKEND='' \
    FM_MEMORY_QUEUE_ROOT="${QROOT:-$home.queue}" \
    FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_SWAP_USED_MB="${SWAP:-512}" \
    FM_MEMORY_GATE_TEST_PRESSURE="${PRESSURE:-normal}" FM_MEMORY_GATE_TEST_MEMSIZE_BYTES="$RAM" \
    FM_MEMORY_QUEUE_TEST_NOW="${NOW:-}" FM_MEMORY_QUEUE_TEST_SPAWN="${STUB_SPAWN:-}" \
    "$QUEUE" "$@" 2>&1) || rc=$?
}

queued_ids() {  # <home>: queued task ids in start order
  queue_in "$1" list
  printf '%s\n' "$out" | sed -n 's/^  [0-9][0-9]*\. \([^ ]*\) .*/\1/p' | tr '\n' ' '
}

# make_stub_spawn <dir>: a stand-in start command that records its arguments,
# NUL-separated, in <dir>/args.<task>, and reports success.
make_stub_spawn() {
  mkdir -p "$1"
  cat > "$1/spawn" <<'SH'
#!/usr/bin/env bash
printf '%s\0' "$@" > "$(dirname "$0")/args.$1"
: > "$FM_HOME/state/$1.meta"
SH
  chmod +x "$1/spawn"
  printf '%s\n' "$1/spawn"
}

# drain <home>: let the queue see recovered memory and start everything.
drain() {
  local home=$1 now=5000 n=0
  while [ "$n" -lt 20 ]; do
    NOW=$now queue_in "$home" tick --now
    NOW=$((now + 200)) queue_in "$home" tick --now
    NOW=$((now + 201)) queue_in "$home" dispatch
    case "$out" in *'reason=nothing-is-waiting'*) return 0 ;; esac
    now=$((now + 400))
    n=$((n + 1))
  done
  return 1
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
  [ "$(ls -A "$home/state")" = .memory-queue-waiting ] \
    || fail "a refused spawn may leave only the waiting-for-memory count behind: $(ls -A "$home/state")"
  [ "$(cat "$home/data/backlog.md")" = "$before" ] || fail "a refused spawn changed the backlog"
  pass "a refused ship or scout spawn creates no worker and leaves the backlog item queued"
}

test_refused_spawn_is_queued_with_its_exact_arguments() {
  local home stub project
  home=$(make_home queued)
  project="$TMP_ROOT/project with space"
  mkdir -p "$project"
  spawn_in "$home" memgate-a-k3 "$project" --harness "codex --flag 'quoted \$x'" --mode no-mistakes --yolo off --model big
  expect_code "$REFUSED" "$rc" "the refused spawn should still exit 75"
  assert_contains "$out" 'FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3' "the refusal line should still be printed"
  assert_contains "$out" 'FM_SPAWN_MEMORY_QUEUED: task=memgate-a-k3 position=1 waiting=1 notice=owed' \
    "the refusal should say the request was queued and that the captain is owed one message"
  assert_contains "$out" 'will start on its own when memory recovers' "the plain line should say it starts on its own"
  [ "$(cat "$home/state/.memory-queue-waiting")" = 1 ] || fail "the home should count one request waiting for memory"
  [ "$(queued_ids "$home")" = 'memgate-a-k3 ' ] || fail "the request should be in the queue"
  # A second refusal of the same request does not duplicate it or owe a second message.
  spawn_in "$home" memgate-a-k3 "$project" --harness "codex --flag 'quoted \$x'" --mode no-mistakes --yolo off --model big
  expect_code "$REFUSED" "$rc" "a repeat refusal should exit 75"
  assert_contains "$out" 'position=1 waiting=1 notice=already-told' "a repeat keeps one entry and owes no new message"
  stub=$(make_stub_spawn "$TMP_ROOT/stub.queued")
  STUB_SPAWN=$stub drain "$home" || fail "the queue should start the request once memory recovers"
  printf '%s\0' memgate-a-k3 "$project" --harness "codex --flag 'quoted \$x'" --mode no-mistakes --yolo off --model big \
    > "$TMP_ROOT/expected.queued"
  cmp -s "$TMP_ROOT/expected.queued" "$TMP_ROOT/stub.queued/args.memgate-a-k3" \
    || fail "the queued start must receive exactly the arguments the refused spawn had"
  [ ! -e "$home/state/.memory-queue-waiting" ] || fail "nothing should be waiting once the request started"
  pass "a refused spawn is queued once and later started with exactly its original arguments"
}

test_queued_request_restarts_through_the_real_spawn_path() {
  local home
  home=$(make_home replay)
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "the spawn should be refused and queued"
  NOW=5000 queue_in "$home" tick --now
  NOW=5200 queue_in "$home" tick --now
  assert_contains "$out" 'memory-queue ready: memory has recovered and memgate-a-k3 is next' "firstmate should be told the request is ready"
  # The real fm-spawn runs again with the recorded arguments. It passes the
  # memory check and stops where every start in this file stops, at the
  # backend-identity refusal, so the queue keeps the request instead of losing it.
  NOW=5201 queue_in "$home" dispatch
  expect_code 1 "$rc" "a start that fails for another reason should report failure"$'\n'"$out"
  assert_not_contains "$out" 'Not starting a new worker' "the replayed start must get past the memory check"
  assert_contains "$out" 'FM_MEMORY_QUEUE_DISPATCH: result=failed task=memgate-a-k3' "the failed start should be reported"
  queue_in "$home" list
  assert_contains "$out" 'memgate-a-k3  state=failed' "the request must stay in the queue after a failed start"
  # Memory short again at the moment of the start: the request simply waits again.
  queue_in "$home" retry memgate-a-k3
  NOW=6000 queue_in "$home" tick --now
  NOW=6200 queue_in "$home" tick --now
  SWAP=21811 NOW=6201 queue_in "$home" dispatch
  [ "$(queued_ids "$home")" = 'memgate-a-k3 ' ] || fail "a request refused again at its start must stay queued"
  queue_in "$home" list
  assert_contains "$out" 'memgate-a-k3  state=waiting' "a request refused again for memory goes back to waiting"
  pass "a queued request restarts through the real spawn path and is never lost when that start fails"
}

test_new_spawn_waits_behind_queued_work() {
  local home
  home=$(make_home behind)
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "the first spawn should be refused and queued"
  # Memory now reads healthy, but another request is already waiting.
  SWAP=512 PRESSURE=normal spawn_in "$home" memgate-b-k4 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "a new spawn must not jump the queue"$'\n'"$out"
  assert_contains "$out" 'other work is already waiting for memory and starts first' "the message should say why"
  assert_contains "$out" 'FM_SPAWN_MEMORY_QUEUED: task=memgate-b-k4 position=2 waiting=2 notice=already-told' \
    "the new request should join the queue behind the first"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "memory itself did not refuse this start"
  [ "$(queued_ids "$home")" = 'memgate-a-k3 memgate-b-k4 ' ] || fail "both requests should be queued in arrival order"
  # The request at the head of the queue is not held behind itself.
  SWAP=512 PRESSURE=normal spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "the request at the head of the queue must be allowed to start: $out"
  # The skip flag starts a worker regardless of the queue.
  SWAP=512 PRESSURE=normal spawn_in "$home" memgate-c-k5 "$home" --harness codex --mode no-mistakes --yolo off --skip-memory-check
  [ "$rc" -ne "$REFUSED" ] || fail "--skip-memory-check must not be held behind the queue: $out"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_QUEUED' "a skipped check must not queue the request"
  [ "$(queued_ids "$home")" = 'memgate-a-k3 memgate-b-k4 ' ] || fail "the skipped start must not have joined the queue"
  pass "a new spawn joins the queue behind waiting work, and --skip-memory-check still starts at once"
}

test_queue_switches_and_failures_keep_the_refusal_honest() {
  local home
  home=$(make_home switches)
  printf 'queue=off\n' > "$home/config/memory-gate"
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "with the queue off a refusal is still a refusal"
  assert_contains "$out" 'FM_SPAWN_MEMORY_NOT_QUEUED: task=memgate-a-k3 reason=queue-off' "the refusal should say the request was not queued"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_QUEUED' "nothing should claim to be queued"
  [ -z "$(ls -A "$home/state")" ] || fail "with the queue off a refused spawn leaves nothing behind: $(ls -A "$home/state")"
  [ -z "$(queued_ids "$home")" ] || fail "with the queue off nothing should be queued"
  # A queue that cannot record the request says so plainly instead of claiming success.
  home=$(make_home broken)
  printf 'not a directory\n' > "$TMP_ROOT/blocker"
  QROOT="$TMP_ROOT/blocker/queue" spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "a refusal whose request could not be queued still exits 75"
  assert_contains "$out" 'FM_SPAWN_MEMORY_QUEUE_FAILED: task=memgate-a-k3' "an unrecorded request must be reported as such"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_QUEUED' "an unrecorded request must not claim to be queued"
  # And a queue that cannot be read never holds back a healthy start.
  QROOT="$TMP_ROOT/blocker/queue" SWAP=512 PRESSURE=normal \
    spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "an unreadable queue must not hold back a healthy start: $out"
  pass "queue=off and an unusable queue are reported plainly and never block a healthy start"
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
  [ -z "$(queued_ids "$home")" ] || fail "an overridden check must queue nothing"
  # With the check switched off, work queued earlier holds nothing back.
  rm -f "$home/config/memory-gate"
  spawn_in "$home" memgate-b-k4 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "the check is back on, so this spawn is refused and queued"
  printf 'enabled=off\n' > "$home/config/memory-gate"
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "enabled=off must not hold a start behind earlier queued work: $out"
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
  # Nor are they held behind work that is waiting for memory.
  spawn_in "$home" memgate-b-k4 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "an ordinary spawn is refused and queued"
  spawn_in "$home" memgate-a-k3 --relaunch
  [ "$rc" -ne "$REFUSED" ] || fail "--relaunch must not wait behind queued work: $out"
  spawn_in "$home" memgate-sm-k3 "$home" --secondmate
  [ "$rc" -ne "$REFUSED" ] || fail "--secondmate must not wait behind queued work: $out"
  [ "$(queued_ids "$home")" = 'memgate-b-k4 ' ] || fail "relaunch and secondmate spawns must never join the queue"
  pass "--relaunch and --secondmate spawns are never gated or queued"
}

test_batch_passes_skip_and_keeps_the_refusal_code() {
  local home stub id
  home=$(make_home batch)
  spawn_in "$home" memgate-a-k3="$home" memgate-b-k4="$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "a batch refused for memory should exit 75"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_REFUSED: ')" = 2 ] || fail "each pair should report its own refusal: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_QUEUED: ')" = 2 ] || fail "each pair should be queued on its own: $out"
  [ "$(printf '%s\n' "$out" | grep -c 'notice=owed')" = 1 ] || fail "one batch owes the captain exactly one message: $out"
  [ "$(queued_ids "$home")" = 'memgate-a-k3 memgate-b-k4 ' ] || fail "both pairs should be queued in order"
  stub=$(make_stub_spawn "$TMP_ROOT/stub.batch")
  STUB_SPAWN=$stub drain "$home" || fail "the queue should start both pairs once memory recovers"
  for id in memgate-a-k3 memgate-b-k4; do
    printf '%s\0' "$id" "$home" --harness codex --mode no-mistakes --yolo off > "$TMP_ROOT/expected.batch"
    cmp -s "$TMP_ROOT/expected.batch" "$TMP_ROOT/stub.batch/args.$id" \
      || fail "$id should be started as its own single request with the shared flags: $(tr '\0' ' ' < "$TMP_ROOT/stub.batch/args.$id")"
  done
  rm -f "$home/state/memgate-a-k3.meta" "$home/state/memgate-b-k4.meta"
  spawn_in "$home" memgate-a-k3="$home" memgate-b-k4="$home" --harness codex --mode no-mistakes --yolo off --skip-memory-check
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "the skip flag should reach every batch pair"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_QUEUED' "a skipped batch queues nothing"
  pass "a refused batch queues each pair as its own request, and the skip flag reaches every pair"
}

test_help_documents_the_flag_the_line_and_the_code() {
  local help
  help=$("$SPAWN" --help 2>&1)
  assert_contains "$help" '--skip-memory-check' "fm-spawn --help should document the flag"
  assert_contains "$help" 'FM_SPAWN_MEMORY_REFUSED:' "fm-spawn --help should document the line"
  assert_contains "$help" 'exit 75' "fm-spawn --help should document the exit code"
  assert_contains "$help" 'FM_SPAWN_MEMORY_QUEUED:' "fm-spawn --help should say a refused request is queued"
  help=$("$GATE" --help 2>&1)
  assert_contains "$help" 'FM_SPAWN_MEMORY_REFUSED: task=<id> swap_used_gb=<n> limit_gb=<n>' "gate --help should own the line format"
  assert_contains "$help" 'FM_MEMORY_STATUS: level=' "gate --help should own the status line format"
  help=$("$QUEUE" --help 2>&1)
  assert_contains "$help" 'FM_SPAWN_MEMORY_QUEUED: task=<id>' "the queue's --help should own the queued line format"
  pass "the flag, the machine lines, and the exit code are documented in --help"
}

test_healthy_readings_proceed_silently
test_swap_above_limit_refuses_with_readings_line_and_code
test_pressure_warn_and_critical_refuse_even_with_low_swap
test_skip_starts_without_reading
test_local_setting_changes_threshold_or_switches_off
test_default_limit_scales_with_physical_ram
test_configured_limits_override_the_default
test_status_reports_the_level_without_refusing
test_status_carries_the_queue_settings
test_unreadable_or_non_macos_proceeds_with_one_note
test_real_readings_run_read_only_and_fast
test_spawn_refuses_ship_and_scout_and_creates_nothing
test_refused_spawn_is_queued_with_its_exact_arguments
test_queued_request_restarts_through_the_real_spawn_path
test_new_spawn_waits_behind_queued_work
test_queue_switches_and_failures_keep_the_refusal_honest
test_spawn_healthy_readings_are_not_gated
test_spawn_skip_flag_and_local_setting
test_spawn_gate_failure_fails_open
test_relaunch_and_secondmate_are_never_gated
test_batch_passes_skip_and_keeps_the_refusal_code
test_help_documents_the_flag_the_line_and_the_code

echo '# all fm-spawn-memory-gate tests passed'
