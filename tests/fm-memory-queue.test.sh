#!/usr/bin/env bash
# Behavior tests for the machine-wide waiting-on-memory queue
# (bin/fm-memory-queue.sh).
#
# Everything is driven through the script's own verbs. Memory readings come from
# the gate's documented FM_MEMORY_GATE_TEST_* variables, the queue clock from
# FM_MEMORY_QUEUE_TEST_NOW, and the working-hours clock from
# FM_AUTONOMOUS_MODE_TEST_NOW. The start command and the control plane are
# replaced through the script's documented test variables with stubs that
# record exactly what they were asked to do, so a test can prove both what the
# queue started and that it never asked for anything but an idle-only stop.
# The real control plane's idle-only stop is pinned in tests/fm-control.test.sh,
# and the real spawn integration in tests/fm-spawn-memory-gate.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

Q="$ROOT/bin/fm-memory-queue.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-memory-queue)
REFUSED=75
RAM=51539607552           # 48 GiB
# A memory level is injected as MB of compressed memory out of TOTAL_MB in use.
# One more worker (2 GB, reserved at 1.25x) must leave 55% uncompressed for a
# start to pass and 65% for waiting work to resume.
TOTAL_MB=40000
CLEAR=1000                # 91% would be left: waiting work resumes
TIGHT=13500               # 59% would be left: a start passes, waiting work waits
SHORT=30000               # 18% would be left: a start is refused
# America/Los_Angeles, Friday: the second working hours begin, and the one before.
WORK_HOURS_BEGIN=1796401800
BEFORE_WORK_HOURS=1796401799
WORK_HOURS_LAST_SECOND=1796432399
AFTER_WORK_HOURS=1796432400
MODE_EPOCH=$WORK_HOURS_BEGIN
PRESSURE=normal

# new_world <name>: a fresh queue root and stub directory.
new_world() {
  WORLD="$TMP_ROOT/$1"
  QROOT="$WORLD/queue"
  STUB="$WORLD/stub"
  MODE_EPOCH=$WORK_HOURS_BEGIN
  PRESSURE=normal
  mkdir -p "$WORLD" "$STUB"
  cat > "$STUB/spawn" <<'SH'
#!/usr/bin/env bash
# One line per start, written in a single write so parallel starts never tear.
printf '%s\t%s\n' "$FM_HOME" "$1" >> "$STUB/spawn.log"
printf '%s\0' "$@" > "$STUB/args.$(basename "$FM_HOME").$1"
printf '%s\n' "${FM_MEMORY_QUEUE_DISPATCH_TASK:-}" > "$STUB/dispatch-task.$1"
if [ -f "$STUB/spawn-kill-parent" ]; then
  rm -f "$STUB/spawn-kill-parent"
  kill -9 "$PPID"
  exit 0
fi
rc=0
[ ! -f "$STUB/spawn-rc" ] || rc=$(cat "$STUB/spawn-rc")
[ "$rc" != 0 ] || : > "$FM_HOME/state/$1.meta"
exit "$rc"
SH
  cat > "$STUB/control" <<'SH'
#!/usr/bin/env bash
id=$1
shift
printf '%s %s\n' "$id" "$*" >> "$STUB/control.log"
case "$*" in
  'exit --if-idle --dry-run'|'exit --if-idle') ;;
  *) printf 'UNSAFE %s %s\n' "$id" "$*" >> "$STUB/control.log"; exit 1 ;;
esac
activity=idle
[ ! -f "$STUB/activity.$id" ] || activity=$(cat "$STUB/activity.$id")
case "$activity:$*" in
  idle:*--dry-run|idle-then-busy:*--dry-run|idle-with-note:*--dry-run) printf 'would-stop %s harness=claude worktree=x\n' "$id" ;;
  idle:*) printf 'stopped %s harness=claude worktree=x\n' "$id" ;;
  idle-with-note:*)
    echo "note: the busy record was refreshed before the stop" >&2
    printf 'stopped %s harness=claude worktree=x\n' "$id" ;;
  stopped:*) printf 'already-stopped %s harness=claude worktree=x\n' "$id" ;;
  busy:*|unknown:*|idle-then-busy:*)
    echo "refused: task $id is not idle (activity: $activity)" >&2
    exit 3 ;;
  *) echo "error: the recorded endpoint is gone" >&2; exit 1 ;;
esac
SH
  cat > "$STUB/crew-state" <<'SH'
#!/usr/bin/env bash
if [ -f "$STUB/crew.$1" ]; then
  cat "$STUB/crew.$1"
else
  printf 'state: done · source: status-log · finished\n'
fi
SH
  chmod +x "$STUB/spawn" "$STUB/control" "$STUB/crew-state"
  : > "$STUB/spawn.log"
  : > "$STUB/control.log"
}

# new_home <name>: a firstmate home in the current world; echoes its path.
new_home() {
  local home="$WORLD/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  printf '%s\n' "$home"
}

# level_envs <compressed-mb>: the memory readings for that level, one per line.
# Everything but the compressed share reads healthy and never changes, except
# that a case may set CROSSINGS to move the kernel's swap-threshold counter.
level_envs() {
  printf '%s\n' "FM_MEMORY_GATE_TEST_OS=Darwin" "FM_MEMORY_GATE_TEST_MEMSIZE_BYTES=$RAM" \
    "FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB=$((TOTAL_MB - $1))" "FM_MEMORY_GATE_TEST_COMPRESSOR_MB=$1" \
    "FM_MEMORY_GATE_TEST_SWAP_USED_MB=0" "FM_MEMORY_GATE_TEST_SWAP_CROSSINGS=${CROSSINGS:-0}" \
    "FM_MEMORY_GATE_TEST_SWAPOUT_MB=0" "FM_MEMORY_GATE_TEST_SEG_PERCENT=10" \
    "FM_MEMORY_GATE_TEST_DISK_FREE_MB=200000"
}

# q <home> <compressed-mb> <now|real> <args...>: one queue command against the
# world's queue. Combined output lands in $out and the status in $rc.
q() {
  local home=$1 level=$2 now=$3
  local envs line
  shift 3
  envs=("FM_HOME=$home" "FM_MEMORY_QUEUE_ROOT=$QROOT" "STUB=$STUB"
    "FM_MEMORY_GATE_TEST_PRESSURE=$PRESSURE"
    "FM_AUTONOMOUS_MODE_TEST_NOW=$MODE_EPOCH"
    "FM_MEMORY_QUEUE_TEST_SPAWN=$STUB/spawn" "FM_MEMORY_QUEUE_TEST_CONTROL=$STUB/control"
    "FM_MEMORY_QUEUE_TEST_CREW_STATE=$STUB/crew-state")
  while IFS= read -r line; do envs+=("$line"); done < <(level_envs "$level")
  [ "$now" = real ] || envs+=("FM_MEMORY_QUEUE_TEST_NOW=$now")
  rc=0
  out=$(env "${envs[@]}" "$Q" "$@" 2>&1) || rc=$?
}

# queue_files: every name in the world's queue directory, sorted, space-ended.
queue_files() {
  local f
  for f in "$QROOT"/.[!.]* "$QROOT"/*; do
    [ ! -e "$f" ] || printf '%s ' "${f##*/}"
  done
}

# enqueue <home> <now> <id> [spawn args...]: a refused start joins the queue.
enqueue() {
  local home=$1 now=$2 id=$3
  shift 3
  if [ $# -eq 0 ]; then set -- "$id" /projects/demo --mode no-mistakes --yolo off; fi
  q "$home" "$SHORT" "$now" enqueue --task "$id" --kind ship --reason "memory was short" -- "$@"
  expect_code 0 "$rc" "enqueue of $id should succeed"$'\n'"$out"
}

wake_count() {  # <home> <text>
  local n
  n=$(grep -cF -- "$2" "$1/state/.wake-queue" 2>/dev/null) || true
  printf '%s\n' "${n:-0}"
}

started() {  # prints the started task ids, in start order
  cut -f2 "$STUB/spawn.log"
}

waiting_ids() {  # <home>: the queue in start order, one id per line
  q "$1" "$CLEAR" "${2:-real}" list
  printf '%s\n' "$out" | sed -n 's/^  [0-9][0-9]*\. \([^ ]*\) .*/\1/p'
}

set_mtime() {  # <epoch> <path>...
  local epoch=$1 stamp
  shift
  stamp=$(date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null) || stamp=$(date -d "@$epoch" +%Y%m%d%H%M.%S)
  touch -t "$stamp" "$@"
}

# add_worker <home> <id> [kind] [mode] [pushed|unpushed]: a worker with a real
# local copy, a brief, a task record, and a finished status.
add_worker() {
  local home=$1 id=$2 kind=${3:-ship} mode=${4:-no-mistakes} pushed=${5:-pushed}
  local proj wt
  proj="$WORLD/proj-$(basename "$home")-$id"
  wt="$WORLD/wt-$(basename "$home")-$id"
  fm_git_worktree "$proj" "$wt" "fm/$id"
  [ "$pushed" != pushed ] || git -C "$wt" push -q origin "fm/$id"
  mkdir -p "$home/data/$id"
  printf '# brief for %s\n' "$id" > "$home/data/$id/brief.md"
  fm_write_meta "$home/state/$id.meta" "window=fmses:fm-$id" "worktree=$wt" \
    "project=$proj" "harness=claude" "kind=$kind" "mode=$mode"
  printf 'done: finished\n' > "$home/state/$id.status"
}

worktree_of() {  # <home> <id>
  sed -n 's/^worktree=//p' "$1/state/$2.meta"
}

commit_in() {  # <worktree>
  git -C "$1" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -q --allow-empty -m "more work"
}

stopped_ids() {  # worker ids the control plane was asked to really stop
  sed -n 's/^\([^ ]*\) exit --if-idle$/\1/p' "$STUB/control.log"
}

assert_no_unsafe_control() {
  assert_no_grep 'UNSAFE ' "$STUB/control.log" "the control plane was asked for something other than an idle-only stop"
}

# --- a refused request is durable ---------------------------------------------

test_refused_request_is_recorded_with_its_exact_arguments() {
  local home expected
  new_world exact
  home=$(new_home main)
  enqueue "$home" 1000 alpha alpha "/projects/with space/demo" --mode no-mistakes --yolo off \
    --harness "claude --append 'quoted \$word'" ""
  assert_contains "$out" 'FM_SPAWN_MEMORY_QUEUED: task=alpha position=1 waiting=1 notice=owed' \
    "the first queued request should be told it owes the captain one message"
  assert_contains "$out" 'will start on its own when memory recovers' "the plain line should say it starts on its own"
  [ "$(printf '%s\n' "$out" | grep -c '^FM_SPAWN_MEMORY_QUEUED: ')" = 1 ] || fail "exactly one machine-readable line expected"
  [ "$(cat "$home/state/.memory-queue-waiting")" = 1 ] || fail "the home should record one waiting request"

  q "$home" "$CLEAR" 1100 tick --now
  q "$home" "$CLEAR" 1220 tick --now
  q "$home" "$CLEAR" 1221 dispatch
  expect_code 0 "$rc" "the recovered request should start"$'\n'"$out"
  assert_contains "$out" 'FM_MEMORY_QUEUE_DISPATCH: result=started task=alpha remaining=0' "dispatch should report the start"
  expected="$WORLD/expected-args"
  printf '%s\0' alpha "/projects/with space/demo" --mode no-mistakes --yolo off \
    --harness "claude --append 'quoted \$word'" "" > "$expected"
  cmp -s "$expected" "$STUB/args.main.alpha" || fail "the start must receive exactly the arguments the refused request had"
  [ "$(cat "$STUB/dispatch-task.alpha")" = alpha ] || fail "the start should be told which queued task it is"
  assert_absent "$home/state/.memory-queue-waiting" "nothing is waiting once the request started"
  pass "a refused request is recorded and later started with exactly its original arguments"
}

test_requeueing_the_same_request_keeps_its_place() {
  local home
  new_world requeue
  home=$(new_home main)
  enqueue "$home" 1000 alpha alpha /projects/old --mode no-mistakes --yolo off
  enqueue "$home" 1010 beta
  enqueue "$home" 1500 alpha alpha /projects/new --mode direct-PR --yolo off
  assert_contains "$out" 'task=alpha position=1 waiting=2' "a repeat must keep the original place in line"
  [ "$(waiting_ids "$home" 1600 | tr '\n' ' ')" = 'alpha beta ' ] || fail "the repeat must not duplicate or reorder the request"
  q "$home" "$CLEAR" 1600 tick --now
  q "$home" "$CLEAR" 1720 tick --now
  q "$home" "$CLEAR" 1721 dispatch
  printf '%s\0' alpha /projects/new --mode direct-PR --yolo off > "$WORLD/expected-args"
  cmp -s "$WORLD/expected-args" "$STUB/args.main.alpha" || fail "a repeat should start with its newest arguments"
  pass "queueing the same request again keeps one entry, its place, and the newest arguments"
}

test_queue_survives_a_firstmate_restart() {
  local home
  new_world restart
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  enqueue "$home" 1010 beta
  # A restart: no process survives, and the home's undelivered wake records are
  # gone. Only what the queue wrote durably may carry the requests forward.
  rm -f "$home/state/.wake-queue" "$home/state/.wake-queue.seq"
  [ "$(waiting_ids "$home" 5000 | tr '\n' ' ')" = 'alpha beta ' ] || fail "both requests must still be queued after a restart"
  q "$home" "$SHORT" 5000 tick --now
  [ "$(wake_count "$home" 'memory-queue notice:')" = 1 ] \
    || fail "an unacknowledged waiting-for-memory message must be raised again after a restart"
  q "$home" "$CLEAR" 5100 tick --now
  q "$home" "$CLEAR" 5220 tick --now
  q "$home" "$CLEAR" 5221 dispatch
  q "$home" "$CLEAR" 5320 tick --now
  q "$home" "$CLEAR" 5321 dispatch
  [ "$(started | tr '\n' ' ')" = 'alpha beta ' ] || fail "both requests should start, in order, after the restart: $(started | tr '\n' ' ')"
  pass "queued requests survive a firstmate restart and still start in order"
}

test_start_killed_midway_is_not_lost() {
  local home
  new_world killed
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  q "$home" "$CLEAR" 1100 tick --now
  q "$home" "$CLEAR" 1220 tick --now
  : > "$STUB/spawn-kill-parent"
  q "$home" "$CLEAR" 1221 dispatch
  [ "$rc" -ne 0 ] || fail "the killed start should not report success"
  assert_absent "$home/state/alpha.meta" "the killed start created no worker"
  [ "$(waiting_ids "$home" 1300 | tr '\n' ' ')" = 'alpha ' ] || fail "a request whose start was killed must still be queued"
  q "$home" "$CLEAR" 1320 tick --now
  q "$home" "$CLEAR" 1321 dispatch
  expect_code 0 "$rc" "the request should start on the next attempt"$'\n'"$out"
  assert_contains "$out" 'result=started task=alpha' "the retried start should succeed"
  [ "$(started | grep -c '^alpha$')" = 2 ] || fail "the request should have been attempted exactly twice"
  pass "a start killed midway returns to the queue and starts on the next attempt"
}

# --- concurrent homes -----------------------------------------------------------

drain_home() {  # <home>: tick and start until nothing is waiting anywhere
  local home=$1 i=0
  while [ "$i" -lt 300 ]; do
    q "$home" "$CLEAR" real tick --now
    q "$home" "$CLEAR" real dispatch
    case "$out" in *'reason=nothing-is-waiting'*) return 0 ;; esac
    i=$((i + 1))
  done
  return 1
}

test_concurrent_homes_lose_nothing_and_start_nothing_twice() {
  local main mate n pids=() pid owed total
  new_world concurrent
  main=$(new_home main)
  mate=$(new_home mate)
  printf 'resume-dwell-secs=0\ndispatch-spacing-secs=0\n' > "$main/config/memory-gate"
  printf 'resume-dwell-secs=0\ndispatch-spacing-secs=0\n' > "$mate/config/memory-gate"
  for n in 1 2 3 4; do
    ( q "$main" "$SHORT" real enqueue --task "main-$n" --kind ship -- "main-$n" /projects/demo --mode no-mistakes --yolo off
      printf '%s\n' "$out" > "$WORLD/enqueue.main-$n.out" ) &
    pids+=("$!")
    ( q "$mate" "$SHORT" real enqueue --task "mate-$n" --kind scout -- "mate-$n" /projects/demo --scout
      printf '%s\n' "$out" > "$WORLD/enqueue.mate-$n.out" ) &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || fail "a concurrent enqueue failed"; done
  total=$(waiting_ids "$main" | wc -l | tr -d ' ')
  [ "$total" = 8 ] || fail "all 8 concurrently queued requests must be recorded, found $total"
  owed=$(cat "$WORLD"/enqueue.*.out | grep -c 'notice=owed')
  [ "$owed" = 1 ] || fail "exactly one request across both homes should owe the captain a message, got $owed"

  # Two controllers for the main home and one for the other, all at once.
  pids=()
  ( drain_home "$main" ) & pids+=("$!")
  ( drain_home "$main" ) & pids+=("$!")
  ( drain_home "$mate" ) & pids+=("$!")
  for pid in "${pids[@]}"; do wait "$pid" || fail "a home did not finish draining the queue"; done

  [ "$(wc -l < "$STUB/spawn.log" | tr -d ' ')" = 8 ] \
    || fail "exactly 8 starts expected, got: $(tr '\n' ' ' < "$STUB/spawn.log")"
  [ "$(sort -u "$STUB/spawn.log" | wc -l | tr -d ' ')" = 8 ] || fail "a request was started twice"
  for n in 1 2 3 4; do
    grep -qF "$main"$'\t'"main-$n" "$STUB/spawn.log" || fail "main-$n was lost or started by the wrong home"
    grep -qF "$mate"$'\t'"mate-$n" "$STUB/spawn.log" || fail "mate-$n was lost or started by the wrong home"
  done
  [ -z "$(waiting_ids "$main")" ] || fail "nothing should still be queued"
  pass "two homes queueing and starting at once lose no request and start none twice"
}

# --- order ------------------------------------------------------------------

test_priority_then_arrival_order_across_homes() {
  local main mate
  new_world order
  main=$(new_home main)
  mate=$(new_home mate)
  enqueue "$main" 1000 alpha
  enqueue "$mate" 1005 delta
  enqueue "$main" 1010 beta
  enqueue "$main" 1020 gamma
  [ "$(waiting_ids "$main" 1030 | tr '\n' ' ')" = 'alpha delta beta gamma ' ] || fail "default order should be arrival order across homes"
  q "$main" "$CLEAR" 1030 prioritize gamma 10
  expect_code 0 "$rc" "prioritize should succeed"$'\n'"$out"
  [ "$(waiting_ids "$main" 1030 | tr '\n' ' ')" = 'gamma alpha delta beta ' ] || fail "a lower priority number should start first"
  q "$main" "$CLEAR" 1030 prioritize gamma soon
  expect_code 2 "$rc" "a non-numeric priority should be refused"
  q "$main" "$CLEAR" 1030 prioritize delta 1
  [ "$rc" -ne 0 ] || fail "a home must not reprioritize another home's request"

  q "$main" "$CLEAR" 1100 tick --now
  q "$mate" "$CLEAR" 1100 tick --now
  q "$main" "$CLEAR" 1220 tick --now
  q "$mate" "$CLEAR" 1220 tick --now
  [ "$(wake_count "$mate" 'memory-queue ready:')" = 0 ] || fail "a home whose request is not next must not be told to start"
  q "$mate" "$CLEAR" 1221 dispatch
  assert_contains "$out" 'result=none reason=next-belongs-to-another-home' "a home must not start out of turn"
  [ -z "$(started)" ] || fail "nothing may start out of turn"
  q "$main" "$CLEAR" 1222 dispatch
  assert_contains "$out" 'result=started task=gamma' "the prioritized request starts first"
  q "$main" "$CLEAR" 1320 tick --now
  q "$main" "$CLEAR" 1321 dispatch
  q "$mate" "$CLEAR" 1420 tick --now
  [ "$(wake_count "$mate" 'memory-queue ready: memory has recovered and delta is next')" = 1 ] \
    || fail "the other home should be told when its request becomes next"
  q "$mate" "$CLEAR" 1421 dispatch
  q "$main" "$CLEAR" 1520 tick --now
  q "$main" "$CLEAR" 1521 dispatch
  [ "$(started | tr '\n' ' ')" = 'gamma alpha delta beta ' ] || fail "starts should follow priority then arrival: $(started | tr '\n' ' ')"
  pass "requests start by priority and then arrival, one machine-wide order across homes"
}

test_new_request_waits_behind_queued_ones() {
  local home
  new_world behind
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  enqueue "$home" 1010 beta
  q "$home" "$CLEAR" 1020 should-wait --task gamma
  expect_code "$REFUSED" "$rc" "a new request must wait behind queued ones even when memory looks fine"
  q "$home" "$CLEAR" 1020 should-wait --task alpha
  expect_code 0 "$rc" "the request at the head of the queue does not wait for itself"
  q "$home" "$CLEAR" 1020 should-wait --task beta
  expect_code "$REFUSED" "$rc" "a queued request still waits for the one ahead of it"
  q "$home" "$CLEAR" 1020 prioritize alpha 90
  q "$home" "$CLEAR" 1020 prioritize beta 90
  q "$home" "$CLEAR" 1020 should-wait --task gamma
  expect_code 0 "$rc" "a new request does not wait for requests deliberately ranked below it"
  pass "a new request joins the queue behind waiting ones instead of jumping it"
}

# --- hysteresis -----------------------------------------------------------------

test_work_starts_only_after_memory_stays_recovered() {
  local home
  new_world hysteresis
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  enqueue "$home" 1010 beta
  q "$home" "$TIGHT" 2000 tick --now
  q "$home" "$TIGHT" 2200 tick --now
  [ "$(wake_count "$home" 'memory-queue ready:')" = 0 ] || fail "memory that would pass a start but not resume waiting work must not start work"
  q "$home" "$TIGHT" 2201 dispatch
  assert_contains "$out" 'result=none task=alpha reason=not-ready' "dispatch must refuse while memory has only just enough room for a start"
  PRESSURE=warn
  q "$home" "$CLEAR" 2300 tick --now
  q "$home" "$CLEAR" 2500 tick --now
  [ "$(wake_count "$home" 'memory-queue ready:')" = 0 ] || fail "memory pressure must hold queued work even with plenty of memory left"
  PRESSURE=normal
  q "$home" "$CLEAR" 3000 tick --now
  q "$home" "$TIGHT" 3060 tick --now
  q "$home" "$CLEAR" 3100 tick --now
  q "$home" "$CLEAR" 3219 tick --now
  [ "$(wake_count "$home" 'memory-queue ready:')" = 0 ] || fail "a dip back to barely enough memory must restart the wait"
  q "$home" "$CLEAR" 3219 dispatch
  assert_contains "$out" 'reason=not-ready' "dispatch must refuse before memory has stayed recovered long enough"
  [ -z "$(started)" ] || fail "nothing may start before memory has stayed recovered"
  q "$home" "$CLEAR" 3220 tick --now
  [ "$(wake_count "$home" 'memory-queue ready: memory has recovered and alpha is next')" = 1 ] \
    || fail "firstmate should be told once memory has stayed recovered"
  q "$home" "$CLEAR" 3221 dispatch
  assert_contains "$out" 'result=started task=alpha remaining=1' "the first request starts"
  q "$home" "$CLEAR" 3250 tick --now
  q "$home" "$CLEAR" 3250 dispatch
  assert_contains "$out" 'result=none task=beta reason=not-ready' "the next start must wait out the spacing period"
  [ "$(started | tr '\n' ' ')" = 'alpha ' ] || fail "only one request may start per spacing period"
  q "$home" "$CLEAR" 3311 tick --now
  q "$home" "$CLEAR" 3312 dispatch
  assert_contains "$out" 'result=started task=beta remaining=0' "the second request starts after the spacing period"
  pass "queued work starts only after memory stays recovered, one start per spacing period"
}

test_memory_short_again_at_start_keeps_the_request() {
  local home
  new_world again
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  q "$home" "$CLEAR" 1100 tick --now
  q "$home" "$CLEAR" 1220 tick --now
  echo "$REFUSED" > "$STUB/spawn-rc"
  q "$home" "$CLEAR" 1221 dispatch
  expect_code "$REFUSED" "$rc" "a start refused for memory again should report that"
  assert_contains "$out" 'result=refused task=alpha reason=memory-short-again remaining=1' "the refusal should be reported"
  [ "$(waiting_ids "$home" 1300 | tr '\n' ' ')" = 'alpha ' ] || fail "the request must stay queued"
  q "$home" "$CLEAR" 1330 tick --now
  q "$home" "$CLEAR" 1331 dispatch
  assert_contains "$out" 'reason=not-ready' "a refusal at start restarts the recovery wait"
  echo 0 > "$STUB/spawn-rc"
  q "$home" "$CLEAR" 1450 tick --now
  q "$home" "$CLEAR" 1451 dispatch
  assert_contains "$out" 'result=started task=alpha' "the request starts once memory has recovered again"
  pass "a start refused for memory again stays queued and waits for recovery again"
}

test_tick_runs_on_its_own_cadence() {
  local home
  new_world cadence
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  q "$home" "$SHORT" 1000 tick
  q "$home" "$CLEAR" 1010 tick
  q "$home" "$CLEAR" 1030 tick
  q "$home" "$CLEAR" 1149 tick
  [ "$(wake_count "$home" 'memory-queue ready:')" = 0 ] \
    || fail "a tick inside the cadence window must not have taken a reading"
  q "$home" "$CLEAR" 1150 tick --now
  [ "$(wake_count "$home" 'memory-queue ready:')" = 1 ] || fail "the recovery wait should be measured from the first reading taken"
  pass "the watcher's tick takes a reading at most once per cadence window"
}

# --- the memory sample the check compares against ------------------------------

sample_count() {
  local n=0
  [ ! -f "$QROOT/samples" ] || n=$(wc -l < "$QROOT/samples" | tr -d ' ')
  printf '%s\n' "$n"
}

test_tick_keeps_one_memory_sample_for_the_whole_machine() {
  local main other
  new_world sample
  main=$(new_home main)
  other=$(new_home other)
  # Nothing is queued anywhere: the sample is still taken.
  q "$main" "$CLEAR" 1000 tick
  [ "$(sample_count)" = 1 ] || fail "the first tick should take a sample"
  q "$other" "$CLEAR" 1010 tick
  q "$main" "$CLEAR" 1029 tick
  [ "$(sample_count)" = 1 ] || fail "no home may sample again inside the sample interval"
  q "$other" "$CLEAR" 1030 tick
  [ "$(sample_count)" = 2 ] || fail "whichever home ticks first after the interval takes the next sample"
  q "$main" "$CLEAR" 1031 tick
  [ "$(sample_count)" = 2 ] || fail "the other home must see that sample and not repeat it"
  # A clock that went backwards must not stop sampling.
  q "$main" "$CLEAR" 500 tick
  [ "$(sample_count)" = 3 ] || fail "a stamp from the future should be replaced, not waited out"
  # A damaged stamp is replaced rather than trusted.
  printf 'soon\n' > "$QROOT/sample-stamp"
  q "$main" "$CLEAR" 501 tick
  [ "$(sample_count)" = 4 ] || fail "an unreadable stamp should not stop sampling"
  printf '0988\n' > "$QROOT/sample-stamp"
  q "$main" "$CLEAR" 502 tick
  expect_code 0 "$rc" "a stamp with a leading zero must not break the tick"$'\n'"$out"
  [ -z "$out" ] || fail "a stamp with a leading zero must not make the tick complain: $out"
  [ "$(sample_count)" = 5 ] || fail "a stamp with a leading zero should be replaced"
  assert_absent "$QROOT/entries" "sampling must not create the queue itself"
  assert_absent "$main/state/.wake-queue" "sampling must not wake firstmate"
  # Under the fallback rule nothing compares samples, so none is taken, and the
  # memory check is still asked only once per sample interval.
  new_world sample-swap
  main=$(new_home main)
  printf 'policy=swap\n' > "$main/config/memory-gate"
  q "$main" "$CLEAR" 1000 tick
  assert_absent "$QROOT/samples" "policy=swap must leave no sample behind"
  printf 'policy=headroom\n' > "$main/config/memory-gate"
  q "$main" "$CLEAR" 1029 tick
  assert_absent "$QROOT/samples" "a tick inside the sample interval must not ask the memory check again"
  q "$main" "$CLEAR" 1030 tick
  [ "$(sample_count)" = 1 ] || fail "the next interval should ask the memory check again"
  # A home whose rule takes no sample must not hold back one that does.
  new_world sample-mixed
  main=$(new_home main)
  other=$(new_home other)
  printf 'policy=swap\n' > "$other/config/memory-gate"
  q "$other" "$CLEAR" 1000 tick
  q "$main" "$CLEAR" 1001 tick
  [ "$(sample_count)" = 1 ] || fail "a policy=swap tick must not stop a headroom home from sampling"
  q "$other" "$CLEAR" 1031 tick
  q "$main" "$CLEAR" 1032 tick
  [ "$(sample_count)" = 2 ] || fail "the headroom home should keep sampling while a policy=swap home ticks first"
  pass "the watcher's tick keeps one memory sample for the whole machine, about every 30 s"
}

test_squeeze_caught_by_the_samples_holds_queued_work() {
  local home
  new_world squeeze
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  q "$home" "$CLEAR" 1100 tick --now
  # The kernel pushed memory out to disk between these two ticks.
  CROSSINGS=1 q "$home" "$CLEAR" 1130 tick --now
  CROSSINGS=1 q "$home" "$CLEAR" 1250 tick --now
  CROSSINGS=1 q "$home" "$CLEAR" 1309 tick --now
  [ "$(wake_count "$home" 'memory-queue ready:')" = 0 ] \
    || fail "queued work must not start while a squeeze is still settling, however much memory reads free"
  CROSSINGS=1 q "$home" "$CLEAR" 1309 dispatch
  assert_contains "$out" 'reason=not-ready' "dispatch must refuse while the squeeze is settling"
  # 180 s after the squeeze the level is clear, and the recovery wait starts there.
  CROSSINGS=1 q "$home" "$CLEAR" 1310 tick --now
  CROSSINGS=1 q "$home" "$CLEAR" 1429 tick --now
  [ "$(wake_count "$home" 'memory-queue ready:')" = 0 ] || fail "the recovery wait should be measured from when the squeeze settled"
  CROSSINGS=1 q "$home" "$CLEAR" 1430 tick --now
  [ "$(wake_count "$home" 'memory-queue ready: memory has recovered and alpha is next')" = 1 ] \
    || fail "queued work should be offered once the squeeze has settled and memory has stayed recovered"
  pass "a squeeze the samples caught holds queued work until it has settled"
}

# --- fail-open and switches ----------------------------------------------------

test_empty_queue_costs_nothing_and_says_nothing() {
  local home
  new_world quiet
  home=$(new_home main)
  q "$home" "$SHORT" 1000 tick
  expect_code 0 "$rc" "a tick with nothing queued should succeed"
  [ -z "$out" ] || fail "a tick with nothing queued must print nothing, got: $out"
  [ "$(queue_files)" = 'sample-stamp samples ' ] \
    || fail "a tick with nothing queued may leave only the memory sample behind: $(queue_files)"
  assert_absent "$home/state/.wake-queue" "a tick with nothing queued must not wake firstmate"
  q "$home" "$CLEAR" 1000 should-wait --task alpha
  expect_code 0 "$rc" "nothing queued means nothing to wait behind"
  q "$home" "$CLEAR" 1000 dispatch
  assert_contains "$out" 'result=none reason=nothing-is-waiting remaining=0' "dispatch with nothing queued reports that"
  pass "an empty queue is silent, keeps only the memory sample, and never holds a start"
}

test_unusable_queue_never_blocks_a_start() {
  local home saved
  new_world unusable
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  saved=$QROOT
  printf 'not a directory\n' > "$WORLD/blocker"
  QROOT="$WORLD/blocker/queue"
  q "$home" "$CLEAR" 1010 should-wait --task beta
  expect_code 0 "$rc" "a queue that cannot be read must let a start proceed"
  q "$home" "$CLEAR" 1010 tick --now
  expect_code 0 "$rc" "a queue that cannot be used must not fail the watcher"
  q "$home" "$SHORT" 1010 enqueue --task beta --kind ship -- beta /projects/demo --mode no-mistakes --yolo off
  [ "$rc" -ne 0 ] || fail "a request that could not be recorded must report failure, not success"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_QUEUED:' "an unrecorded request must not claim to be queued"
  QROOT=$saved
  [ "$(waiting_ids "$home" 1020 | tr '\n' ' ')" = 'alpha ' ] || fail "the real queue must be untouched"
  pass "an unusable queue lets starts proceed and reports an unrecorded request as a failure"
}

test_queue_off_stops_new_entries_only() {
  local home
  new_world off
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  printf 'queue=off\n' > "$home/config/memory-gate"
  q "$home" "$SHORT" 1010 enqueue --task beta --kind ship -- beta /projects/demo --mode no-mistakes --yolo off
  expect_code 0 "$rc" "enqueue with the queue off should report plainly, not fail"
  assert_contains "$out" 'FM_SPAWN_MEMORY_NOT_QUEUED: task=beta reason=queue-off' "the request should be reported as not queued"
  assert_not_contains "$out" 'FM_SPAWN_MEMORY_QUEUED:' "nothing should claim to be queued"
  q "$home" "$CLEAR" 1010 should-wait --task gamma
  expect_code 0 "$rc" "with the queue off a new request must not be told to wait behind it"
  [ "$(waiting_ids "$home" 1020 | tr '\n' ' ')" = 'alpha ' ] || fail "the entry queued before the switch must remain"
  q "$home" "$CLEAR" 1100 tick --now
  q "$home" "$CLEAR" 1220 tick --now
  q "$home" "$CLEAR" 1221 dispatch
  assert_contains "$out" 'result=started task=alpha' "an entry queued before the switch still starts"
  printf 'enabled=off\n' > "$home/config/memory-gate"
  enqueue "$home" 2000 delta
  q "$home" "$CLEAR" 2010 should-wait --task epsilon
  expect_code 0 "$rc" "with the memory check off nothing is held back for memory"
  pass "queue=off records no new request and holds nothing back, while queued entries still start"
}

test_request_started_by_hand_leaves_the_queue() {
  local home
  new_world byhand
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  : > "$home/state/alpha.meta"
  q "$home" "$SHORT" 1100 tick --now
  [ -z "$(waiting_ids "$home" 1200)" ] || fail "a request whose worker exists must leave the queue"
  assert_absent "$home/state/.memory-queue-waiting" "the home should record nothing waiting"
  rm -f "$home/state/alpha.meta"
  enqueue "$home" 1300 beta
  assert_contains "$out" 'notice=owed' "a later low-memory episode owes the captain a fresh message"
  pass "a queued request whose worker was started by hand leaves the queue"
}

# --- captain messages -----------------------------------------------------------

test_one_waiting_message_per_episode() {
  local main other
  new_world notice
  main=$(new_home main)
  other=$(new_home other)
  enqueue "$main" 1000 alpha
  assert_contains "$out" 'notice=owed' "the request that opens an episode owes the message"
  enqueue "$other" 1010 beta
  assert_contains "$out" 'notice=already-told' "a later request in the same episode owes nothing"
  enqueue "$main" 1020 gamma
  assert_contains "$out" 'notice=already-told' "a later request in the same episode owes nothing"
  q "$main" "$SHORT" 1119 tick --now
  q "$other" "$SHORT" 1119 tick --now
  [ "$(wake_count "$main" 'memory-queue notice:')$(wake_count "$other" 'memory-queue notice:')" = 00 ] \
    || fail "firstmate must get time to tell the captain before the message is raised again"
  q "$other" "$SHORT" 1130 tick --now
  q "$main" "$SHORT" 1131 tick --now
  q "$other" "$SHORT" 1400 tick --now
  q "$main" "$SHORT" 1401 tick --now
  [ "$(( $(wake_count "$main" 'memory-queue notice:') + $(wake_count "$other" 'memory-queue notice:') ))" = 1 ] \
    || fail "an unacknowledged message must be raised exactly once across all homes"
  pass "one waiting-for-memory message is owed per episode, and raised once more only if unacknowledged"
}

test_acknowledged_message_is_not_raised_again() {
  local home
  new_world acked
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  q "$home" "$SHORT" 1010 ack-notice
  expect_code 0 "$rc" "ack-notice should succeed"$'\n'"$out"
  q "$home" "$SHORT" 1200 tick --now
  q "$home" "$SHORT" 2000 tick --now
  [ "$(wake_count "$home" 'memory-queue notice:')" = 0 ] || fail "an acknowledged message must never be raised again"
  pass "an acknowledged waiting-for-memory message is never raised again"
}

test_secondmate_defers_captain_messages_to_a_running_main_home() {
  local main mate
  new_world defer
  main=$(new_home main)
  mate=$(new_home mate)
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  enqueue "$mate" 1000 alpha
  q "$main" "$SHORT" 1100 tick --now
  q "$mate" "$SHORT" 1200 tick --now
  [ "$(wake_count "$mate" 'memory-queue notice:')" = 0 ] \
    || fail "a secondmate home must leave the captain message to a main home that is running"
  q "$main" "$SHORT" 1210 tick --now
  [ "$(wake_count "$main" 'memory-queue notice:')" = 1 ] || fail "the running main home should raise the message"

  new_world nodefer
  mate=$(new_home mate)
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  enqueue "$mate" 1000 alpha
  q "$mate" "$SHORT" 1200 tick --now
  [ "$(wake_count "$mate" 'memory-queue notice:')" = 1 ] \
    || fail "with no main home running, the secondmate home must raise the message itself"
  pass "a secondmate home leaves captain messages to a running main home and raises them itself otherwise"
}

test_stuck_alert_fires_once_per_stuck_episode() {
  local home
  new_world stuck
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  enqueue "$home" 1010 beta
  q "$home" "$SHORT" 1010 ack-notice
  q "$home" "$SHORT" 4599 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 0 ] || fail "no stuck alert before an hour without movement"
  q "$home" "$SHORT" 4600 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 1 ] || fail "one stuck alert after an hour without movement"
  q "$home" "$SHORT" 5000 tick --now
  q "$home" "$SHORT" 9000 tick --now
  q "$home" "$SHORT" 20000 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 1 ] || fail "the stuck alert must not repeat while nothing has moved"
  # Movement: one request starts, then the rest stalls again.
  q "$home" "$CLEAR" 20100 tick --now
  q "$home" "$CLEAR" 20220 tick --now
  q "$home" "$CLEAR" 20221 dispatch
  assert_contains "$out" 'result=started task=alpha' "one request starts"
  q "$home" "$SHORT" 23820 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 1 ] || fail "the hour is counted again from the last start"
  q "$home" "$SHORT" 23821 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 2 ] || fail "a new stall after movement is a new stuck episode"
  q "$home" "$SHORT" 30000 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 2 ] || fail "the second stuck alert must not repeat either"
  pass "queued work that has not moved for an hour raises exactly one alert per stuck episode"
}

test_stuck_alert_respects_the_configured_period() {
  local home
  new_world stuckcfg
  home=$(new_home main)
  printf 'stuck-alert-secs=600\n' > "$home/config/memory-gate"
  enqueue "$home" 1000 alpha
  q "$home" "$SHORT" 1599 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 0 ] || fail "no alert before the configured period"
  q "$home" "$SHORT" 1600 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 1 ] || fail "the alert should follow the configured period"
  pass "the stuck alert period is configurable"
}

test_failed_request_does_not_keep_an_episode_open() {
  local home
  new_world failedepisode
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  q "$home" "$SHORT" 1010 ack-notice
  q "$home" "$CLEAR" 1100 tick --now
  q "$home" "$CLEAR" 1220 tick --now
  echo 9 > "$STUB/spawn-rc"
  q "$home" "$CLEAR" 1221 dispatch
  expect_code 1 "$rc" "a start that failed for another reason should report failure"
  echo 0 > "$STUB/spawn-rc"
  q "$home" "$CLEAR" 1300 tick --now
  enqueue "$home" 20000 beta
  assert_contains "$out" 'notice=owed' "a request after the failed one opens a new episode and owes the message"
  q "$home" "$SHORT" 20010 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 0 ] \
    || fail "a request that has only just arrived must not raise a stuck alert"
  q "$home" "$SHORT" 23610 tick --now
  [ "$(wake_count "$home" 'memory-queue stuck:')" = 1 ] \
    || fail "the stuck hour counts from the new episode"
  q "$home" "$CLEAR" 23620 list
  assert_contains "$out" 'alpha  state=failed' "the failed request must stay in the queue"
  pass "a request left failed does not hold a low-memory episode open"
}

# --- failed starts and deliberate removal --------------------------------------

test_failed_start_is_kept_until_retried_or_dropped() {
  local home
  new_world failed
  home=$(new_home main)
  enqueue "$home" 1000 alpha
  enqueue "$home" 1010 beta
  q "$home" "$CLEAR" 1100 tick --now
  q "$home" "$CLEAR" 1220 tick --now
  echo 9 > "$STUB/spawn-rc"
  q "$home" "$CLEAR" 1221 dispatch
  expect_code 1 "$rc" "a start that failed for another reason should report failure"
  assert_contains "$out" 'FM_MEMORY_QUEUE_DISPATCH: result=failed task=alpha reason=exit-9 remaining=1' "the failure should be reported"
  q "$home" "$CLEAR" 1230 list
  assert_contains "$out" 'alpha  state=failed' "the failed request must stay in the queue"
  q "$home" "$CLEAR" 1320 tick --now
  q "$home" "$CLEAR" 1400 tick --now
  [ "$(wake_count "$home" 'memory-queue failed: the queued start of alpha failed')" = 1 ] \
    || fail "firstmate should be told about a failed start exactly once"
  echo 0 > "$STUB/spawn-rc"
  q "$home" "$CLEAR" 1401 dispatch
  assert_contains "$out" 'result=started task=beta' "a failed request must not hold up the one behind it"
  q "$home" "$CLEAR" 1500 retry alpha
  expect_code 0 "$rc" "retry should succeed"$'\n'"$out"
  q "$home" "$CLEAR" 1520 tick --now
  q "$home" "$CLEAR" 1521 dispatch
  assert_contains "$out" 'result=started task=alpha' "a retried request starts in its turn"
  pass "a start that fails for a non-memory reason stays queued until retried"
}

test_drop_is_deliberate_and_logged() {
  local main other
  new_world drop
  main=$(new_home main)
  other=$(new_home other)
  enqueue "$main" 1000 alpha
  enqueue "$other" 1010 beta
  q "$main" "$CLEAR" 1020 drop alpha
  expect_code 2 "$rc" "drop without a reason must be refused"
  [ "$(waiting_ids "$main" 1020 | tr '\n' ' ')" = 'alpha beta ' ] || fail "a refused drop must remove nothing"
  q "$main" "$CLEAR" 1020 drop beta --reason "not mine"
  [ "$rc" -ne 0 ] || fail "a home must not drop another home's request without naming that home"
  q "$main" "$CLEAR" 1020 drop alpha --reason "the captain cancelled it"
  expect_code 0 "$rc" "drop with a reason should succeed"$'\n'"$out"
  q "$main" "$CLEAR" 1020 drop beta --reason "that home was retired" --home "$other"
  expect_code 0 "$rc" "a named home's request can be dropped on purpose"$'\n'"$out"
  [ -z "$(waiting_ids "$main" 1030)" ] || fail "both dropped requests should be gone"
  assert_grep 'the captain cancelled it' "$QROOT/log" "the reason for a drop must be recorded"
  pass "a request leaves the queue unstarted only by an explicit drop with a recorded reason"
}

# --- homes that stop answering ------------------------------------------------

test_home_without_supervision_does_not_block_others() {
  local main other
  new_world stale
  main=$(new_home main)
  other=$(new_home other)
  enqueue "$main" 1000 alpha
  enqueue "$other" 1010 beta
  q "$other" "$CLEAR" 1100 tick --now
  q "$other" "$CLEAR" 1250 tick --now
  [ "$(wake_count "$other" 'memory-queue ready:')" = 0 ] || fail "a request must wait its turn while the home ahead is still present"
  q "$other" "$CLEAR" 1400 tick --now
  [ "$(wake_count "$other" 'memory-queue ready: memory has recovered and beta is next')" = 1 ] \
    || fail "a home that stopped supervising must not hold up other homes"
  q "$other" "$CLEAR" 1401 dispatch
  assert_contains "$out" 'result=started task=beta' "the other home's request starts"
  q "$other" "$CLEAR" 1410 list
  assert_contains "$out" 'alpha  state=waiting' "the absent home's request must stay queued, never dropped"
  q "$main" "$CLEAR" 1500 tick --now
  q "$main" "$CLEAR" 1620 tick --now
  q "$main" "$CLEAR" 1621 dispatch
  assert_contains "$out" 'result=started task=alpha' "the absent home's request starts once that home is back"
  pass "a home that stops supervising keeps its request but stops holding up other homes"
}

test_home_that_ignores_its_turn_does_not_block_others() {
  local main other
  new_world ignored
  main=$(new_home main)
  other=$(new_home other)
  enqueue "$main" 1000 alpha
  enqueue "$other" 1010 beta
  q "$main" "$CLEAR" 1100 tick --now
  q "$main" "$CLEAR" 1220 tick --now
  [ "$(wake_count "$main" 'memory-queue ready:')" = 1 ] || fail "the first home should be told its request is next"
  q "$other" "$CLEAR" 1230 tick --now
  q "$main" "$CLEAR" 1500 tick --now
  q "$other" "$CLEAR" 1510 tick --now
  q "$main" "$CLEAR" 1790 tick --now
  q "$other" "$CLEAR" 1800 tick --now
  [ "$(wake_count "$other" 'memory-queue ready:')" = 0 ] || fail "the other home must wait while the first home's turn is recent"
  q "$main" "$CLEAR" 1815 tick --now
  q "$other" "$CLEAR" 1825 tick --now
  [ "$(wake_count "$other" 'memory-queue ready: memory has recovered and beta is next')" = 1 ] \
    || fail "a turn left unused for ten minutes must stop holding up other homes"
  q "$other" "$CLEAR" 1826 dispatch
  assert_contains "$out" 'result=started task=beta' "the other home's request starts"
  q "$main" "$CLEAR" 1920 tick --now
  q "$main" "$CLEAR" 1921 dispatch
  assert_contains "$out" 'result=started task=alpha' "the first home's request is still queued and still starts"
  pass "a home that leaves its turn unused keeps its request but stops holding up other homes"
}

# --- supervision -----------------------------------------------------------------

supervision_needed() {  # <state dir> -> "<needed> <memory waiting>"
  bash -c '. "$1"; fm_supervision_status "$2"; printf "%s %s\n" "$FM_SUP_NEEDED" "$FM_SUP_MEMORY_WAITING"' \
    _ "$ROOT/bin/fm-supervision-lib.sh" "$1"
}

test_queued_work_needs_supervision() {
  local home
  new_world supervision
  home=$(new_home main)
  [ "$(supervision_needed "$home/state")" = 'false 0' ] || fail "an idle home needs no supervision"
  enqueue "$home" 1000 alpha
  enqueue "$home" 1010 beta
  [ "$(supervision_needed "$home/state")" = 'true 2' ] \
    || fail "a home with queued requests must need supervision, or nothing would ever start them"
  q "$home" "$CLEAR" 1100 tick --now
  q "$home" "$CLEAR" 1220 tick --now
  q "$home" "$CLEAR" 1221 dispatch
  rm -f "$home/state/alpha.meta"
  [ "$(supervision_needed "$home/state")" = 'true 1' ] || fail "one request is still waiting"
  q "$home" "$CLEAR" 1320 tick --now
  q "$home" "$CLEAR" 1321 dispatch
  rm -f "$home/state/beta.meta"
  [ "$(supervision_needed "$home/state")" = 'false 0' ] || fail "an emptied queue needs no supervision"
  pass "queued requests count as work that needs supervision until they have started"
}

test_watcher_surfaces_a_ready_request() {
  local home fake outfile pid i
  new_world watcher
  home=$(new_home main)
  printf 'resume-dwell-secs=0\ndispatch-spacing-secs=0\n' > "$home/config/memory-gate"
  q "$home" "$SHORT" real enqueue --task alpha --kind ship -- alpha /projects/demo --mode no-mistakes --yolo off
  fake="$WORLD/fakebin"
  mkdir -p "$fake"
  cat > "$fake/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  capture-pane) printf 'idle\n> \n' ;;
esac
SH
  chmod +x "$fake/tmux"
  outfile="$WORLD/watch.out"
  PATH="$fake:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_MEMORY_QUEUE_ROOT="$QROOT" \
    FM_MEMORY_GATE_TEST_OS=Darwin FM_MEMORY_GATE_TEST_MEMSIZE_BYTES="$RAM" \
    FM_MEMORY_GATE_TEST_UNCOMPRESSED_MB="$((TOTAL_MB - CLEAR))" FM_MEMORY_GATE_TEST_COMPRESSOR_MB="$CLEAR" \
    FM_MEMORY_GATE_TEST_SWAP_USED_MB=0 FM_MEMORY_GATE_TEST_PRESSURE=normal \
    FM_MEMORY_QUEUE_TICK_SECS=0 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$WATCH" > "$outfile" 2>&1 &
  pid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  grep -Fq 'check: memory-queue' "$outfile" || fail "the watcher did not surface the ready request: $(cat "$outfile")"
  [ "$(wake_count "$home" 'memory-queue ready: memory has recovered and alpha is next')" = 1 ] \
    || fail "the watcher's cycle should have recorded the durable ready wake"
  pass "the watcher's own poll loop surfaces a queued request that is ready to start"
}

# --- freeing memory: what is safe to stop ----------------------------------------

build_worker_matrix() {  # <home>
  local home=$1 wt
  add_worker "$home" fin
  add_worker "$home" busy
  echo busy > "$STUB/activity.busy"
  add_worker "$home" unk
  echo unknown > "$STUB/activity.unk"
  add_worker "$home" dirty
  wt=$(worktree_of "$home" dirty)
  printf 'edited\n' >> "$wt/README.md"
  add_worker "$home" untracked
  wt=$(worktree_of "$home" untracked)
  printf 'new\n' > "$wt/notes.txt"
  add_worker "$home" unpushed
  commit_in "$(worktree_of "$home" unpushed)"
  add_worker "$home" working
  printf 'state: working · source: pane · typing\n' > "$STUB/crew.working"
  add_worker "$home" nokey
  printf 'state: parked · source: pane · idle prompt\n' > "$STUB/crew.nokey"
  add_worker "$home" keyed ship no-mistakes unpushed
  commit_in "$(worktree_of "$home" keyed)"
  printf 'needs-decision [key=api-shape]: pick the response shape\n' > "$home/state/keyed.status"
  printf 'state: parked · source: status-log · needs-decision\n' > "$STUB/crew.keyed"
  add_worker "$home" keyeddirty
  printf 'edited\n' >> "$(worktree_of "$home" keyeddirty)/README.md"
  printf 'needs-decision [key=naming]: pick a name\n' > "$home/state/keyeddirty.status"
  printf 'state: parked · source: status-log · needs-decision\n' > "$STUB/crew.keyeddirty"
  add_worker "$home" answered
  printf 'needs-decision [key=naming]: pick a name\nresolved [key=naming]: use the short one\n' > "$home/state/answered.status"
  printf 'state: parked · source: pane · idle prompt\n' > "$STUB/crew.answered"
  add_worker "$home" validating
  printf 'needs-decision [key=finding-1]: a review finding\n' > "$home/state/validating.status"
  printf 'state: parked · source: run-step · awaiting response\n' > "$STUB/crew.validating"
  add_worker "$home" nobrief
  rm -f "$home/data/nobrief/brief.md"
  add_worker "$home" scoutnone scout
  add_worker "$home" scoutdone scout
  printf '# report\n' > "$home/data/scoutdone/report.md"
  add_worker "$home" localonly ship local-only unpushed
  commit_in "$(worktree_of "$home" localonly)"
  add_worker "$home" gone
  echo stopped > "$STUB/activity.gone"
  add_worker "$home" unreadable
  : > "$STUB/crew.unreadable"
  fm_write_meta "$home/state/mate.meta" "window=fmses:fm-mate" "kind=secondmate" "harness=claude"
  add_worker "$home" remote
  printf 'remote_host=buildbox\n' >> "$home/state/remote.meta"
}

test_reclaim_lists_only_workers_that_are_safe_to_stop() {
  local home id
  new_world eligible
  home=$(new_home main)
  build_worker_matrix "$home"
  q "$home" "$SHORT" real reclaim
  expect_code 0 "$rc" "listing candidates should succeed"$'\n'"$out"
  for id in fin scoutdone localonly; do
    assert_contains "$out" "safe-to-stop $id: finished" "$id is finished, preserved, and idle"
  done
  assert_contains "$out" 'safe-to-stop keyed: waiting-on-decision' \
    "a worker waiting on a recorded decision with everything committed is safe to stop"
  assert_contains "$out" 'skip busy: it may be working' "a busy worker is never a candidate"
  assert_contains "$out" 'skip unk: it may be working' "a worker whose activity cannot be read is never a candidate"
  assert_contains "$out" 'skip dirty: it has uncommitted changes' "uncommitted changes refuse"
  assert_contains "$out" 'skip untracked: it has uncommitted changes' "an untracked file refuses"
  assert_contains "$out" 'skip unpushed: its commits are not pushed' "a finished worker with unpushed commits refuses"
  assert_contains "$out" 'skip working: it is working' "a working worker refuses"
  assert_contains "$out" 'skip nokey: it is parked with no open keyed decision record' "a parked worker with no decision record refuses"
  assert_contains "$out" 'skip answered: it is parked with no open keyed decision record' "a closed decision is not a resume point"
  assert_contains "$out" 'skip keyeddirty: it has uncommitted changes' "a waiting worker with uncommitted changes refuses"
  assert_contains "$out" 'skip validating: its validation run is waiting on an answer' "a worker mid-validation refuses"
  assert_contains "$out" 'skip nobrief: its brief is missing' "a worker that could not be brought back refuses"
  assert_contains "$out" 'skip scoutnone: it has not written its report' "a scout without its report refuses"
  assert_contains "$out" 'skip gone: its agent is not running' "a worker whose agent already stopped frees nothing"
  assert_contains "$out" 'skip unreadable: its current state could not be read' "an unreadable state refuses"
  assert_not_contains "$out" ' mate' "a secondmate is never considered"
  assert_not_contains "$out" ' remote' "a worker on another machine is never considered"
  assert_contains "$out" 'FM_MEMORY_RECLAIM: mode=working-hours applied=0 stopped=0 eligible=4' "the summary line should count the candidates"
  [ -z "$(stopped_ids)" ] || fail "listing candidates must stop nothing"
  assert_no_unsafe_control
  pass "only finished-and-preserved or waiting-on-a-recorded-decision idle workers are listed as safe to stop"
}

test_autonomous_reclaim_never_stops_busy_or_unpreserved_workers() {
  local home id
  new_world refuse
  home=$(new_home main)
  build_worker_matrix "$home"
  MODE_EPOCH=$BEFORE_WORK_HOURS
  q "$home" "$SHORT" real reclaim --apply --task busy --task unk --task dirty --task untracked --task unpushed \
    --task working --task nokey --task answered --task keyeddirty --task validating --task nobrief \
    --task scoutnone --task gone --task unreadable --task mate --task remote
  expect_code 0 "$rc" "a reclaim with nothing safe should succeed without stopping anything"$'\n'"$out"
  [ -z "$(stopped_ids)" ] || fail "none of these workers may be stopped, but these were: $(stopped_ids | tr '\n' ' ')"
  assert_contains "$out" 'FM_MEMORY_RECLAIM: mode=autonomous applied=1 stopped=0 eligible=0' "nothing was eligible"
  for id in busy unk dirty untracked unpushed working nokey answered keyeddirty validating nobrief scoutnone gone unreadable; do
    assert_absent "$home/state/$id.memory-reclaim" "$id must not be marked as stopped"
  done
  assert_no_unsafe_control
  pass "autonomous reclaim refuses every busy, unreadable, unpreserved, or unresumable worker"
}

test_worker_that_resumes_work_is_left_alone() {
  local home
  new_world race
  home=$(new_home main)
  add_worker "$home" racer
  echo idle-then-busy > "$STUB/activity.racer"
  MODE_EPOCH=$BEFORE_WORK_HOURS
  q "$home" "$SHORT" real reclaim --apply
  assert_contains "$out" 'skip racer: it started working again, so it was left alone' "a worker that became busy must be left running"
  assert_contains "$out" 'stopped=0' "nothing was stopped"
  assert_absent "$home/state/racer.memory-reclaim" "a worker left running must not be marked as stopped"
  pass "a worker that starts working between the check and the stop is left alone"
}

test_stop_with_a_note_on_stderr_is_still_recorded() {
  local home
  new_world stopnote
  home=$(new_home main)
  add_worker "$home" noted
  echo idle-with-note > "$STUB/activity.noted"
  MODE_EPOCH=$AFTER_WORK_HOURS
  q "$home" "$SHORT" real reclaim --apply
  expect_code 0 "$rc" "autonomous reclaim should succeed"$'\n'"$out"
  assert_contains "$out" 'stopped noted:' "a stop that also wrote a note should count as stopped"
  assert_contains "$out" 'stopped=1' "the stop should be counted"
  assert_present "$home/state/noted.memory-reclaim" "the stopped worker should be marked for the resume"
  pass "a stop whose control call also wrote a note is still recorded as a stop"
}

test_autonomous_reclaim_stops_oldest_idle_first_and_keeps_everything() {
  local home now id wt
  new_world oldest
  home=$(new_home main)
  now=$(date +%s)
  add_worker "$home" newest
  add_worker "$home" oldest
  add_worker "$home" middle
  add_worker "$home" parked ship no-mistakes unpushed
  commit_in "$(worktree_of "$home" parked)"
  printf 'needs-decision [key=scope]: which scope\n' > "$home/state/parked.status"
  printf 'state: parked · source: status-log · needs-decision\n' > "$STUB/crew.parked"
  set_mtime $((now - 3600)) "$home/state/newest.meta" "$home/state/newest.status"
  set_mtime $((now - 10800)) "$home/state/oldest.meta" "$home/state/oldest.status"
  set_mtime $((now - 7200)) "$home/state/middle.meta" "$home/state/middle.status"
  set_mtime $((now - 9000)) "$home/state/parked.meta" "$home/state/parked.status"
  MODE_EPOCH=$AFTER_WORK_HOURS
  q "$home" "$SHORT" real reclaim --apply
  expect_code 0 "$rc" "autonomous reclaim should succeed"$'\n'"$out"
  [ "$(stopped_ids | tr '\n' ' ')" = 'oldest parked ' ] \
    || fail "the two workers idle longest should be stopped, oldest first, got: $(stopped_ids | tr '\n' ' ')"
  assert_contains "$out" 'FM_MEMORY_RECLAIM: mode=autonomous applied=1 stopped=2 eligible=4' "one run stops at most the batch size"
  assert_contains "$out" 'left-running middle' "workers beyond the batch are left running"
  for id in oldest parked; do
    assert_present "$home/state/$id.memory-reclaim" "$id should be marked as stopped to free memory"
    assert_present "$home/state/$id.meta" "$id's task record must be kept"
    assert_present "$home/data/$id/brief.md" "$id's brief must be kept"
    wt=$(worktree_of "$home" "$id")
    [ -d "$wt" ] || fail "$id's local copy must be kept"
    git -C "$wt" rev-parse --verify -q "fm/$id" >/dev/null || fail "$id's branch must be kept"
  done
  assert_grep 'decision_keys=scope' "$home/state/parked.memory-reclaim" "the open decision key should be recorded for the resume"
  assert_grep 'needs-decision [key=scope]' "$home/state/parked.status" "the decision record must be untouched"
  q "$home" "$SHORT" real list
  assert_contains "$out" 'Stopped to free memory' "the list should show what was stopped"
  assert_contains "$out" 'bin/fm-control.sh <id> relaunch' "the list should say how to bring a stopped worker back"
  assert_no_unsafe_control
  pass "autonomous reclaim stops the longest-idle safe workers and keeps every record needed to resume them"
}

test_working_hours_only_suggests() {
  local home
  new_world suggest
  home=$(new_home main)
  add_worker "$home" one
  add_worker "$home" two
  MODE_EPOCH=$WORK_HOURS_BEGIN
  q "$home" "$SHORT" real reclaim
  assert_contains "$out" 'safe-to-stop one: finished' "candidates are listed during working hours"
  q "$home" "$SHORT" real reclaim --apply
  expect_code 4 "$rc" "stopping workers during working hours needs the captain's word"
  assert_contains "$out" 'it is working hours' "the refusal should say why"
  [ -z "$(stopped_ids)" ] || fail "nothing may be stopped during working hours without the captain's word"
  q "$home" "$SHORT" real reclaim --apply --captain-approved
  expect_code 2 "$rc" "the captain's word must name the workers"
  q "$home" "$SHORT" real reclaim --captain-approved --task two
  expect_code 2 "$rc" "--captain-approved without --apply is a usage error"
  [ -z "$(stopped_ids)" ] || fail "nothing may be stopped by a refused command"
  q "$home" "$SHORT" real reclaim --apply --captain-approved --task two
  expect_code 0 "$rc" "the captain's named worker should be stopped"$'\n'"$out"
  [ "$(stopped_ids | tr '\n' ' ')" = 'two ' ] || fail "only the worker the captain named may be stopped, got: $(stopped_ids | tr '\n' ' ')"
  assert_absent "$home/state/one.memory-reclaim" "the unnamed worker must be left running"
  assert_no_unsafe_control
  pass "during working hours reclaim only suggests, and stops exactly the workers the captain names"
}

test_reclaim_follows_the_working_hours_boundary() {
  local home n=0 epoch want
  new_world boundary
  home=$(new_home main)
  for epoch in "$BEFORE_WORK_HOURS:acts" "$WORK_HOURS_BEGIN:asks" "$WORK_HOURS_LAST_SECOND:asks" "$AFTER_WORK_HOURS:acts"; do
    want=${epoch#*:}
    MODE_EPOCH=${epoch%%:*}
    n=$((n + 1))
    add_worker "$home" "w$n"
    : > "$STUB/control.log"
    q "$home" "$SHORT" real reclaim --apply --task "w$n"
    if [ "$want" = acts ]; then
      expect_code 0 "$rc" "outside working hours ($MODE_EPOCH) reclaim acts on its own"$'\n'"$out"
      [ "$(stopped_ids)" = "w$n" ] || fail "outside working hours ($MODE_EPOCH) the idle worker should be stopped"
    else
      expect_code 4 "$rc" "inside working hours ($MODE_EPOCH) reclaim must ask first"
      [ -z "$(stopped_ids)" ] || fail "inside working hours ($MODE_EPOCH) nothing may be stopped"
    fi
  done
  printf 'mode=working-hours\n' > "$home/config/autonomous-mode"
  MODE_EPOCH=$AFTER_WORK_HOURS
  add_worker "$home" pinned
  q "$home" "$SHORT" real reclaim --apply --task pinned
  expect_code 4 "$rc" "a pinned working-hours mode must ask first at any hour"
  pass "reclaim acts on its own exactly outside the working-hours window: 08:30:00 and 16:59:59 ask, 08:29:59 and 17:00:00 act"
}

test_tick_asks_for_reclaim_according_to_the_mode() {
  local home
  new_world tickmode
  home=$(new_home main)
  add_worker "$home" idle
  enqueue "$home" 1000 alpha
  q "$home" "$SHORT" 1010 ack-notice
  MODE_EPOCH=$WORK_HOURS_BEGIN
  q "$home" "$SHORT" 1299 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim')" = 0 ] || fail "no reclaim before work has waited the configured time"
  q "$home" "$SHORT" 1300 tick --now
  q "$home" "$SHORT" 1700 tick --now
  q "$home" "$SHORT" 2500 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim-suggest:')" = 1 ] \
    || fail "during working hours firstmate is asked once per episode to suggest workers to the captain"
  [ "$(wake_count "$home" 'memory-queue reclaim:')" = 0 ] || fail "during working hours nothing may be stopped automatically"
  MODE_EPOCH=$AFTER_WORK_HOURS
  q "$home" "$SHORT" 2600 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim:')" = 1 ] || fail "once autonomous mode begins, reclaim is requested"
  q "$home" "$SHORT" 2800 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim:')" = 1 ] || fail "reclaim requests are spaced out"
  q "$home" "$SHORT" 2900 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim:')" = 2 ] || fail "reclaim is requested again while work still waits"
  q "$home" "$CLEAR" 3300 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim:')" = 2 ] || fail "no reclaim once memory has recovered"
  pass "the watcher asks for a suggestion during working hours and for automatic reclaim in autonomous mode"
}

test_tick_never_asks_for_reclaim_when_it_cannot_help() {
  local home
  new_world noreclaim
  home=$(new_home main)
  MODE_EPOCH=$AFTER_WORK_HOURS
  enqueue "$home" 1000 alpha
  q "$home" "$SHORT" 1400 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim')" = 0 ] || fail "a home with no workers has nothing to stop"
  add_worker "$home" idle
  printf 'reclaim=off\n' > "$home/config/memory-gate"
  q "$home" "$SHORT" 1500 tick --now
  q "$home" "$SHORT" 2500 tick --now
  [ "$(wake_count "$home" 'memory-queue reclaim')" = 0 ] || fail "reclaim=off must silence every reclaim request"
  pass "no reclaim is requested with nothing to stop or with reclaim turned off"
}

test_refused_request_is_recorded_with_its_exact_arguments
test_requeueing_the_same_request_keeps_its_place
test_queue_survives_a_firstmate_restart
test_start_killed_midway_is_not_lost
test_concurrent_homes_lose_nothing_and_start_nothing_twice
test_priority_then_arrival_order_across_homes
test_new_request_waits_behind_queued_ones
test_work_starts_only_after_memory_stays_recovered
test_memory_short_again_at_start_keeps_the_request
test_tick_runs_on_its_own_cadence
test_tick_keeps_one_memory_sample_for_the_whole_machine
test_squeeze_caught_by_the_samples_holds_queued_work
test_empty_queue_costs_nothing_and_says_nothing
test_unusable_queue_never_blocks_a_start
test_queue_off_stops_new_entries_only
test_request_started_by_hand_leaves_the_queue
test_one_waiting_message_per_episode
test_acknowledged_message_is_not_raised_again
test_secondmate_defers_captain_messages_to_a_running_main_home
test_stuck_alert_fires_once_per_stuck_episode
test_stuck_alert_respects_the_configured_period
test_failed_start_is_kept_until_retried_or_dropped
test_failed_request_does_not_keep_an_episode_open
test_drop_is_deliberate_and_logged
test_home_without_supervision_does_not_block_others
test_home_that_ignores_its_turn_does_not_block_others
test_queued_work_needs_supervision
test_watcher_surfaces_a_ready_request
test_reclaim_lists_only_workers_that_are_safe_to_stop
test_autonomous_reclaim_never_stops_busy_or_unpreserved_workers
test_worker_that_resumes_work_is_left_alone
test_stop_with_a_note_on_stderr_is_still_recorded
test_autonomous_reclaim_stops_oldest_idle_first_and_keeps_everything
test_working_hours_only_suggests
test_reclaim_follows_the_working_hours_boundary
test_tick_asks_for_reclaim_according_to_the_mode
test_tick_never_asks_for_reclaim_when_it_cannot_help
