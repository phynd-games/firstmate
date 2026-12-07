#!/usr/bin/env bash
# Behavior tests for the spawn memory gate (bin/fm-memory-gate.sh, called by
# bin/fm-spawn.sh for fresh ship and scout spawns).
#
# Readings are injected through the gate's documented FM_MEMORY_GATE_TEST_*
# variables, so no real memory squeeze is needed, and the sample and admission
# records live under a per-case FM_MEMORY_QUEUE_ROOT. Physical RAM is pinned to
# 50 GiB unless a case says otherwise, which makes the swap-out burst threshold
# a round 128 MB a minute, the swap-disk floor a round 10 GB, and the fallback
# swap rule's built-in limit (40% of RAM) a round 20 GB. The gate is driven
# through its own CLI for the full signal and setting matrix, and through
# fm-spawn.sh for the integration guarantees: a refusal creates no worker,
# leaves the backlog item queued, and records the request in the
# waiting-on-memory queue with its exact arguments; a start that is let through
# is counted against the next one; the skip flag and batch dispatch carry
# through; and --relaunch and --secondmate are never gated. FM_BACKEND is
# pinned empty so a start that passes the gate stops at the backend-identity
# refusal, before any endpoint or worktree exists, and these tests create
# neither.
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
DAY=86400

# run_gate <gate args...>: the gate with every reading injected; stdout in
# $out, stderr in $err, status in $rc. A case sets any of these for one call,
# and each reads healthy otherwise:
#   SWAP      swap used, MB                PRESSURE  normal|warn|critical
#   MEMSIZE   physical RAM, bytes          UNCOMP    uncompressed memory, MB
#   COMP      compressed memory, MB        CROSS     swap-threshold crossings
#   SWAPOUT   pressure swap-outs, MB       SEG       compressor segments, percent
#   DISK      swap-disk free space, MB     NOW       the clock, epoch seconds
#   QROOT     where the records live       GATE_HOME the calling home
#   OS_NAME   the host OS
# Any reading accepts "unreadable". The default 36000 MB uncompressed out of
# 40000 leaves 83% after one more 2 GB worker reserved at 1.25x.
run_gate() {
  local errfile="$TMP_ROOT/gate.err"
  rc=0
  out=$(FM_HOME="${GATE_HOME:-$TMP_ROOT/home.unit}" \
    FM_MEMORY_QUEUE_ROOT="${QROOT:-$TMP_ROOT/records.none}" \
    FM_MEMORY_GATE_TEST_OS="${OS_NAME:-Darwin}" \
    FM_MEMORY_GATE_TEST_NOW="${NOW:-}" \
    FM_MEMORY_GATE_TEST_SWAP_USED_MB="${SWAP:-1024}" \
    FM_MEMORY_GATE_TEST_PRESSURE="${PRESSURE:-normal}" \
    FM_MEMORY_GATE_TEST_MEMSIZE_BYTES="${MEMSIZE:-$RAM}" \
    FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB="${UNCOMP:-36000}" \
    FM_MEMORY_GATE_TEST_COMPRESSOR_MB="${COMP:-4000}" \
    FM_MEMORY_GATE_TEST_SWAP_CROSSINGS="${CROSS:-7}" \
    FM_MEMORY_GATE_TEST_SWAPOUT_MB="${SWAPOUT:-500}" \
    FM_MEMORY_GATE_TEST_SEG_PERCENT="${SEG:-10}" \
    FM_MEMORY_GATE_TEST_DISK_FREE_MB="${DISK:-204800}" \
    "$GATE" "$@" 2>"$errfile") || rc=$?
  err=$(cat "$errfile")
}

# gate <swap_mb> <pressure> [extra gate args...]: a start check for
# memgate-a-k3; everything it printed in $out, status in $rc.
gate() {
  local swap=$1 pressure=$2
  shift 2
  SWAP=$swap PRESSURE=$pressure run_gate --task memgate-a-k3 "$@"
  out=$out$err
}

# check [extra gate args...]: the same with healthy swap and pressure, for the
# cases that vary another reading.
check() { run_gate --task memgate-a-k3 "$@"; out=$out$err; }

# status <swap_mb> <pressure> [extra gate args...]: the --status line in $out,
# stderr in $err, status in $rc.
status() {
  local swap=$1 pressure=$2
  shift 2
  SWAP=$swap PRESSURE=$pressure run_gate --status "$@"
}

# level [extra gate args...]: --status with healthy swap and pressure.
level() { run_gate --status "$@"; }

status_field() {  # <name>: one field of the last --status line
  printf '%s\n' "$out" | tr ' ' '\n' | sed -n "s/^$1=//p"
}

expect_field() {  # <name> <expected> <label>
  [ "$(status_field "$1")" = "$2" ] || fail "$3: expected $1=$2 in: $out"
}

new_config() {
  local dir
  dir=$(mktemp -d "$TMP_ROOT/config.XXXXXX")
  printf '%s\n' "$1" > "$dir/memory-gate"
  printf '%s\n' "$dir"
}

new_records() {  # <name>: a fresh, not yet created record directory
  printf '%s\n' "$TMP_ROOT/records.$1"
}

samples() {  # <records dir> <line...>: write the sample record
  local dir=$1
  shift
  mkdir -p "$dir"
  printf '%s\n' "$@" > "$dir/samples"
}

# The fallback rule (policy=swap) is driven through the same helpers with that
# one setting added. A case with settings of its own builds them with
# swap_config.
swap_config() { new_config "policy=swap"$'\n'"${1:-}"; }
SWAP_CFG=$(swap_config)
with_swap_policy() {  # <helper> <helper args...>
  local helper=$1 arg
  shift
  for arg in "$@"; do
    if [ "$arg" = --config ]; then "$helper" "$@"; return; fi
  done
  "$helper" "$@" --config "$SWAP_CFG"
}
swap_gate() { with_swap_policy gate "$@"; }
swap_status() { with_swap_policy status "$@"; }

# --- policy=headroom, the default ----------------------------------------------

test_healthy_readings_proceed_silently() {
  QROOT=$(new_records healthy) check
  expect_code 0 "$rc" "healthy readings should proceed"
  [ -z "$out" ] || fail "healthy readings should print nothing, got: $out"
  assert_absent "$TMP_ROOT/records.healthy" "a start check must write nothing"
  # Swap that is merely large is not a refusal: nothing here says memory is short.
  gate 30000 normal
  expect_code 0 "$rc" "a large swap figure alone should proceed"
  [ -z "$out" ] || fail "a large swap figure alone should print nothing, got: $out"
  pass "healthy readings let the start proceed with no output, whatever swap holds"
}

test_too_little_uncompressed_memory_refuses() {
  # 40000 MB in use. One more worker reserves 2560 MB, and 55% must stay uncompressed.
  UNCOMP=24600 COMP=15400 check
  expect_code 0 "$rc" "55.1% left after one more worker should proceed"
  UNCOMP=24200 COMP=15800 check
  expect_code "$REFUSED" "$rc" "54.1% left after one more worker should refuse"
  assert_contains "$out" 'Not starting a new worker: one more worker would leave too little uncompressed memory (60% now, 54% after, needs 55%).' \
    "refusal should give the share now, the share after, and the share needed"
  assert_contains "$out" 'Start it anyway with --skip-memory-check, or free memory first.' "refusal should say how to override"
  assert_contains "$out" 'FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=1 limit_gb=none pressure=normal reason=headroom avail_ratio=0.60' \
    "refusal should carry the machine-readable line"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_REFUSED: ')" = 1 ] || fail "exactly one machine-readable line expected"
  # The same share on a bigger machine is the same answer: the rule is a ratio.
  UNCOMP=96800 COMP=63200 check
  expect_code 0 "$rc" "60% uncompressed of 160 GB leaves room for a 2 GB worker"
  UNCOMP=88000 COMP=72000 check
  expect_code "$REFUSED" "$rc" "55% uncompressed of 160 GB leaves no room for one more worker"
  pass "a start is refused when one more worker would leave too little uncompressed memory"
}

test_pressure_warn_and_critical_refuse_on_their_own() {
  local pressure
  for pressure in warn critical; do
    gate 100 "$pressure"
    expect_code "$REFUSED" "$rc" "pressure $pressure should refuse"
    assert_contains "$out" "Not starting a new worker: macOS reports memory pressure is $pressure." "message should name pressure $pressure"
    assert_contains "$out" "FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=0.1 limit_gb=none pressure=$pressure reason=pressure avail_ratio=0.90" \
      "machine line should name pressure $pressure"
  done
  pass "memory pressure warn or critical refuses on its own"
}

test_a_recent_squeeze_refuses_until_it_has_settled() {
  local records
  records=$(new_records squeeze)
  samples "$records" '1000 7 500 30000 10000'
  # The crossings counter rose since the last sample: memory went to disk just now.
  QROOT=$records NOW=1030 CROSS=8 check
  expect_code "$REFUSED" "$rc" "a crossing since the last sample should refuse"
  assert_contains "$out" 'this Mac was pushing memory out to disk 0s ago and has not settled for 180s yet' \
    "refusal should say when the squeeze was and how long it must settle"
  assert_contains "$out" 'reason=squeeze' "machine line should name the squeeze"
  QROOT=$records NOW=1030 CROSS=7 check
  expect_code 0 "$rc" "a counter that did not move is not a squeeze"
  # The squeeze was recorded at 1030; it holds starts for 180 s and no longer.
  samples "$records" '1000 7 500 30000 10000' '1030 8 500 30000 10000' '1060 8 500 30000 10000' \
    '1090 8 500 30000 10000' '1120 8 500 30000 10000' '1150 8 500 30000 10000' '1180 8 500 30000 10000'
  QROOT=$records NOW=1209 CROSS=8 check
  expect_code "$REFUSED" "$rc" "179 s after a squeeze a start is still refused"
  assert_contains "$out" 'pushing memory out to disk 179s ago' "the message should give the age of the squeeze"
  QROOT=$records NOW=1210 CROSS=8 check
  expect_code 0 "$rc" "180 s after a squeeze a start may proceed"
  QROOT=$records NOW=1210 CROSS=8 level
  expect_field squeeze_age_secs 180 "the age of the last squeeze should be reported"
  expect_field level clear "a settled squeeze reads clear"
  QROOT=$records NOW=1100 CROSS=8 level --config "$(new_config 'pressure-latch-secs=60')"
  expect_field level clear "a shorter settle time releases sooner"
  QROOT=$records NOW=1080 CROSS=8 level --config "$(new_config 'pressure-latch-secs=60')"
  expect_field level refuse "the shorter settle time still holds until it has passed"
  expect_field reason squeeze "the level should name the squeeze"
  pass "a squeeze refuses new starts until the settle time has passed"
}

test_swap_out_burst_counts_as_a_squeeze_and_scales_with_ram() {
  local records
  records=$(new_records burst)
  samples "$records" '1000 7 500 30000 10000'
  # 50 GiB: more than 128 MB swapped out for lack of RAM within a minute.
  QROOT=$records NOW=1030 SWAPOUT=628 check
  expect_code 0 "$rc" "exactly the threshold is not above it"
  QROOT=$records NOW=1030 SWAPOUT=629 check
  expect_code "$REFUSED" "$rc" "a swap-out burst above the threshold should refuse"
  assert_contains "$out" 'reason=squeeze' "a swap-out burst is a squeeze"
  # 16 GiB: the threshold is 0.25% of RAM, 40.96 MB.
  MEMSIZE=$((16 * GIB)) QROOT=$records NOW=1030 SWAPOUT=540 check
  expect_code 0 "$rc" "40 MB a minute is under the threshold on a 16 GiB Mac"
  MEMSIZE=$((16 * GIB)) QROOT=$records NOW=1030 SWAPOUT=541 check
  expect_code "$REFUSED" "$rc" "41 MB a minute is over the threshold on a 16 GiB Mac"
  QROOT=$records NOW=1030 SWAPOUT=541 check
  expect_code 0 "$rc" "the same 41 MB is well under the threshold on a 50 GiB Mac"
  QROOT=$records NOW=1030 SWAPOUT=700 check --config "$(new_config 'swapout-refuse-ram-percent-per-min=1')"
  expect_code 0 "$rc" "a raised threshold (512 MB a minute) lets a 200 MB burst through"
  # Growth is measured over a minute, so an older sample is not compared.
  QROOT=$records NOW=1070 SWAPOUT=900 check
  expect_code 0 "$rc" "swap-outs since a sample over a minute old are not a burst"
  # Without physical RAM there is no threshold, so this reading is not used.
  MEMSIZE=unreadable QROOT=$records NOW=1030 SWAPOUT=9000 check
  expect_code 0 "$rc" "an unreadable RAM size must not turn swap-outs into a refusal"
  pass "a burst of swap-outs for lack of RAM is a squeeze, with a threshold that scales with RAM"
}

test_squeeze_needs_a_recent_reading_to_compare() {
  local records
  records=$(new_records stale)
  # Nothing to compare with: no sample record at all.
  QROOT=$records NOW=1030 CROSS=99 level
  expect_field squeeze_age_secs unknown "with no earlier reading the squeeze is unknown"
  expect_field level clear "an unknown squeeze does not hold a start"
  # A sample too old to compare with.
  samples "$records" '1000 7 500 30000 10000'
  QROOT=$records NOW=1091 CROSS=8 check
  expect_code 0 "$rc" "a counter compared across more than 90 s must not refuse"
  QROOT=$records NOW=1091 CROSS=8 level
  expect_field squeeze_age_secs unknown "a stale sample leaves the squeeze unknown"
  QROOT=$records NOW=1090 CROSS=7 level
  expect_field squeeze_age_secs none "counters compared within 90 s that did not move read none"
  # A counter that went backwards is a restart, not a squeeze.
  samples "$records" '1000 900 5000 30000 10000'
  QROOT=$records NOW=1030 CROSS=3 SWAPOUT=10 check
  expect_code 0 "$rc" "counters that went backwards must not refuse"
  QROOT=$records NOW=1030 CROSS=3 SWAPOUT=10 level
  expect_field squeeze_age_secs none "counters that went backwards read none"
  # Counters that cannot be read now, or were not readable then.
  QROOT=$records NOW=1030 CROSS=unreadable SWAPOUT=unreadable check
  expect_code 0 "$rc" "unreadable counters must not refuse"
  [ -z "$out" ] || fail "unreadable counters should proceed silently, got: $out"
  samples "$records" '1000 - - 30000 10000'
  QROOT=$records NOW=1030 CROSS=99 SWAPOUT=99999 check
  expect_code 0 "$rc" "a sample that could not read the counters gives nothing to compare with"
  # A sample from the future (a clock change) is ignored.
  samples "$records" '5000 7 500 30000 10000'
  QROOT=$records NOW=1030 CROSS=8 check
  expect_code 0 "$rc" "a sample dated after now must not be compared"
  pass "a squeeze is only called from two readings close enough to compare"
}

test_compressor_and_swap_disk_capacity_refuse() {
  SEG=79 check
  expect_code 0 "$rc" "79% of compressor segments should proceed"
  SEG=80 check
  expect_code "$REFUSED" "$rc" "80% of compressor segments should refuse"
  assert_contains "$out" 'the memory compressor is 80% full (limit 80%)' "refusal should give the compressor figure"
  assert_contains "$out" 'reason=capacity' "machine line should name capacity"
  SEG=70 check --config "$(new_config 'compressor-space-refuse-percent=60')"
  expect_code "$REFUSED" "$rc" "a lowered compressor figure should refuse sooner"
  SEG=69 level --config "$(new_config 'compressor-space-refuse-percent=80')"
  expect_field level tight "a compressor within 20 points of its limit reads tight"
  SEG=10 level --config "$(new_config 'compressor-space-refuse-percent=15')"
  expect_field level clear "a compressor figure of 20 or less leaves no tight margin, so it can still read clear"
  SEG=15 level --config "$(new_config 'compressor-space-refuse-percent=15')"
  expect_field level refuse "the lowered compressor figure still refuses at its limit"
  # 50 GiB of RAM: at least 10 GB must be free on the swap disk.
  DISK=10240 check
  expect_code 0 "$rc" "exactly the swap-disk floor should proceed"
  DISK=9000 check
  expect_code "$REFUSED" "$rc" "less than the swap-disk floor should refuse"
  assert_contains "$out" 'only 8.8 GB is free on the swap disk (needs 10 GB)' "refusal should give the free space and the floor"
  assert_contains "$out" 'reason=capacity' "machine line should name capacity"
  # The floor is 20% of RAM once that is more than 10 GB.
  MEMSIZE=$((128 * GIB)) DISK=25000 check
  expect_code "$REFUSED" "$rc" "24.4 GB free is under 20% of 128 GiB"
  assert_contains "$out" '(needs 25.6 GB)' "the floor should scale with RAM"
  MEMSIZE=unreadable DISK=11000 check
  expect_code 0 "$rc" "with RAM unreadable the floor is the fixed 10 GB"
  DISK=6000 check --config "$(new_config 'disk-free-min-gb=5')"
  expect_code 0 "$rc" "a lowered floor should allow 5.9 GB free"
  pass "a nearly full compressor or swap disk refuses a start"
}

test_swap_refuses_only_above_a_ceiling_someone_set() {
  local cfg
  cfg=$(new_config 'swap-limit-gb=30')
  gate 25600 normal --config "$cfg"
  expect_code 0 "$rc" "25 GB of swap is under a 30 GB ceiling"
  gate 31744 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "31 GB of swap is over a 30 GB ceiling"
  assert_contains "$out" 'Not starting a new worker: swap used is 31 GB (ceiling 30 GB).' "refusal should give swap and the ceiling"
  assert_contains "$out" 'limit_gb=30 pressure=normal reason=swap' "machine line should carry the ceiling"
  status 27000 normal --config "$cfg"
  expect_field level tight "swap above 85% of the ceiling holds waiting work"
  expect_field reason swap "the level should name swap"
  expect_field limit_gb 30 "the ceiling should be reported"
  expect_field resume_gb 25.5 "the resume figure is 85% of the ceiling"
  status 26000 normal --config "$cfg"
  expect_field level clear "swap under 85% of the ceiling is clear"
  cfg=$(new_config 'swap-limit-ram-percent=40')
  gate 21811 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "a ceiling can be a share of RAM: 40% of 50 GiB is 20 GB"
  assert_contains "$out" '(ceiling 20 GB)' "the scaled ceiling should be named"
  cfg=$(new_config 'swap-limit-gb=banana')
  gate 99999 normal --config "$cfg"
  expect_code 0 "$rc" "an invalid ceiling sets no ceiling"
  assert_contains "$out" 'ignoring invalid swap-limit-gb' "an invalid ceiling should be reported"
  pass "swap refuses only above a ceiling set in config/memory-gate"
}

test_every_rule_that_holds_is_named() {
  SWAP=2048 PRESSURE=warn UNCOMP=24200 COMP=15800 SEG=90 DISK=9000 check --config "$(new_config 'swap-limit-gb=1')"
  expect_code "$REFUSED" "$rc" "several tripped rules still refuse once"
  assert_contains "$out" 'Not starting a new worker: macOS reports memory pressure is warn; one more worker would leave too little uncompressed memory (60% now, 54% after, needs 55%); the memory compressor is 90% full (limit 80%); only 8.8 GB is free on the swap disk (needs 10 GB); swap used is 2 GB (ceiling 1 GB). Start it anyway' \
    "the message should name every rule that holds, in order"
  assert_contains "$out" 'reason=pressure' "the machine line names the first rule that refused"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_REFUSED: ')" = 1 ] || fail "exactly one machine-readable line expected"
  pass "a refusal names every rule that holds and reports the first as its reason"
}

test_a_missing_reading_never_refuses() {
  # Memory use unreadable: the headroom rule is not applied, and one note says so.
  UNCOMP=unreadable check
  expect_code 0 "$rc" "unreadable memory use should proceed"
  [ "$out" = 'note: memory check could not read memory use; starting anyway' ] \
    || fail "expected exactly one note about memory use, got: $out"
  UNCOMP=1000 COMP=unreadable check
  expect_code 0 "$rc" "half of the memory-use reading is no reading"
  assert_contains "$out" 'could not read memory use' "a half reading should be noted as missing"
  gate 100 unreadable
  expect_code 0 "$rc" "unreadable pressure should proceed"
  [ "$out" = 'note: memory check could not read memory pressure; starting anyway' ] \
    || fail "expected exactly one note about pressure, got: $out"
  PRESSURE=unreadable UNCOMP=unreadable check
  expect_code 0 "$rc" "two unreadable readings should proceed"
  [ "$out" = 'note: memory check could not read memory pressure or memory use; starting anyway' ] \
    || fail "expected one note naming both readings, got: $out"
  # Swap decides nothing unless a ceiling is set, so only then is it missed.
  gate unreadable normal
  expect_code 0 "$rc" "unreadable swap should proceed"
  [ -z "$out" ] || fail "swap that decides nothing should not be noted as missing, got: $out"
  gate unreadable normal --config "$(new_config 'swap-limit-gb=30')"
  expect_code 0 "$rc" "unreadable swap should proceed under a ceiling too"
  assert_contains "$out" 'could not read swap usage' "swap is missed once a ceiling depends on it"
  SEG=unreadable DISK=unreadable CROSS=unreadable SWAPOUT=unreadable check
  expect_code 0 "$rc" "unreadable capacity and counter readings should proceed"
  [ -z "$out" ] || fail "the supporting readings should be missed silently, got: $out"
  # A reading that did arrive still refuses when it trips.
  PRESSURE=unreadable SWAP=unreadable UNCOMP=24200 COMP=15800 check
  expect_code "$REFUSED" "$rc" "a readable tripping reading still refuses"
  assert_contains "$out" 'swap_used_gb=unknown limit_gb=none pressure=unknown reason=headroom' \
    "machine line should mark the missing readings"
  UNCOMP=unreadable gate 100 critical
  expect_code "$REFUSED" "$rc" "pressure alone still refuses"
  assert_contains "$out" 'reason=pressure avail_ratio=unknown' "machine line should mark the missing share"
  # Nothing readable at all.
  SWAP=unreadable PRESSURE=unreadable UNCOMP=unreadable CROSS=unreadable SWAPOUT=unreadable SEG=unreadable \
    DISK=unreadable MEMSIZE=unreadable check
  expect_code 0 "$rc" "no readings at all should proceed"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "expected a one-line note, got: $out"
  SWAP=unreadable PRESSURE=unreadable UNCOMP=unreadable CROSS=unreadable SWAPOUT=unreadable SEG=unreadable \
    DISK=unreadable MEMSIZE=unreadable level
  expect_field level unavailable "no readings at all reads unavailable"
  PRESSURE=unreadable UNCOMP=unreadable CROSS=unreadable SWAPOUT=unreadable SEG=unreadable DISK=unreadable level
  expect_field level unavailable "swap alone decides nothing without a ceiling, so it is not a reading"
  PRESSURE=unreadable UNCOMP=unreadable CROSS=unreadable SWAPOUT=unreadable DISK=unreadable level
  expect_field level clear "one readable healthy reading is enough to read clear"
  rc=0
  out=$(FM_MEMORY_GATE_TEST_OS=Linux FM_MEMORY_GATE_TEST_PRESSURE=critical "$GATE" --task memgate-a-k3 2>&1) || rc=$?
  expect_code 0 "$rc" "non-macOS should proceed"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "expected a one-line note, got: $out"
  assert_contains "$out" 'macOS only' "non-macOS note"
  pass "a reading that cannot be taken never refuses a start, and one that can still does"
}

test_skip_and_switch_off_start_without_reading() {
  local cfg
  PRESSURE=critical UNCOMP=100 COMP=39900 check --skip
  expect_code 0 "$rc" "--skip should start anyway"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_REFUSED' "skip must not print the refusal line"
  cfg=$(new_config $'# memory gate\nenabled=off')
  PRESSURE=critical UNCOMP=100 COMP=39900 check --config "$cfg"
  expect_code 0 "$rc" "enabled=off should switch the check off"
  [ -z "$out" ] || fail "a switched-off check should print nothing, got: $out"
  PRESSURE=critical level --config "$cfg"
  expect_field level off "a switched-off check reads off"
  pass "the skip flag and enabled=off start the worker despite tripping readings"
}

test_headroom_settings_change_the_rule() {
  local cfg key
  # A bigger worker budget reserves more: 8 GB at 1.25x is 10240 MB.
  cfg=$(new_config 'worker-budget-gb=8')
  UNCOMP=32400 COMP=7600 check --config "$cfg"
  expect_code 0 "$rc" "55.4% left after an 8 GB worker should proceed"
  UNCOMP=32000 COMP=8000 check --config "$cfg"
  expect_code "$REFUSED" "$rc" "54.4% left after an 8 GB worker should refuse"
  UNCOMP=32000 COMP=8000 level --config "$cfg"
  expect_field budget_gb 8 "the worker budget should be reported"
  expect_field projected_ratio 0.54 "the share after one more worker should be reported"
  cfg=$(new_config $'headroom-refuse-percent=40\nheadroom-resume-percent=50')
  UNCOMP=18800 COMP=21200 check --config "$cfg"
  expect_code 0 "$rc" "40.6% left should proceed under a 40% figure"
  UNCOMP=18400 COMP=21600 check --config "$cfg"
  expect_code "$REFUSED" "$rc" "39.6% left should refuse under a 40% figure"
  assert_contains "$out" 'needs 40%' "the message should carry the configured figure"
  UNCOMP=22400 COMP=17600 level --config "$cfg"
  expect_field level tight "49.6% left is under a 50% resume figure"
  UNCOMP=22800 COMP=17200 level --config "$cfg"
  expect_field level clear "50.6% left is over a 50% resume figure"
  # Waiting work never resumes below the figure that refuses a start.
  cfg=$(new_config $'headroom-refuse-percent=70\nheadroom-resume-percent=60')
  UNCOMP=30000 COMP=10000 level --config "$cfg"
  expect_field level refuse "68.6% left is under the 70% refusal figure"
  UNCOMP=31000 COMP=9000 level --config "$cfg"
  expect_field level clear "71.1% left is clear, with no tight band below the refusal figure"
  UNCOMP=31000 COMP=9000 check --config "$cfg"
  assert_contains "$out" 'headroom-resume-percent is below headroom-refuse-percent in config/memory-gate, so 70 is used for both' \
    "the corrected setting should be reported"
  # Invalid values keep the defaults, and the start check reports each one.
  cfg=$(new_config $'policy=fastest\nworker-budget-gb=0\nheadroom-refuse-percent=100\nheadroom-resume-percent=x\nsettle-secs=-1\npressure-latch-secs=soon\nswapout-refuse-ram-percent-per-min=0\ncompressor-space-refuse-percent=101\ndisk-free-min-gb=none\nsample-keep-days=0')
  UNCOMP=24200 COMP=15800 SEG=60 level --config "$cfg"
  [ -z "$err" ] || fail "--status must stay silent about config, got: $err"
  expect_field policy headroom "an invalid policy keeps the default"
  expect_field budget_gb 2 "an invalid budget keeps the default"
  expect_field level refuse "invalid figures keep the 55% default"
  UNCOMP=28500 COMP=11500 level --config "$cfg"
  expect_field level tight "invalid figures keep the 65% default"
  UNCOMP=36000 COMP=4000 SEG=60 level --config "$cfg"
  expect_field level tight "an invalid compressor figure keeps the 80% default, so 60% is tight"
  check --config "$cfg"
  expect_code 0 "$rc" "invalid settings must not block a healthy start"
  for key in worker-budget-gb headroom-refuse-percent headroom-resume-percent settle-secs pressure-latch-secs \
    swapout-refuse-ram-percent-per-min compressor-space-refuse-percent disk-free-min-gb sample-keep-days; do
    assert_contains "$out" "ignoring invalid $key in config/memory-gate" "an invalid $key should be reported"
  done
  assert_contains "$out" 'ignoring unrecognized line in config/memory-gate: policy' "an invalid policy should be reported"
  pass "config/memory-gate sets the worker budget and the headroom figures, and a bad line is ignored loudly"
}

test_status_reports_the_level_without_refusing() {
  status 1024 normal
  expect_code 0 "$rc" "--status always succeeds"
  [ -z "$err" ] || fail "--status must be silent on stderr, got: $err"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "--status prints exactly one line, got: $out"
  expect_field level clear "healthy readings read clear"
  expect_field policy headroom "the rule in force should be reported"
  expect_field reason none "a clear level has no reason"
  expect_field swap_used_gb 1 "swap used should be reported"
  expect_field limit_gb none "no ceiling is set by default"
  expect_field resume_gb none "no ceiling means no resume figure"
  expect_field pressure normal "the pressure should be reported"
  expect_field avail_ratio 0.90 "the uncompressed share should be reported"
  expect_field projected_ratio 0.83 "the share after one more worker should be reported"
  expect_field budget_gb 2 "the default worker budget is 2 GB"
  expect_field settling 0 "no starts are settling"
  expect_field seg_percent 10 "compressor segments should be reported"
  expect_field disk_free_gb 200 "swap-disk free space should be reported"
  # Between the two figures a start passes and waiting work keeps waiting.
  UNCOMP=28600 COMP=11400 level
  expect_field level clear "65.1% left after one more worker is clear"
  UNCOMP=28500 COMP=11500 level
  expect_field level tight "64.8% left after one more worker is tight"
  expect_field reason headroom "the level should name headroom"
  UNCOMP=28500 COMP=11500 check
  expect_code 0 "$rc" "a tight level still lets a start through"
  UNCOMP=24200 COMP=15800 level
  expect_code 0 "$rc" "--status never refuses"
  expect_field level refuse "54.1% left after one more worker reads refuse"
  expect_field reason headroom "the level should name headroom"
  SEG=59 level
  expect_field level clear "compressor segments 21 points under the limit are clear"
  SEG=60 level
  expect_field level tight "compressor segments within 20 points of the limit are tight"
  expect_field reason capacity "the level should name capacity"
  status 100 warn
  expect_field level refuse "memory pressure reads refuse on its own"
  expect_field reason pressure "the level should name pressure"
  UNCOMP=unreadable level
  expect_field level clear "the other readings are enough to read clear"
  expect_field avail_ratio unknown "an unreadable share should be marked"
  expect_field projected_ratio unknown "an unreadable share should be marked after too"
  OS_NAME=Linux status 99999 critical
  expect_field level unavailable "a non-macOS host reads unavailable"
  [ -z "$err" ] || fail "--status must stay silent off macOS, got: $err"
  run_gate --status --task memgate-a-k3
  expect_code 2 "$rc" "--status takes no task"
  run_gate --status --sample
  expect_code 2 "$rc" "--status and --sample cannot be combined"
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
  cfg=$(swap_config $'queue=off\nresume-percent=50\nresume-dwell-secs=0\ndispatch-spacing-secs=10\nstuck-alert-secs=600\nreclaim=off\nreclaim-after-secs=0\nreclaim-batch=5')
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
  cfg=$(swap_config $'resume-percent=150\nresume-dwell-secs=soon\ndispatch-spacing-secs=-1\nstuck-alert-secs=0\nreclaim-after-secs=x\nreclaim-batch=0\nqueue=maybe')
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

# --- the admission record: starts let through but not yet visible ------------

# reserve <home> <task> [extra gate args...]: record a start that was let through.
reserve() {
  local home=$1 task=$2
  shift 2
  GATE_HOME=$home run_gate --reserve --task "$task" "$@"
  expect_code 0 "$rc" "--reserve always succeeds"
  [ -z "$out$err" ] || fail "--reserve should print nothing, got: $out$err"
}

test_recent_starts_are_counted_before_they_show_in_the_readings() {
  local records
  records=$(new_records settle)
  # 58.6% would be left after one more worker: a pass on its own.
  QROOT=$records NOW=1000 UNCOMP=26000 COMP=14000 check
  expect_code 0 "$rc" "the first start of a burst should proceed"
  assert_absent "$records" "a start check must not record anything itself"
  QROOT=$records NOW=1000 reserve /homes/main alpha
  QROOT=$records NOW=1005 UNCOMP=26000 COMP=14000 check
  expect_code "$REFUSED" "$rc" "the start just let through must count against the next one"
  assert_contains "$out" 'one more worker and the 1 just started would leave too little uncompressed memory (65% now, 52% after, needs 55%)' \
    "the message should say a recent start was counted"
  QROOT=$records NOW=1005 UNCOMP=26000 COMP=14000 level
  expect_field settling 1 "the settling start should be reported"
  expect_field projected_ratio 0.52 "the projected share should include the settling start"
  expect_field avail_ratio 0.65 "the share now is unchanged by a settling start"
  # The same request asking again is not counted against itself.
  QROOT=$records NOW=1005 UNCOMP=26000 COMP=14000 GATE_HOME=/homes/main run_gate --task alpha
  expect_code 0 "$rc" "a start must not be refused for its own earlier reservation"
  # The same task name in another home is another start.
  QROOT=$records NOW=1005 UNCOMP=26000 COMP=14000 GATE_HOME=/homes/other run_gate --task alpha
  expect_code "$REFUSED" "$rc" "another home's start of the same name still sees the reservation"
  # Recording the same start twice counts it once.
  QROOT=$records NOW=1010 reserve /homes/main alpha
  QROOT=$records NOW=1010 reserve /homes/other alpha
  QROOT=$records NOW=1010 reserve /homes/main beta
  QROOT=$records NOW=1020 level
  expect_field settling 3 "three distinct starts are settling"
  expect_field projected_ratio 0.64 "each settling start reserves one worker budget"
  # A start stops counting once it has had settle-secs to show in the readings.
  QROOT=$records NOW=1189 level
  expect_field settling 3 "179 s after the last start all three still count"
  QROOT=$records NOW=1190 level
  expect_field settling 0 "180 s after the last start none count"
  QROOT=$records NOW=1021 level --config "$(new_config 'settle-secs=10')"
  expect_field settling 0 "a shorter settle time stops counting sooner"
  QROOT=$records NOW=1019 level --config "$(new_config 'settle-secs=10')"
  expect_field settling 3 "the shorter settle time still counts a start inside it"
  # The record keeps only starts that still count.
  QROOT=$records NOW=2000 reserve /homes/main gamma
  [ "$(wc -l < "$records/admissions" | tr -d ' ')" = 1 ] || fail "starts that no longer count should be dropped: $(cat "$records/admissions")"
  [ "$(cat "$records/admissions")" = "2000"$'\t'"/homes/main"$'\t'"gamma" ] \
    || fail "the admission record should hold epoch, home, and task: $(cat "$records/admissions")"
  pass "starts let through are counted until they have had time to show in the readings"
}

test_reserve_and_sample_do_nothing_when_the_rule_does_not_use_them() {
  local records verb cfg
  for verb in reserve sample; do
    records=$(new_records "noop-$verb")
    set -- "--$verb"
    [ "$verb" != reserve ] || set -- "$@" --task alpha
    QROOT=$records NOW=1000 run_gate "$@" --config "$SWAP_CFG"
    expect_code 0 "$rc" "--$verb under policy=swap should succeed"
    assert_absent "$records" "--$verb must write nothing under policy=swap"
    cfg=$(new_config 'enabled=off')
    QROOT=$records NOW=1000 run_gate "$@" --config "$cfg"
    expect_code 0 "$rc" "--$verb with the check off should succeed"
    assert_absent "$records" "--$verb must write nothing with the check off"
    OS_NAME=Linux QROOT=$records NOW=1000 run_gate "$@"
    expect_code 0 "$rc" "--$verb off macOS should succeed"
    [ -z "$out$err" ] || fail "--$verb off macOS should print nothing, got: $out$err"
    assert_absent "$records" "--$verb must write nothing off macOS"
    # A record directory that cannot be created is not an error either.
    printf 'not a directory\n' > "$TMP_ROOT/blocker.$verb"
    QROOT="$TMP_ROOT/blocker.$verb/records" NOW=1000 run_gate "$@"
    expect_code 0 "$rc" "--$verb with an unusable record directory should succeed"
  done
  run_gate --reserve
  expect_code 2 "$rc" "--reserve needs a task"
  run_gate --sample --task alpha
  expect_code 2 "$rc" "--sample takes no task"
  run_gate --reserve --sample --task alpha
  expect_code 2 "$rc" "--reserve and --sample cannot be combined"
  pass "--reserve and --sample write nothing under policy=swap, with the check off, or off macOS, and never fail"
}

# --- the sample record: what the squeeze rule compares against ---------------

test_sample_records_the_counters_for_the_next_check() {
  local records
  records=$(new_records sample)
  QROOT=$records NOW=1000 CROSS=7 SWAPOUT=500 UNCOMP=30000 COMP=10000 run_gate --sample
  expect_code 0 "$rc" "--sample always succeeds"
  [ -z "$out$err" ] || fail "--sample should print nothing, got: $out$err"
  [ "$(cat "$records/samples")" = '1000 7 500 30000 10000' ] || fail "the sample line should hold the readings: $(cat "$records/samples")"
  [ "$(cat "$records/sample-stamp")" = 1000 ] || fail "the stamp should hold the sample time: $(cat "$records/sample-stamp")"
  # A reading that could not be taken is recorded as missing, not as zero.
  QROOT=$records NOW=1030 CROSS=unreadable SWAPOUT=500 UNCOMP=unreadable run_gate --sample
  [ "$(sed -n 2p "$records/samples")" = '1030 - 500 - -' ] || fail "missing readings should be dashes: $(sed -n 2p "$records/samples")"
  QROOT=$records NOW=1060 CROSS=unreadable SWAPOUT=unreadable UNCOMP=unreadable run_gate --sample
  [ "$(wc -l < "$records/samples" | tr -d ' ')" = 2 ] || fail "a sample with nothing readable should not be recorded"
  [ "$(cat "$records/sample-stamp")" = 1030 ] || fail "the stamp should still name the last recorded sample"
  # Two samples and a check: the squeeze the samples caught holds the start.
  records=$(new_records sample-flow)
  QROOT=$records NOW=1000 CROSS=7 run_gate --sample
  QROOT=$records NOW=1030 CROSS=9 run_gate --sample
  QROOT=$records NOW=1040 CROSS=9 check
  expect_code "$REFUSED" "$rc" "a squeeze caught between two samples should refuse the next start"
  assert_contains "$out" 'pushing memory out to disk 10s ago' "the squeeze should be dated by the sample that caught it"
  pass "--sample records the kernel counters, and the next check compares against them"
}

test_old_samples_are_dropped() {
  local records now=$((100 * DAY))
  records=$(new_records prune)
  # Nothing is dropped until the oldest line is a day past the keep time.
  samples "$records" "$((now - 14 * DAY - 3600)) 1 1 1 1" "$((now - DAY)) 2 2 2 2"
  QROOT=$records NOW=$now run_gate --sample
  [ "$(wc -l < "$records/samples" | tr -d ' ')" = 3 ] || fail "pruning should wait until a day past the keep time"
  samples "$records" "$((now - 16 * DAY)) 1 1 1 1" "$((now - 15 * DAY)) 2 2 2 2" "$((now - 13 * DAY)) 3 3 3 3"
  QROOT=$records NOW=$now CROSS=7 SWAPOUT=500 UNCOMP=30000 COMP=10000 run_gate --sample
  [ "$(cat "$records/samples")" = "$((now - 13 * DAY)) 3 3 3 3"$'\n'"$now 7 500 30000 10000" ] \
    || fail "samples older than 14 days should be dropped: $(cat "$records/samples")"
  samples "$records" "$((now - 3 * DAY)) 1 1 1 1" "$((now - 3600)) 2 2 2 2"
  QROOT=$records NOW=$now run_gate --sample --config "$(new_config 'sample-keep-days=1')"
  [ "$(wc -l < "$records/samples" | tr -d ' ')" = 2 ] || fail "sample-keep-days should shorten the keep time: $(cat "$records/samples")"
  assert_no_grep "$((now - 3 * DAY)) " "$records/samples" "the three-day-old sample should be gone"
  pass "samples older than sample-keep-days are dropped about once a day"
}

test_gate_and_queue_agree_on_where_the_records_live() {
  local fakehome="$TMP_ROOT/userhome" home="$TMP_ROOT/home.records" dir n
  mkdir -p "$fakehome" "$home/state" "$home/config" "$home/data"
  dir="$fakehome/.local/state/firstmate/memory-queue"
  for n in 1 2; do
    env -u FM_MEMORY_QUEUE_ROOT -u XDG_STATE_HOME HOME="$fakehome" FM_HOME="$home" FM_ROOT_OVERRIDE='' \
      FM_STATE_OVERRIDE='' FM_DATA_OVERRIDE='' FM_PROJECTS_OVERRIDE='' FM_CONFIG_OVERRIDE='' \
      FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_QUEUE_TEST_NOW=1000 "$QUEUE" tick \
      || fail "a tick with nothing queued should succeed"
  done
  # The queue's tick asks the gate for a sample only when the stamp it reads is
  # old, so one line after two ticks means both looked in the same place.
  assert_present "$dir/sample-stamp" "the sample should land under the user's state directory"
  [ "$(wc -l < "$dir/samples" | tr -d ' ')" = 1 ] || fail "the queue should find the gate's stamp and not sample twice: $(cat "$dir/samples")"
  pass "the gate writes its records where the queue looks for them"
}

# --- policy=swap, the fallback rule --------------------------------------------

test_swap_policy_refuses_above_the_swap_limit() {
  swap_gate 1024 normal
  expect_code 0 "$rc" "healthy readings should proceed"
  [ -z "$out" ] || fail "healthy readings should print nothing, got: $out"
  swap_gate 20480 normal
  expect_code 0 "$rc" "swap exactly at the limit is not above it"
  swap_gate 21811 normal
  expect_code "$REFUSED" "$rc" "swap above the limit should refuse"
  assert_contains "$out" 'Not starting a new worker: swap used is 21.3 GB (limit 20 GB), memory pressure is normal.' \
    "refusal should give the readings and the limit"
  assert_contains "$out" 'Start it anyway with --skip-memory-check, or free memory first.' "refusal should say how to override"
  assert_contains "$out" 'FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=21.3 limit_gb=20 pressure=normal reason=swap' \
    "refusal should carry the machine-readable line"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_REFUSED: ')" = 1 ] || fail "exactly one machine-readable line expected"
  # None of the newer readings takes part in this rule.
  UNCOMP=100 COMP=39900 SEG=99 DISK=1 swap_gate 1024 normal
  expect_code 0 "$rc" "policy=swap must not read memory use, the compressor, or the swap disk"
  UNCOMP=100 COMP=39900 swap_status 1024 normal
  expect_field level clear "policy=swap decides on swap and pressure alone"
  expect_field policy swap "the rule in force should be reported"
  expect_field avail_ratio unknown "policy=swap does not report a share it does not read"
  pass "policy=swap refuses above the swap limit with the plain message, the machine line, and exit 75"
}

test_swap_policy_pressure_refuses_even_with_low_swap() {
  local pressure
  for pressure in warn critical; do
    swap_gate 100 "$pressure"
    expect_code "$REFUSED" "$rc" "pressure $pressure should refuse"
    assert_contains "$out" "memory pressure is $pressure" "message should name pressure $pressure"
    assert_contains "$out" "FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=0.1 limit_gb=20 pressure=$pressure reason=pressure" \
      "machine line should name pressure $pressure"
  done
  pass "policy=swap: memory pressure warn or critical refuses on its own"
}

test_swap_policy_setting_changes_threshold() {
  local cfg
  cfg=$(swap_config 'swap-limit-gb=30')
  gate 25600 normal --config "$cfg"
  expect_code 0 "$rc" "raised limit should allow 25 GB"
  gate 31744 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "raised limit should still refuse above 30 GB"
  assert_contains "$out" 'limit_gb=30' "machine line should carry the configured limit"
  cfg=$(swap_config 'swap-limit-gb=5')
  gate 6144 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "lowered limit should refuse 6 GB"
  cfg=$(swap_config 'swap-limit-gb=banana')
  gate 21811 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "an invalid setting must not disable the check"
  assert_contains "$out" 'ignoring invalid swap-limit-gb' "invalid setting should be reported"
  pass "policy=swap: config/memory-gate changes the threshold, and a bad line is ignored loudly"
}

test_swap_policy_default_limit_scales_with_physical_ram() {
  # 16 GiB of RAM: 40% is a 6.4 GB limit, so 7 GB used refuses.
  MEMSIZE=$((16 * GIB)) swap_gate 7168 normal
  expect_code "$REFUSED" "$rc" "a 16 GiB Mac should refuse at 7 GB of swap"
  assert_contains "$out" 'limit_gb=6.4' "the limit should be 40% of 16 GiB"
  MEMSIZE=$((16 * GIB)) swap_gate 6144 normal
  expect_code 0 "$rc" "a 16 GiB Mac should allow 6 GB of swap"
  # 128 GiB of RAM: 40% is 51.2 GB, so 25 GB used proceeds.
  MEMSIZE=$((128 * GIB)) swap_gate 25600 normal
  expect_code 0 "$rc" "a 128 GiB Mac should allow 25 GB of swap"
  MEMSIZE=$((128 * GIB)) swap_gate 53248 normal
  expect_code "$REFUSED" "$rc" "a 128 GiB Mac should refuse at 52 GB of swap"
  assert_contains "$out" 'limit_gb=51.2' "the limit should be 40% of 128 GiB"
  # 8 GiB of RAM: 40% would be 3.2 GB, but the limit never drops below 4 GB.
  MEMSIZE=$((8 * GIB)) swap_gate 3584 normal
  expect_code 0 "$rc" "the 4 GB floor should allow 3.5 GB on a small Mac"
  MEMSIZE=$((8 * GIB)) swap_gate 4608 normal
  expect_code "$REFUSED" "$rc" "the 4 GB floor should refuse 4.5 GB on a small Mac"
  assert_contains "$out" 'limit_gb=4 ' "the floor should be 4 GB"
  # Unreadable RAM: the fixed 20 GB limit, with one note.
  MEMSIZE=unreadable swap_gate 19456 normal
  expect_code 0 "$rc" "unreadable RAM should fall back to the fixed 20 GB limit"
  assert_contains "$out" 'physical RAM could not be read, so the fixed 20 GB swap limit applies' "the fallback should be noted"
  MEMSIZE=unreadable swap_gate 21811 normal
  expect_code "$REFUSED" "$rc" "the fixed fallback limit should still refuse above 20 GB"
  assert_contains "$out" 'limit_gb=20 ' "the fallback limit should be 20 GB"
  pass "policy=swap: the built-in limit is 40% of physical RAM, never below 4 GB, and 20 GB when RAM cannot be read"
}

test_swap_policy_configured_limits_override_the_default() {
  local cfg
  # An explicit GB limit ignores RAM size entirely.
  cfg=$(swap_config 'swap-limit-gb=10')
  MEMSIZE=$((128 * GIB)) gate 11264 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "an explicit 10 GB limit should refuse 11 GB on any Mac"
  assert_contains "$out" 'limit_gb=10 ' "the machine line should carry the explicit limit"
  # An explicit percentage replaces the built-in 40%.
  cfg=$(swap_config 'swap-limit-ram-percent=25')
  MEMSIZE=$((64 * GIB)) gate 17408 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "25% of 64 GiB is a 16 GB limit, so 17 GB refuses"
  assert_contains "$out" 'limit_gb=16 ' "the scaled limit should be 16 GB on 64 GiB at 25%"
  MEMSIZE=$((128 * GIB)) gate 25600 normal --config "$cfg"
  expect_code 0 "$rc" "25% of 128 GiB is a 32 GB limit, so 25 GB proceeds"
  # The percentage wins when both are set, and the GB value is its fallback.
  cfg=$(swap_config $'swap-limit-gb=10\nswap-limit-ram-percent=25')
  MEMSIZE=$((64 * GIB)) gate 12288 normal --config "$cfg"
  expect_code 0 "$rc" "the percentage should win over the GB value when RAM is readable"
  MEMSIZE=unreadable gate 12288 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "the GB value should apply when RAM cannot be read"
  assert_contains "$out" 'swap-limit-ram-percent is ignored and the fixed 10 GB limit applies' "the fallback should be noted"
  cfg=$(swap_config 'swap-limit-ram-percent=lots')
  gate 21811 normal --config "$cfg"
  expect_code "$REFUSED" "$rc" "an invalid percentage must not disable the check"
  assert_contains "$out" 'ignoring invalid swap-limit-ram-percent' "an invalid percentage should be reported"
  pass "policy=swap: config/memory-gate can set the limit in GB or as a percentage of RAM, per workstation"
}

test_swap_policy_status_levels() {
  # 50 GiB of RAM: limit 20 GB, resume threshold 85% of it, 17 GB.
  swap_status 1024 normal
  expect_code 0 "$rc" "--status always succeeds"
  [ -z "$err" ] || fail "--status must be silent on stderr, got: $err"
  expect_field level clear "low swap should read clear"
  expect_field limit_gb 20 "the limit should be reported"
  expect_field resume_gb 17 "the resume threshold should be 85% of the limit"
  expect_field swap_used_gb 1 "swap used should be reported"
  swap_status 17408 normal
  expect_field level clear "swap exactly at the resume threshold is clear"
  swap_status 17500 normal
  expect_field level tight "swap between the resume threshold and the limit is tight"
  expect_field reason swap "the level should name swap"
  swap_status 20480 normal
  expect_field level tight "swap exactly at the limit is tight, not refused"
  swap_status 20500 normal
  expect_code 0 "$rc" "--status never refuses"
  expect_field level refuse "swap above the limit reads refuse"
  swap_status 100 warn
  expect_field level refuse "memory pressure reads refuse on its own"
  expect_field pressure warn "the pressure should be reported"
  swap_status unreadable normal
  expect_field level clear "one readable healthy signal is enough to read clear"
  expect_field swap_used_gb unknown "an unreadable reading should be marked"
  swap_status unreadable unreadable
  expect_field level unavailable "no readings at all reads unavailable"
  pass "policy=swap: --status reports clear, tight, refuse, or unavailable from swap and pressure"
}

test_swap_policy_unreadable_proceeds_with_one_note() {
  swap_gate unreadable normal
  expect_code 0 "$rc" "unreadable swap should proceed"
  [ "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" = 1 ] || fail "expected a one-line note, got: $out"
  assert_contains "$out" 'note: memory check could not read swap usage; starting anyway' "swap note"
  swap_gate 100 unreadable
  expect_code 0 "$rc" "unreadable pressure should proceed"
  assert_contains "$out" 'could not read memory pressure' "pressure note"
  swap_gate unreadable unreadable
  expect_code 0 "$rc" "both unreadable should proceed"
  # A reading that did arrive still refuses when it trips.
  swap_gate unreadable warn
  expect_code "$REFUSED" "$rc" "a readable tripping signal still refuses"
  assert_contains "$out" 'swap used could not be read' "refusal should say which reading is missing"
  assert_contains "$out" 'swap_used_gb=unknown' "machine line should mark the missing reading"
  pass "policy=swap: a reading failure proceeds with a one-line note"
}

# --- this machine's real readings ----------------------------------------------

test_real_readings_run_read_only_and_fast() {
  if [ "$(uname -s)" != Darwin ]; then
    pass "real readings skipped off macOS (covered by the non-macOS case)"
    return 0
  fi
  local start end records var
  local unset_args=()
  for var in OS NOW SWAP_USED_MB PRESSURE MEMSIZE_BYTES UNCOMPRESSED_MB COMPRESSOR_MB SWAP_CROSSINGS SWAPOUT_MB \
    SEG_PERCENT DISK_FREE_MB; do
    unset_args+=(-u "FM_MEMORY_GATE_TEST_$var")
  done
  records=$(new_records real)
  start=$(date +%s)
  rc=0
  out=$(env "${unset_args[@]}" FM_MEMORY_QUEUE_ROOT="$records" "$GATE" --task memgate-a-k3 2>&1) || rc=$?
  end=$(date +%s)
  case "$rc" in 0|"$REFUSED") : ;; *) fail "real readings should proceed or refuse, got exit $rc: $out" ;; esac
  [ $((end - start)) -le 2 ] || fail "real readings took too long"
  out=$(env "${unset_args[@]}" FM_MEMORY_QUEUE_ROOT="$records" "$GATE" --status 2>&1) || fail "--status on real readings should succeed"
  case "$(status_field level)" in clear|tight|refuse) ;; *) fail "real readings should give a real level: $out" ;; esac
  printf '%s' "$(status_field avail_ratio)" | grep -Eq '^(0\.[0-9][0-9]|1\.00)$' \
    || fail "the real uncompressed share should be a ratio: $out"
  printf '%s' "$(status_field seg_percent)" | grep -Eq '^[0-9]+$' || fail "the real compressor figure should be a percent: $out"
  assert_absent "$records" "a start check and a status read must write nothing"
  env "${unset_args[@]}" FM_MEMORY_QUEUE_ROOT="$records" "$GATE" --sample || fail "--sample on real readings should succeed"
  [ "$(awk 'NF == 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/' "$records/samples" | wc -l | tr -d ' ')" = 1 ] \
    || fail "a real sample should hold five numbers: $(cat "$records/samples" 2>&1)"
  pass "real readings parse on this host (exit $rc)"
}

# --- fm-spawn.sh integration -------------------------------------------------

# make_home <name>: a home with a queued backlog item and its own queue root.
# spawn_in refuses by default: it injects memory pressure "warn" unless a case
# sets PRESSURE=normal, and UNCOMP and COMP set the uncompressed share.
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
    FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB="${UNCOMP:-36000}" FM_MEMORY_GATE_TEST_COMPRESSOR_MB="${COMP:-4000}" \
    FM_MEMORY_GATE_TEST_SWAP_CROSSINGS=7 FM_MEMORY_GATE_TEST_SWAPOUT_MB=500 \
    FM_MEMORY_GATE_TEST_SEG_PERCENT=10 FM_MEMORY_GATE_TEST_DISK_FREE_MB=204800 \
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
    FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB="${UNCOMP:-36000}" FM_MEMORY_GATE_TEST_COMPRESSOR_MB="${COMP:-4000}" \
    FM_MEMORY_GATE_TEST_SWAP_CROSSINGS=7 FM_MEMORY_GATE_TEST_SWAPOUT_MB=500 \
    FM_MEMORY_GATE_TEST_SEG_PERCENT=10 FM_MEMORY_GATE_TEST_DISK_FREE_MB=204800 \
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
    assert_contains "$out" 'Not starting a new worker: macOS reports memory pressure is warn.' \
      "$kind refusal message"
    assert_contains "$out" 'FM_SPAWN_MEMORY_REFUSED: task=memgate-a-k3 swap_used_gb=21.3 limit_gb=none pressure=warn reason=pressure avail_ratio=0.90' \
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
  PRESSURE=warn NOW=6201 queue_in "$home" dispatch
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
  # A local figure moves the line: 54% left refuses by default and passes at 50%.
  printf 'queue=off\n' > "$home/config/memory-gate"
  PRESSURE=normal UNCOMP=24200 COMP=15800 spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "54% left after one more worker refuses by default"
  assert_contains "$out" 'reason=headroom' "the refusal should name headroom"
  printf 'headroom-refuse-percent=50\n' > "$home/config/memory-gate"
  PRESSURE=normal UNCOMP=24200 COMP=15800 spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "a lowered headroom figure must start anyway: $out"
  # The fallback rule is one line away, and decides on swap as it always did.
  printf 'policy=swap\n' > "$home/config/memory-gate"
  SWAP=21811 PRESSURE=normal UNCOMP=36000 COMP=4000 spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off --skip-memory-check
  [ "$rc" -ne "$REFUSED" ] || fail "--skip-memory-check must start anyway under policy=swap: $out"
  printf 'policy=swap\nqueue=off\n' > "$home/config/memory-gate"
  SWAP=21811 PRESSURE=normal spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "policy=swap refuses above its swap limit"
  assert_contains "$out" 'swap used is 21.3 GB (limit 20 GB), memory pressure is normal.' "policy=swap keeps its own message"
  printf 'policy=swap\nswap-limit-gb=30\n' > "$home/config/memory-gate"
  SWAP=21811 PRESSURE=normal spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "a raised swap limit must start anyway: $out"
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

test_spawn_counts_each_start_against_the_next() {
  local home
  # 58.6% would be left after one more worker: one start passes, a second does not.
  home=$(make_home burst)
  PRESSURE=normal UNCOMP=26000 COMP=14000 spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "the first start of a burst must pass: $out"
  PRESSURE=normal UNCOMP=26000 COMP=14000 spawn_in "$home" memgate-b-k4 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "a second start right behind the first must be refused"$'\n'"$out"
  assert_contains "$out" 'one more worker and the 1 just started would leave too little uncompressed memory' \
    "the refusal should say the start just let through was counted"
  assert_contains "$out" 'FM_SPAWN_MEMORY_QUEUED: task=memgate-b-k4' "the refused start should be queued like any other"
  # A start that skipped the check still costs memory, so it counts too.
  home=$(make_home burst-skip)
  printf 'queue=off\n' > "$home/config/memory-gate"
  PRESSURE=normal UNCOMP=26000 COMP=14000 spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off --skip-memory-check
  [ "$rc" -ne "$REFUSED" ] || fail "--skip-memory-check must start: $out"
  PRESSURE=normal UNCOMP=26000 COMP=14000 spawn_in "$home" memgate-b-k4 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "a start behind a skipped check must count the skipped start"$'\n'"$out"
  # A refused start was never let through, so it is not counted.
  home=$(make_home burst-refused)
  printf 'queue=off\n' > "$home/config/memory-gate"
  spawn_in "$home" memgate-a-k3 "$home" --harness codex --mode no-mistakes --yolo off
  expect_code "$REFUSED" "$rc" "memory pressure refuses the first start"
  PRESSURE=normal UNCOMP=26000 COMP=14000 spawn_in "$home" memgate-b-k4 "$home" --harness codex --mode no-mistakes --yolo off
  [ "$rc" -ne "$REFUSED" ] || fail "a refused start must not count against the next one: $out"
  pass "each start that is let through, checked or skipped, counts against the next one"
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
  assert_contains "$help" 'FM_SPAWN_MEMORY_REFUSED: task=<id> swap_used_gb=<n|unknown> limit_gb=<n|none>' "gate --help should own the line format"
  assert_contains "$help" 'reason=<pressure|squeeze|headroom|capacity|swap>' "gate --help should own the refusal reasons"
  assert_contains "$help" 'FM_MEMORY_STATUS: level=' "gate --help should own the status line format"
  help=$("$QUEUE" --help 2>&1)
  assert_contains "$help" 'FM_SPAWN_MEMORY_QUEUED: task=<id>' "the queue's --help should own the queued line format"
  pass "the flag, the machine lines, and the exit code are documented in --help"
}

test_healthy_readings_proceed_silently
test_too_little_uncompressed_memory_refuses
test_pressure_warn_and_critical_refuse_on_their_own
test_a_recent_squeeze_refuses_until_it_has_settled
test_swap_out_burst_counts_as_a_squeeze_and_scales_with_ram
test_squeeze_needs_a_recent_reading_to_compare
test_compressor_and_swap_disk_capacity_refuse
test_swap_refuses_only_above_a_ceiling_someone_set
test_every_rule_that_holds_is_named
test_a_missing_reading_never_refuses
test_skip_and_switch_off_start_without_reading
test_headroom_settings_change_the_rule
test_status_reports_the_level_without_refusing
test_status_carries_the_queue_settings
test_recent_starts_are_counted_before_they_show_in_the_readings
test_reserve_and_sample_do_nothing_when_the_rule_does_not_use_them
test_sample_records_the_counters_for_the_next_check
test_old_samples_are_dropped
test_gate_and_queue_agree_on_where_the_records_live
test_swap_policy_refuses_above_the_swap_limit
test_swap_policy_pressure_refuses_even_with_low_swap
test_swap_policy_setting_changes_threshold
test_swap_policy_default_limit_scales_with_physical_ram
test_swap_policy_configured_limits_override_the_default
test_swap_policy_status_levels
test_swap_policy_unreadable_proceeds_with_one_note
test_real_readings_run_read_only_and_fast
test_spawn_refuses_ship_and_scout_and_creates_nothing
test_refused_spawn_is_queued_with_its_exact_arguments
test_queued_request_restarts_through_the_real_spawn_path
test_new_spawn_waits_behind_queued_work
test_queue_switches_and_failures_keep_the_refusal_honest
test_spawn_healthy_readings_are_not_gated
test_spawn_skip_flag_and_local_setting
test_spawn_gate_failure_fails_open
test_spawn_counts_each_start_against_the_next
test_relaunch_and_secondmate_are_never_gated
test_batch_passes_skip_and_keeps_the_refusal_code
test_help_documents_the_flag_the_line_and_the_code

echo '# all fm-spawn-memory-gate tests passed'
