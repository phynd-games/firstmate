#!/usr/bin/env bash
# Security and regression tests for canonical PR parsing, static merge polls,
# private atomic artifacts, authenticated custom checks, and teardown cleanup.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-pr-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-check-lib.sh"

PR_CHECK="$ROOT/bin/fm-pr-check.sh"
SELF_REVIEW_CHECK="$ROOT/bin/fm-pr-self-review-check.sh"
PR_CREATE="$ROOT/bin/fm-pr-create.sh"
PR_MERGE="$ROOT/bin/fm-pr-merge.sh"
POLL="$ROOT/bin/fm-pr-poll.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
REGISTER="$ROOT/bin/fm-check-register.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-check-security)
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
REAL_CP=$(command -v cp)
REAL_MV=$(command -v mv)
REAL_STAT=$(command -v stat)
REAL_CHMOD=$(command -v chmod)
# The merge path reads a merge request's JSON with the real jq, and BASE_PATH is
# deliberately restricted, so a case that needs jq exposes this one rather than
# depending on the host keeping jq in one of those four directories.
REAL_JQ=$(command -v jq) || fail "these tests read glab's JSON with the real jq, which was not found"

ack_watcher_cycle() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-wake-drain.err"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-drain.sh" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

file_mode() {
  if [ "$(uname)" = Darwin ]; then
    stat -f %Lp "$1"
  else
    stat -c %a "$1"
  fi
}

process_is_live_non_zombie() {
  local pid=$1 stat
  kill -0 "$pid" 2>/dev/null || return 1
  stat=$(ps -p "$pid" -o stat= 2>/dev/null || true)
  case "$stat" in
    Z*) return 1 ;;
  esac
  return 0
}

LINK_KIND=
LINK_TARGET=
LINK_CONTENT=
LINK_MODE=
make_private_symlink() {
  local base=$1 destination=$2 kind=$3
  LINK_KIND=$kind
  LINK_TARGET="$base/target-$kind"
  LINK_CONTENT=
  LINK_MODE=
  case "$kind" in
    regular)
      LINK_CONTENT='external sentinel'
      printf '%s\n' "$LINK_CONTENT" > "$LINK_TARGET"
      chmod 0644 "$LINK_TARGET"
      LINK_MODE=644
      ;;
    dangling)
      rm -f "$LINK_TARGET"
      ;;
    directory)
      mkdir "$LINK_TARGET"
      printf 'outside\n' > "$LINK_TARGET/keep"
      chmod 0755 "$LINK_TARGET"
      LINK_MODE=755
      ;;
    *) fail "unknown symlink fixture kind" ;;
  esac
  ln -s "$LINK_TARGET" "$destination"
}

assert_private_symlink_unchanged() {
  local link=$1
  [ -L "$link" ] || fail "private destination symlink was replaced"
  case "$LINK_KIND" in
    regular)
      [ "$(cat "$LINK_TARGET")" = "$LINK_CONTENT" ] || fail "external regular target content changed"
      [ "$(file_mode "$LINK_TARGET")" = "$LINK_MODE" ] || fail "external regular target mode changed"
      ;;
    dangling)
      [ ! -e "$LINK_TARGET" ] || fail "dangling target was created"
      ;;
    directory)
      [ -f "$LINK_TARGET/keep" ] || fail "external directory target contents changed"
      [ "$(file_mode "$LINK_TARGET")" = "$LINK_MODE" ] || fail "external directory target mode changed"
      ;;
  esac
}

state_snapshot() {
  local state=$1 file
  (
    cd "$state" || exit 1
    find . \( -type f -o -type l \) -print | LC_ALL=C sort | while IFS= read -r file; do
      if [ -L "$file" ]; then
        printf 'link %s %s\n' "$file" "$(readlink "$file")"
      else
        printf 'file %s %s ' "$file" "$(file_mode "$file")"
        shasum -a 256 "$file" | awk '{print $1}'
      fi
    done
  )
}

make_case() {
  local name=$1 dir fakebin fake_root substrate_head
  dir="$TMP_ROOT/$name"
  fakebin="$dir/fakebin"
  fake_root="$dir/root"
  mkdir -p "$dir/home/state" "$dir/home/data/task-a" "$dir/home/config" "$dir/wt" "$dir/substrate" "$fakebin" "$fake_root/bin"
  git init -q "$dir/wt"
  git -C "$dir/wt" config user.name fmtest
  git -C "$dir/wt" config user.email fmtest@example.invalid
  printf 'fixture\n' > "$dir/wt/fixture.txt"
  mkdir -p "$dir/wt/bin" "$dir/wt/tests" "$dir/wt/.agents/skills/firstmate-pr-self-review"
  for fixture_file in \
    bin/fm-pr-check.sh bin/fm-pr-lib.sh bin/fm-pr-self-review-check.sh \
    bin/fm-operational-input.sh bin/fm-pr-create.sh bin/fm-merge-local.sh \
    bin/fm-brief.sh tests/fm-pr-check-security.test.sh tests/fm-pr-merge.test.sh \
    .agents/skills/firstmate-pr-self-review/SKILL.md; do
    printf 'fixture\n' > "$dir/wt/$fixture_file"
  done
  printf 'fixture\nbase surface\n' > "$dir/wt/bin/fm-pr-check.sh"
  git -C "$dir/wt" remote add origin https://github.com/o/r.git
  git -C "$dir/wt" add fixture.txt bin tests .agents
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm fixture
  git -C "$dir/wt" branch -M main
  git -C "$dir/wt" checkout -qb fm/task-a
  for fixture_file in \
    bin/fm-pr-check.sh bin/fm-pr-lib.sh bin/fm-pr-self-review-check.sh \
    bin/fm-operational-input.sh bin/fm-pr-create.sh \
    tests/fm-pr-check-security.test.sh \
    .agents/skills/firstmate-pr-self-review/SKILL.md; do
    printf 'fixture\nreviewed surface\n' > "$dir/wt/$fixture_file"
  done
  git -C "$dir/wt" add bin tests .agents
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm change
  git -C "$dir/substrate" init -q
  git -C "$dir/substrate" config user.name fmtest
  git -C "$dir/substrate" config user.email fmtest@example.invalid
  printf 'substrate fixture\n' > "$dir/substrate/fixture.txt"
  git -C "$dir/substrate" add fixture.txt
  git -C "$dir/substrate" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm fixture
  substrate_head=$(git -C "$dir/substrate" rev-parse HEAD)
  printf '%s\n' "- Firstmate substrate root: \`$dir/substrate\`" \
    "- Firstmate substrate launch SHA: \`$substrate_head\`" > "$dir/home/data/task-a/brief.md"
  cat > "$fake_root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
printf 'guard\n' >> "$FM_TEST_GUARD_LOG"
SH
  chmod +x "$fake_root/bin/fm-guard.sh"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
case "${1:-} ${2:-}" in
  "api graphql")
    printf '%s\n' \
      'state=MERGED' \
      'merged=true' \
      'queued=false' \
      'base=main'
    exit 0
    ;;
esac
case " $* " in
  *" headRefOid "*) printf '%s\n' "${FM_TEST_GH_HEAD:-0123456789abcdef0123456789abcdef01234567}" ;;
  *" baseRefName "*) printf '%s\n' "${FM_TEST_GH_BASE:-main}" ;;
  *" state "*)
    [ "${FM_TEST_GH_FAIL:-0}" = 0 ] || exit 1
    [ "${FM_TEST_GH_SLEEP:-0}" = 0 ] || sleep "$FM_TEST_GH_SLEEP"
    printf '%s\n' "${FM_TEST_GH_STATE:-OPEN}"
    ;;
esac
SH
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view")
    [ "$#" -eq 5 ] && [ "${4:-}" = --repo ] || exit 2
    printf 'pull_request:\n  number: %s\n  state: %s\n' "$3" "${FM_TEST_GH_MERGE_STATE:-merged}"
    ;;
esac
exit "${FM_TEST_GH_AXI_RC:-0}"
SH
  # Plain glab, reproducing the real CLI's contract: its field output on stdout
  # and exit 0 on success, and a non-zero exit with no stdout on any failure.
  cat > "$fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GLAB_LOG"
[ "${FM_TEST_GLAB_FAIL:-0}" = 0 ] || exit 1
[ "${FM_TEST_GLAB_SLEEP:-0}" = 0 ] || sleep "$FM_TEST_GLAB_SLEEP"
  case " $* " in
  *" -F json "*)
    glab_call_count=0
    if [ -n "${FM_TEST_GLAB_CALL_COUNT:-}" ] && [ -f "$FM_TEST_GLAB_CALL_COUNT" ]; then
      glab_call_count=$(cat "$FM_TEST_GLAB_CALL_COUNT")
    fi
    glab_call_count=$((glab_call_count + 1))
    if [ -n "${FM_TEST_GLAB_CALL_COUNT:-}" ]; then
      printf '%s\n' "$glab_call_count" > "$FM_TEST_GLAB_CALL_COUNT"
    fi
    if [ "${FM_TEST_GLAB_MERGE_UNREADABLE:-0}" = 1 ] && [ "$glab_call_count" -ge 2 ]; then
      printf '{\n'
      exit 0
    fi
    printf '{"diff_refs":{"head_sha":"%s"},"target_branch":"%s"}\n' \
      "${FM_TEST_GLAB_HEAD:-0123456789abcdef0123456789abcdef01234567}" "${FM_TEST_GLAB_BASE:-main}"
    exit 0
    ;;
esac
printf 'title:\tfixture merge request\nstate:\t%s\nauthor:\tsomeone\n' "${FM_TEST_GLAB_STATE:-opened}"
SH
  chmod +x "$fakebin/gh" "$fakebin/gh-axi" "$fakebin/glab"
  : > "$dir/gh.log"
  : > "$dir/gh-axi.log"
  : > "$dir/glab.log"
  : > "$dir/guard.log"
  printf '%s\n' "$dir"
}

write_task_meta() {
  local dir=$1 id=${2:-task-a} substrate_head target_head base_head
  substrate_head=$(git -C "$dir/substrate" rev-parse HEAD)
  target_head=$(git -C "$dir/wt" rev-parse HEAD)
  base_head=$(git -C "$dir/wt" rev-parse main)
  mkdir -p "$dir/home/data/$id"
  printf '%s\n' "- Firstmate substrate root: \`$dir/substrate\`" \
    "- Firstmate substrate launch SHA: \`$substrate_head\`" > "$dir/home/data/$id/brief.md"
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=firstmate:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$dir/wt" \
    "project=$dir/project" \
    'review_base_ref=main' \
    "review_base_sha=$base_head" \
    "kind=ship" \
    "mode=no-mistakes"
  write_self_review_report "$dir/home" "$id"
}

self_review_line_digest() {
  local case_dir=$1 file=$2
  if [ -f "$case_dir/wt/$file" ]; then
    sed -n '2p' "$case_dir/wt/$file" | fm_pr_sha256_stream
  else
    git -C "$case_dir/wt" show "main:$file" | sed -n '2p' | fm_pr_sha256_stream
  fi
}

self_review_line_hex() {
  local case_dir=$1 file=$2
  if [ -f "$case_dir/wt/$file" ]; then
    awk 'NR == 2 { printf "%s", $0 }' "$case_dir/wt/$file" | od -An -tx1 | tr -d ' \n'
  else
    git -C "$case_dir/wt" show "main:$file" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n'
  fi
}

surface_binding_digest() {
  local surface=$1 reference=$2 digest=$3 change_digest=$4 line_hex=$5 behavior=$6 action=$7
  printf '%s\n' "$surface|$reference|$digest|$change_digest|$line_hex|$behavior|$action" | fm_pr_sha256_stream
}

surface_change_digest_for_file() {
  local case_dir=$1 file=$2 base_head target_head merge_base_sha
  base_head=$(git -C "$case_dir/wt" rev-parse main)
  target_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  merge_base_sha=$(git -C "$case_dir/wt" merge-base "$base_head" "$target_head")
  git -C "$case_dir/wt" diff --no-color --unified=0 "$merge_base_sha" "$target_head" -- "$file" | fm_pr_sha256_stream
}

surface_change_digest() {
  local case_dir=$1 file=$2 base_head target_head merge_base_sha
  base_head=$(git -C "$case_dir/wt" rev-parse main)
  target_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  merge_base_sha=$(git -C "$case_dir/wt" merge-base "$base_head" "$target_head")
  git -C "$case_dir/wt" diff --no-color --unified=0 "$merge_base_sha" "$target_head" -- "$file" | fm_pr_sha256_stream
}

surface_transition_binding_digest() {
  local surface=$1 evidence_ref=$2 evidence_digest=$3 change_digest=$4 evidence_hex=$5
  local consequence_ref=$6 consequence_side=$7 consequence_digest=$8 consequence_hex=$9
  local fix_ref=${10} fix_side=${11} fix_digest=${12} fix_hex=${13} behavior_digest=${14}
  printf '%s\n' "$surface|$evidence_ref|$evidence_digest|$change_digest|$evidence_hex|$consequence_ref|$consequence_side|$consequence_digest|$consequence_hex|$fix_ref|$fix_side|$fix_digest|$fix_hex|$behavior_digest" | fm_pr_sha256_stream
}

surface_behavior_digest() {
  local surface=$1 evidence_ref=$2 consequence_ref=$3 consequence_side=$4 consequence_digest=$5 consequence_hex=$6
  local fix_ref=$7 fix_side=$8 fix_digest=$9 fix_hex=${10} change_digest=${11} behavior=${12} action=${13}
  local before_hex=none after_hex=none
  [ "$consequence_side" = old ] && before_hex=$consequence_hex
  [ "$fix_side" = new ] && after_hex=$fix_hex
  printf '%s\n' "$surface|$evidence_ref|$consequence_ref|$consequence_side|$consequence_digest|$consequence_hex|$before_hex|$after_hex|$fix_ref|$fix_side|$fix_digest|$fix_hex|$before_hex|$after_hex|$change_digest|$before_hex|$after_hex|$behavior|$action|observed:$evidence_ref:$fix_digest:$fix_hex|transition:$before_hex->$after_hex|applied:$fix_ref:$fix_digest:$fix_hex" | fm_pr_sha256_stream
}

surface_review_record() {
  local label=$1 surface=$2 file=$3 new_digest=$4 new_hex=$5 old_digest=$6 old_hex=$7 change_digest=$8 binding
  local behavior behavior_digest action
  case "$surface" in
    authority) behavior=non-authorizing; action=retain-owner ;;
    security) behavior=provenance-bound; action=retain-boundary ;;
    path) behavior='path-safe'; action=retain-validation ;;
    failure) behavior=fail-closed; action=retain-refusal ;;
    tests) behavior=behavioral; action=retain-regression ;;
    documentation) behavior=contract-aligned; action=retain-contract ;;
    delivery) behavior=no-mistakes-owned; action=retain-no-mistakes ;;
  esac
  [ -n "$old_hex" ] || {
    surface_review_single_record "$label" "$surface" "$file" "$new_digest" "$new_hex" "$change_digest"
    return
  }
  behavior_digest=$(surface_behavior_digest "$surface" "$file:2" "$file:2" old "$old_digest" "$old_hex" "$file:2" new "$new_digest" "$new_hex" "$change_digest" "$behavior" "$action") || return 1
  binding=$(surface_transition_binding_digest "$surface" "$file:2" "$new_digest" "$change_digest" "$new_hex" "$file:2" old "$old_digest" "$old_hex" "$file:2" new "$new_digest" "$new_hex" "$behavior_digest") || return 1
  printf '%s: reviewed; surface=%s; files=%s; evidence=%s:2 sha256=%s change-sha256=%s line-hex=%s before-hex=%s after-hex=%s hunk=%s:2 claim=observed:%s:2:%s:%s behavior=%s behavior-sha256=%s; consequence=anchor=%s:2 side=old sha256=%s change-sha256=%s line-hex=%s before-hex=%s after-hex=%s hunk=%s:2 claim=transition:%s->%s behavior=%s behavior-sha256=%s binding=%s; fix=anchor=%s:2 side=new sha256=%s change-sha256=%s line-hex=%s before-hex=%s after-hex=%s hunk=%s:2 claim=applied:%s:2:%s:%s behavior=%s action=%s behavior-sha256=%s binding=%s\n' \
    "$label" "$surface" "$file" "$file" "$new_digest" "$change_digest" "$new_hex" "$old_hex" "$new_hex" "$file" "$file" "$new_digest" "$new_hex" "$behavior" "$behavior_digest" "$file" "$old_digest" "$change_digest" "$old_hex" "$old_hex" "$new_hex" "$file" "$old_hex" "$new_hex" "$behavior" "$behavior_digest" "$binding" "$file" "$new_digest" "$change_digest" "$new_hex" "$old_hex" "$new_hex" "$file" "$file" "$new_digest" "$new_hex" "$behavior" "$action" "$behavior_digest" "$binding"
}

surface_review_single_record() {
  local label=$1 surface=$2 file=$3 digest=$4 line_hex=$5 change_digest=$6 binding behavior action behavior_digest
  case "$surface" in
    authority) behavior=non-authorizing; action=retain-owner ;;
    security) behavior=provenance-bound; action=retain-boundary ;;
    path) behavior='path-safe'; action=retain-validation ;;
    failure) behavior=fail-closed; action=retain-refusal ;;
    tests) behavior=behavioral; action=retain-regression ;;
    documentation) behavior=contract-aligned; action=retain-contract ;;
    delivery) behavior=no-mistakes-owned; action=retain-no-mistakes ;;
  esac
  behavior_digest=$(surface_behavior_digest "$surface" "$file:2" "$file:2" new "$digest" "$line_hex" "$file:2" new "$digest" "$line_hex" "$change_digest" "$behavior" "$action") || return 1
  binding=$(surface_transition_binding_digest "$surface" "$file:2" "$digest" "$change_digest" "$line_hex" "$file:2" new "$digest" "$line_hex" "$file:2" new "$digest" "$line_hex" "$behavior_digest") || return 1
  printf '%s: reviewed; surface=%s; files=%s; evidence=%s:2 sha256=%s change-sha256=%s line-hex=%s before-hex=none after-hex=%s hunk=%s:2 claim=observed:%s:2:%s:%s behavior=%s behavior-sha256=%s; consequence=anchor=%s:2 side=new sha256=%s change-sha256=%s line-hex=%s before-hex=none after-hex=%s hunk=%s:2 claim=transition:none->%s behavior=%s behavior-sha256=%s binding=%s; fix=anchor=%s:2 side=new sha256=%s change-sha256=%s line-hex=%s before-hex=none after-hex=%s hunk=%s:2 claim=applied:%s:2:%s:%s behavior=%s action=%s behavior-sha256=%s binding=%s\n' \
    "$label" "$surface" "$file" "$file" "$digest" "$change_digest" "$line_hex" "$line_hex" "$file" "$file" "$digest" "$line_hex" "$behavior" "$behavior_digest" "$file" "$digest" "$change_digest" "$line_hex" "$line_hex" "$file" "$line_hex" "$behavior" "$behavior_digest" "$binding" "$file" "$digest" "$change_digest" "$line_hex" "$line_hex" "$file" "$file" "$digest" "$line_hex" "$behavior" "$action" "$behavior_digest" "$binding"
}

surface_unaffected_record_for_file() {
  local label=$1 surface=$2 file=$3 changed_digest=$4 binding behavior action
  case "$surface" in
    authority) behavior=non-authorizing; action=retain-owner ;;
    security) behavior=provenance-bound; action=retain-boundary ;;
    path) behavior='path-safe'; action=retain-validation ;;
    failure) behavior=fail-closed; action=retain-refusal ;;
    tests) behavior=behavioral; action=retain-regression ;;
    documentation) behavior=contract-aligned; action=retain-contract ;;
    delivery) behavior=no-mistakes-owned; action=retain-no-mistakes ;;
  esac
  binding=$(printf '%s\n' "$surface|unaffected|$file|$changed_digest|$behavior|$action" | fm_pr_sha256_stream) || return 1
  printf '%s: reviewed; surface=%s; scope=unaffected; files=%s; rationale=no applicable changed %s surface; binding=%s\n' \
    "$label" "$surface" "$file" "$surface" "$binding"
}

surface_review_single_record_at_line() {
  local label=$1 surface=$2 file=$3 line=$4 digest=$5 line_hex=$6 change_digest=$7 side=${8:-new} binding reference behavior action behavior_digest
  case "$surface" in
    authority) behavior=non-authorizing; action=retain-owner ;;
    security) behavior=provenance-bound; action=retain-boundary ;;
    path) behavior='path-safe'; action=retain-validation ;;
    failure) behavior=fail-closed; action=retain-refusal ;;
    tests) behavior=behavioral; action=retain-regression ;;
    documentation) behavior=contract-aligned; action=retain-contract ;;
    delivery) behavior=no-mistakes-owned; action=retain-no-mistakes ;;
  esac
  reference="$file:$line"
  behavior_digest=$(surface_behavior_digest "$surface" "$reference" "$reference" "$side" "$digest" "$line_hex" "$reference" "$side" "$digest" "$line_hex" "$change_digest" "$behavior" "$action") || return 1
  binding=$(surface_transition_binding_digest "$surface" "$reference" "$digest" "$change_digest" "$line_hex" "$reference" "$side" "$digest" "$line_hex" "$reference" "$side" "$digest" "$line_hex" "$behavior_digest") || return 1
  if [ "$side" = old ]; then
    before_hex=$line_hex
    after_hex=none
  else
    before_hex=none
    after_hex=$line_hex
  fi
  printf '%s: reviewed; surface=%s; files=%s; evidence=%s sha256=%s change-sha256=%s line-hex=%s before-hex=%s after-hex=%s hunk=%s claim=observed:%s:%s:%s behavior=%s behavior-sha256=%s; consequence=anchor=%s side=%s sha256=%s change-sha256=%s line-hex=%s before-hex=%s after-hex=%s hunk=%s claim=transition:%s->%s behavior=%s behavior-sha256=%s binding=%s; fix=anchor=%s side=%s sha256=%s change-sha256=%s line-hex=%s before-hex=%s after-hex=%s hunk=%s claim=applied:%s:%s:%s behavior=%s action=%s behavior-sha256=%s binding=%s\n' \
    "$label" "$surface" "$file" "$reference" "$digest" "$change_digest" "$line_hex" "$before_hex" "$after_hex" "$reference" "$reference" "$digest" "$line_hex" "$behavior" "$behavior_digest" "$reference" "$side" "$digest" "$change_digest" "$line_hex" "$before_hex" "$after_hex" "$reference" "$before_hex" "$after_hex" "$behavior" "$behavior_digest" "$binding" "$reference" "$side" "$digest" "$change_digest" "$line_hex" "$before_hex" "$after_hex" "$reference" "$reference" "$digest" "$line_hex" "$behavior" "$action" "$behavior_digest" "$binding"
}

write_self_review_report() {  # <home> <id> [<worktree>] [<base>]
  local home=$1 id=$2 worktree=${3-} report case_dir target_repository target_head base_head merge_base_sha substrate_root substrate_head empty_digest changed_digest
  local authority_digest security_digest path_digest failure_digest tests_digest documentation_digest delivery_digest
  local authority_old_digest security_old_digest path_old_digest failure_old_digest tests_old_digest documentation_old_digest delivery_old_digest
  local authority_line_hex security_line_hex path_line_hex failure_line_hex tests_line_hex documentation_line_hex delivery_line_hex
  local authority_old_line_hex security_old_line_hex path_old_line_hex failure_old_line_hex tests_old_line_hex documentation_old_line_hex delivery_old_line_hex
  local authority_change_digest security_change_digest path_change_digest failure_change_digest tests_change_digest documentation_change_digest delivery_change_digest
  report="$home/data/$id/pr-self-review.md"
  case_dir=$(cd "$home/.." && pwd)
  [ -n "$worktree" ] || worktree="$case_dir/wt"
  target_repository=$(cd "$worktree" && pwd -P)
  target_head=$(git -C "$worktree" rev-parse HEAD)
  base_head=$(git -C "$worktree" rev-parse "${4:-main}")
  merge_base_sha=$(git -C "$worktree" merge-base "$base_head" "$target_head")
  changed_digest=$(git -C "$worktree" diff --name-status "$merge_base_sha" "$target_head" | fm_pr_sha256_stream)
  authority_digest=$(self_review_line_digest "$case_dir" bin/fm-pr-check.sh)
  security_digest=$(self_review_line_digest "$case_dir" bin/fm-pr-lib.sh)
  path_digest=$(self_review_line_digest "$case_dir" bin/fm-pr-self-review-check.sh)
  failure_digest=$(self_review_line_digest "$case_dir" bin/fm-operational-input.sh)
  tests_digest=$(self_review_line_digest "$case_dir" tests/fm-pr-check-security.test.sh)
  documentation_digest=$(self_review_line_digest "$case_dir" .agents/skills/firstmate-pr-self-review/SKILL.md)
  delivery_digest=$(self_review_line_digest "$case_dir" bin/fm-pr-create.sh)
  authority_line_hex=$(self_review_line_hex "$case_dir" bin/fm-pr-check.sh)
  security_line_hex=$(self_review_line_hex "$case_dir" bin/fm-pr-lib.sh)
  path_line_hex=$(self_review_line_hex "$case_dir" bin/fm-pr-self-review-check.sh)
  failure_line_hex=$(self_review_line_hex "$case_dir" bin/fm-operational-input.sh)
  tests_line_hex=$(self_review_line_hex "$case_dir" tests/fm-pr-check-security.test.sh)
  documentation_line_hex=$(self_review_line_hex "$case_dir" .agents/skills/firstmate-pr-self-review/SKILL.md)
  delivery_line_hex=$(self_review_line_hex "$case_dir" bin/fm-pr-create.sh)
  authority_old_digest=$(git -C "$case_dir/wt" show "main:bin/fm-pr-check.sh" | sed -n '2p' | fm_pr_sha256_stream)
  security_old_digest=$(git -C "$case_dir/wt" show "main:bin/fm-pr-lib.sh" | sed -n '2p' | fm_pr_sha256_stream)
  path_old_digest=$(git -C "$case_dir/wt" show "main:bin/fm-pr-self-review-check.sh" | sed -n '2p' | fm_pr_sha256_stream)
  failure_old_digest=$(git -C "$case_dir/wt" show "main:bin/fm-operational-input.sh" | sed -n '2p' | fm_pr_sha256_stream)
  tests_old_digest=$(git -C "$case_dir/wt" show "main:tests/fm-pr-check-security.test.sh" | sed -n '2p' | fm_pr_sha256_stream)
  documentation_old_digest=$(git -C "$case_dir/wt" show "main:.agents/skills/firstmate-pr-self-review/SKILL.md" | sed -n '2p' | fm_pr_sha256_stream)
  delivery_old_digest=$(git -C "$case_dir/wt" show "main:bin/fm-pr-create.sh" | sed -n '2p' | fm_pr_sha256_stream)
  authority_old_line_hex=$(git -C "$case_dir/wt" show "main:bin/fm-pr-check.sh" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  security_old_line_hex=$(git -C "$case_dir/wt" show "main:bin/fm-pr-lib.sh" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  path_old_line_hex=$(git -C "$case_dir/wt" show "main:bin/fm-pr-self-review-check.sh" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  failure_old_line_hex=$(git -C "$case_dir/wt" show "main:bin/fm-operational-input.sh" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  tests_old_line_hex=$(git -C "$case_dir/wt" show "main:tests/fm-pr-check-security.test.sh" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  documentation_old_line_hex=$(git -C "$case_dir/wt" show "main:.agents/skills/firstmate-pr-self-review/SKILL.md" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  delivery_old_line_hex=$(git -C "$case_dir/wt" show "main:bin/fm-pr-create.sh" | awk 'NR == 2 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  authority_change_digest=$(surface_change_digest "$case_dir" bin/fm-pr-check.sh)
  security_change_digest=$(surface_change_digest "$case_dir" bin/fm-pr-lib.sh)
  path_change_digest=$(surface_change_digest "$case_dir" bin/fm-pr-self-review-check.sh)
  failure_change_digest=$(surface_change_digest "$case_dir" bin/fm-operational-input.sh)
  tests_change_digest=$(surface_change_digest "$case_dir" tests/fm-pr-check-security.test.sh)
  documentation_change_digest=$(surface_change_digest "$case_dir" .agents/skills/firstmate-pr-self-review/SKILL.md)
  delivery_change_digest=$(surface_change_digest "$case_dir" bin/fm-pr-create.sh)
  substrate_root=${FM_TEST_REPORT_SUBSTRATE_ROOT:-$case_dir/substrate}
  substrate_head=$(git -C "$substrate_root" rev-parse HEAD)
  empty_digest=$(printf '' | fm_pr_sha256_stream)
  mkdir -p "$home/data/$id"
  printf '%s\n' "- Firstmate substrate root: \`$substrate_root\`" \
    "- Firstmate substrate launch SHA: \`$substrate_head\`" > "$home/data/$id/brief.md"
  printf '%s\n' \
    'Self-review report: firstmate-pr-self-review.v1' \
    "Task id: $id" \
    '# Findings' \
    'Review status: complete' \
    'Finding count: 0' \
    'Finding summary: none' \
    'None.' \
    '# Target-project diff evidence' \
    "Target repository: $target_repository" \
    'Base ref: main' \
    "Base SHA: $base_head" \
    "Head SHA: $target_head" \
    "Merge-base SHA: $merge_base_sha" \
    "Changed files: $changed_digest" \
    'Tree status: clean' \
    '# Firstmate substrate diff evidence' \
    "Substrate base SHA: $substrate_head" \
    "Substrate head SHA: $substrate_head" \
    "Substrate changed files: $empty_digest" \
    'Substrate diff: no substrate diff' \
    '# Surface review' \
    "$(surface_review_record Authority authority bin/fm-pr-check.sh "$authority_digest" "$authority_line_hex" "$authority_old_digest" "$authority_old_line_hex" "$authority_change_digest")" \
    "$(surface_review_record Security security bin/fm-pr-lib.sh "$security_digest" "$security_line_hex" "$security_old_digest" "$security_old_line_hex" "$security_change_digest")" \
    "$(surface_review_record Path path bin/fm-pr-self-review-check.sh "$path_digest" "$path_line_hex" "$path_old_digest" "$path_old_line_hex" "$path_change_digest")" \
    "$(surface_review_record Failure failure bin/fm-operational-input.sh "$failure_digest" "$failure_line_hex" "$failure_old_digest" "$failure_old_line_hex" "$failure_change_digest")" \
    "$(surface_review_record Tests tests tests/fm-pr-check-security.test.sh "$tests_digest" "$tests_line_hex" "$tests_old_digest" "$tests_old_line_hex" "$tests_change_digest")" \
    "$(surface_review_record Documentation documentation .agents/skills/firstmate-pr-self-review/SKILL.md "$documentation_digest" "$documentation_line_hex" "$documentation_old_digest" "$documentation_old_line_hex" "$documentation_change_digest")" \
    "$(surface_review_record Delivery delivery bin/fm-pr-create.sh "$delivery_digest" "$delivery_line_hex" "$delivery_old_digest" "$delivery_old_line_hex" "$delivery_change_digest")" \
    '# Verification' \
    'Command: focused PR-ready boundary test' \
    'Result: passed' \
    '# Residual risks' \
    'None.' > "$report"
  chmod 0600 "$report"
}

write_poll_meta() {
  local state=$1 id=$2 url=$3
  fm_write_meta "$state/$id.meta" \
    "window=fm-$id" \
    "pr=$url"
}

capture_all_refs() {  # <repo>
  git -C "$1" for-each-ref --format='%(refname) %(objectname)'
}


run_check_entry() {
  local dir=$1 forge_head
  shift
  forge_head=${FM_TEST_GH_HEAD-}
  [ -n "$forge_head" ] || forge_head=$(git -C "$dir/wt" rev-parse HEAD)
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_SUBSTRATE_ROOT_OVERRIDE="$dir/substrate" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GH_HEAD="$forge_head" FM_TEST_GLAB_HEAD="$forge_head" \
    PATH="$dir/fakebin:$BASE_PATH" \
    "$PR_CHECK" "$@"
}

run_create_entry() {
  local dir=$1
  shift
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_SUBSTRATE_ROOT_OVERRIDE="$dir/substrate" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    PATH="$dir/fakebin:$BASE_PATH" \
    "$PR_CREATE" "$@"
}

run_merge_entry() {
  local dir=$1 forge_head
  shift
  forge_head=${FM_TEST_GLAB_HEAD-}
  [ -n "$forge_head" ] || forge_head=$(git -C "$dir/wt" rev-parse HEAD)
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_SUBSTRATE_ROOT_OVERRIDE="$dir/substrate" \
    FM_DATA_OVERRIDE="$dir/home/data" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GLAB_CALL_COUNT="$dir/glab-call-count" \
    FM_TEST_GH_HEAD="$forge_head" FM_TEST_GLAB_HEAD="$forge_head" \
    FM_TEST_GLAB_MERGE_UNREADABLE="${FM_TEST_GLAB_MERGE_UNREADABLE:-0}" \
    PATH="$dir/fakebin:$BASE_PATH" \
    "$PR_MERGE" "$@"
}

test_pr_ready_requires_durable_self_review() {
  local dir report rc fixture_digest delivery_digest spaced_path comma_path semi_path
  dir=$(make_case self-review-required)
  write_task_meta "$dir"
  report="$dir/home/data/task-a/pr-self-review.md"
  rm -f "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/101 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a missing self-review report"
  grep -qF 'durable findings-first self-review report is unavailable or invalid' "$dir/stderr" \
    || fail "missing self-review report refusal was not explicit"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "missing self-review report left a runnable poll"

  write_self_review_report "$dir/home" task-a
  chmod 0644 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/102 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a non-private self-review report"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "invalid self-review report left a runnable poll"

  printf '%s\n' \
    'Self-review report: firstmate-pr-self-review.v1' \
    'Task id: task-a' \
    '# Findings' 'word' \
    '# Target-project diff evidence' 'word' \
    '# Firstmate substrate diff evidence' 'word' \
    '# Surface review' 'word' \
    '# Verification' 'word' \
    '# Residual risks' 'word' > "$report"
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/102 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a shallow self-review report"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "shallow self-review report left a runnable poll"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
lines = path.read_text(encoding="utf-8").splitlines()
for index, line in enumerate(lines):
    if not line.startswith("Authority: "):
        continue
    prefix, claim_and_after = line.split("claim=observed:", 1)
    claim, suffix = claim_and_after.split(" behavior=", 1)
    reference, digest, line_hex = claim.rsplit(":", 2)
    lines[index] = prefix + "claim=observed:" + reference + ":" + "0" * 64 + ":" + line_hex + " behavior=" + suffix
    break
else:
    raise SystemExit("authority observation claim was not found")
text = "\n".join(lines) + "\n"
path.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/103 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted an unbound surface observation"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "unbound surface observation left a runnable poll"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
path.write_text(text.replace("Base ref: main", "Base ref: HEAD"), encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/104 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a self-referential target base"

  write_self_review_report "$dir/home" task-a
  git -C "$dir/wt" remote set-url origin https://github.com/other/repo.git
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/104 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a URL for another repository"
  git -C "$dir/wt" remote set-url origin https://github.com/o/r.git

  set +e
  FM_TEST_GH_HEAD=0123456789abcdef0123456789abcdef01234567 \
    run_check_entry "$dir" task-a https://github.com/o/r/pull/104 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  unset FM_TEST_GH_HEAD
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a forge head for another revision"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
text = text.replace(
    "Finding count: 0\nFinding summary: none\nNone.",
    "Finding count: 1\nFinding: severity=error; path=missing-file.sh:1; evidence=observed invalid path handling; consequence=review evidence could be fabricated; fix=reject paths absent from the repository."
)
path.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/104 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a finding for a nonexistent file"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
import re
path.write_text(re.sub(r"Changed files: [0-9a-f]{64}", "Changed files: " + "1" * 64, text, count=1), encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/102 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a stale changed-file digest"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "stale self-review evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  sed -i.bak 's/^Authority: .*/Authority: reviewed; x=files; y=weak; z=claims; q=pass./' "$report"
  rm -f "$report.bak"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/107 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted arbitrary surface evidence fields"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "arbitrary surface evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  fixture_digest=$(printf 'fixture\n' | fm_pr_sha256_stream)
  fixture_line_hex=$(printf 'fixture' | od -An -tx1 | tr -d ' \n')
  fixture_binding=$(surface_binding_digest authority fixture.txt:1 "$fixture_digest" empty "$fixture_line_hex" non-authorizing retain-owner)
  sed -i.bak "s#^Authority: .*#Authority: reviewed; surface=authority; files=fixture.txt; evidence=fixture.txt:1 sha256=$fixture_digest change-sha256=$(printf empty | fm_pr_sha256_stream) line-hex=$fixture_line_hex hunk=fixture.txt:1; consequence=anchor=fixture.txt:1 sha256=$fixture_digest change-sha256=$(printf empty | fm_pr_sha256_stream) line-hex=$fixture_line_hex behavior=non-authorizing binding=$fixture_binding; fix=anchor=fixture.txt:1 sha256=$fixture_digest change-sha256=$(printf empty | fm_pr_sha256_stream) line-hex=$fixture_line_hex action=retain-owner binding=$fixture_binding#" "$report"
  rm -f "$report.bak"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted unchanged-file surface evidence"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "unchanged-file surface evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  authority_digest=$(sed -n '1p' "$dir/wt/bin/fm-pr-check.sh" | fm_pr_sha256_stream)
  authority_line_hex=$(awk 'NR == 1 { printf "%s", $0 }' "$dir/wt/bin/fm-pr-check.sh" | od -An -tx1 | tr -d ' \n')
  authority_change_digest=$(surface_change_digest "$dir" bin/fm-pr-check.sh)
  authority_binding=$(surface_binding_digest authority bin/fm-pr-check.sh:1 "$authority_digest" "$authority_change_digest" "$authority_line_hex" non-authorizing retain-owner)
  authority_record="Authority: reviewed; surface=authority; files=bin/fm-pr-check.sh; evidence=bin/fm-pr-check.sh:1 sha256=$authority_digest change-sha256=$authority_change_digest line-hex=$authority_line_hex hunk=bin/fm-pr-check.sh:1; consequence=anchor=bin/fm-pr-check.sh:1 sha256=$authority_digest change-sha256=$authority_change_digest line-hex=$authority_line_hex behavior=non-authorizing binding=$authority_binding; fix=anchor=bin/fm-pr-check.sh:1 sha256=$authority_digest change-sha256=$authority_change_digest line-hex=$authority_line_hex action=retain-owner binding=$authority_binding"
  python3 - "$report" "$authority_record" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
record = sys.argv[2]
text = path.read_text(encoding="utf-8")
text = "\n".join(record if line.startswith("Authority: ") else line for line in text.split("\n"))
path.write_text(text, encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted an unchanged context line as surface evidence"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "unchanged context evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" "$dir/wt/bin/fm-pr-check.sh" <<'PY'
import hashlib
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
authority = pathlib.Path(sys.argv[2])
line = authority.read_bytes().splitlines(keepends=True)[1]
digest = hashlib.sha256(line).hexdigest()
binding = hashlib.sha256(("authority|bin/fm-pr-check.sh:2|" + digest + "|non-authorizing|retain-owner\n").encode()).hexdigest()
text = report.read_text(encoding="utf-8")
text = re.sub(
    r"(?m)^(Authority|Security|Path|Failure|Tests|Documentation|Delivery): (.*?; evidence=)[^;]+;",
    lambda match: match.group(1) + ": " + match.group(2) + "bin/fm-pr-check.sh:2 sha256=" + digest + " hunk=bin/fm-pr-check.sh:2; consequence=anchor=bin/fm-pr-check.sh:2 sha256=" + digest + " behavior=non-authorizing binding=" + binding + "; fix=anchor=bin/fm-pr-check.sh:2 sha256=" + digest + " action=retain-owner binding=" + binding,
    text,
)
report.write_text(text, encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted reusable evidence across all review surfaces"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "reusable surface evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  security_digest=$(self_review_line_digest "$dir" bin/fm-pr-lib.sh)
  python3 - "$report" "$security_digest" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
security_digest = sys.argv[2]
binding = __import__("hashlib").sha256(("authority|bin/fm-pr-lib.sh:2|" + security_digest + "|non-authorizing|retain-owner\n").encode()).hexdigest()
text = report.read_text(encoding="utf-8")
text = re.sub(
    r"(?m)^Authority: .*",
    "Authority: reviewed; surface=authority; files=bin/fm-pr-check.sh; evidence=bin/fm-pr-lib.sh:2 sha256=" + security_digest + " hunk=bin/fm-pr-lib.sh:2; consequence=anchor=bin/fm-pr-lib.sh:2 sha256=" + security_digest + " behavior=non-authorizing binding=" + binding + "; fix=anchor=bin/fm-pr-lib.sh:2 sha256=" + security_digest + " action=retain-owner binding=" + binding,
    text,
    count=1,
)
report.write_text(text, encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted cross-surface evidence substitution"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "cross-surface evidence substitution left a runnable poll"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" "$dir/wt" <<'PY'
import hashlib
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
root = pathlib.Path(sys.argv[2])
paths = {
    "Authority": "bin/fm-operational-input.sh",
    "Security": "bin/fm-pr-check.sh",
    "Path": "tests/fm-pr-check-security.test.sh",
    "Failure": ".agents/skills/firstmate-pr-self-review/SKILL.md",
    "Tests": "bin/fm-pr-create.sh",
    "Documentation": "bin/fm-pr-lib.sh",
    "Delivery": "bin/fm-pr-self-review-check.sh",
}

behaviors = {
    "Authority": "non-authorizing",
    "Security": "provenance-bound",
    "Path": "path-safe",
    "Failure": "fail-closed",
    "Tests": "behavioral",
    "Documentation": "contract-aligned",
    "Delivery": "no-mistakes-owned",
}
actions = {
    "Authority": "retain-owner",
    "Security": "retain-boundary",
    "Path": "retain-validation",
    "Failure": "retain-refusal",
    "Tests": "retain-regression",
    "Documentation": "retain-contract",
    "Delivery": "retain-no-mistakes",
}
def binding(surface, relative, digest):
    return hashlib.sha256((surface.lower() + "|" + relative + ":2|" + digest + "|" + behaviors[surface] + "|" + actions[surface] + "\n").encode()).hexdigest()
text = report.read_text(encoding="utf-8")
for surface, relative in paths.items():
    line = (root / relative).read_bytes().splitlines(keepends=True)[1]
    digest = hashlib.sha256(line).hexdigest()
    text = re.sub(
        rf"(?m)^{surface}: reviewed; surface=[^;]+; files=[^;]+; evidence=[^;]+;",
        f"{surface}: reviewed; surface={surface.lower()}; files={relative}; evidence={relative}:2 sha256={digest} hunk={relative}:2; consequence=anchor={relative}:2 sha256={digest} behavior={behaviors[surface]} binding={binding(surface, relative, digest)}; fix=anchor={relative}:2 sha256={digest} action={actions[surface]} binding={binding(surface, relative, digest)}",
        text,
        count=1,
    )
report.write_text(text, encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted cross-category surface evidence"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "cross-category surface evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  authority_digest=$(self_review_line_digest "$dir" bin/fm-pr-check.sh)
  authority_line_hex=$(self_review_line_hex "$dir" bin/fm-pr-check.sh)
  authority_change_digest=$(surface_change_digest_for_file "$dir" bin/fm-pr-check.sh)
  authority_record=$(surface_review_single_record Authority authority bin/fm-pr-check.sh "$authority_digest" "$authority_line_hex" "$authority_change_digest")
  python3 - "$report" "$authority_record" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
record = sys.argv[2]
report.write_text(re.sub(r"(?m)^Authority: .*", record, report.read_text(encoding="utf-8"), count=1), encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a same-side review of a modified hunk"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "same-side modified-hunk evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  authority_digest=$(self_review_line_digest "$dir" bin/fm-pr-check.sh)
  sed -i.bak "s#^Authority: .*#Authority: reviewed; surface=authority; files=bin/fm-pr-check.sh; evidence=bin/fm-pr-check.sh:2 sha256=$authority_digest hunk=bin/fm-pr-check.sh:2; consequence=anchor=bin/fm-pr-check.sh:2 sha256=$authority_digest behavior=non-authorizing binding=0000000000000000000000000000000000000000000000000000000000000000; fix=anchor=bin/fm-pr-check.sh:2 sha256=$authority_digest action=retain-owner binding=0000000000000000000000000000000000000000000000000000000000000000#" "$report"
  rm -f "$report.bak"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted filler surface evidence"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "filler surface evidence left a runnable poll"

  write_self_review_report "$dir/home" task-a
  authority_digest=$(self_review_line_digest "$dir" bin/fm-pr-check.sh)
  authority_change_digest=$(surface_change_digest_for_file "$dir" bin/fm-pr-check.sh)
  bad_line_hex=00
  bad_binding=$(surface_binding_digest authority bin/fm-pr-check.sh:2 "$authority_digest" "$authority_change_digest" "$bad_line_hex" non-authorizing retain-owner)
  sed -i.bak "s#^Authority: .*#Authority: reviewed; surface=authority; files=bin/fm-pr-check.sh; evidence=bin/fm-pr-check.sh:2 sha256=$authority_digest change-sha256=$authority_change_digest line-hex=$bad_line_hex hunk=bin/fm-pr-check.sh:2; consequence=anchor=bin/fm-pr-check.sh:2 sha256=$authority_digest change-sha256=$authority_change_digest line-hex=$bad_line_hex behavior=non-authorizing binding=$bad_binding; fix=anchor=bin/fm-pr-check.sh:2 sha256=$authority_digest change-sha256=$authority_change_digest line-hex=$bad_line_hex action=retain-owner binding=$bad_binding#" "$report"
  rm -f "$report.bak"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/108 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a surface claim with a false changed-line anchor"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "false changed-line anchor left a runnable poll"

  write_self_review_report "$dir/home" task-a
  sed -i.bak 's/^Authority: .*/Authority: reviewed; surface=authority; files=bin\/fm-pr-lib.sh; evidence=bin\/fm-pr-lib.sh:2 sha256=0000000000000000000000000000000000000000000000000000000000000000 hunk=bin\/fm-pr-lib.sh:2; consequence=anchor=bin\/fm-pr-lib.sh:2 sha256=0000000000000000000000000000000000000000000000000000000000000000 behavior=non-authorizing binding=0000000000000000000000000000000000000000000000000000000000000000; fix=anchor=bin\/fm-pr-lib.sh:2 sha256=0000000000000000000000000000000000000000000000000000000000000000 action=retain-owner binding=0000000000000000000000000000000000000000000000000000000000000000/' "$report"
  rm -f "$report.bak"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/109 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted lexical evidence with a false line digest"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "false line digest left a runnable poll"

  write_self_review_report "$dir/home" task-a
  chmod 0600 "$report"
  set +e
  FM_TEST_GH_BASE=other run_check_entry "$dir" task-a https://github.com/o/r/pull/103 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a forge base different from the approved base"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "forge base mismatch left a runnable poll"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
text = re.sub(r"behavior-sha256=[0-9a-f]{64}", "behavior-sha256=" + "0" * 64, text, count=1)
path.write_text(text, encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/103 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a forged surface behavior proof"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "forged surface behavior proof left a runnable poll"

  write_self_review_report "$dir/home" task-a
  python3 - "$report" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
text = text.replace("before-hex=", "before-hex=none", 1)
path.write_text(text, encoding="utf-8")
PY
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/103 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted a false before/after behavior transition"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "false before/after transition left a runnable poll"

  write_self_review_report "$dir/home" task-a
  run_check_entry "$dir" task-a https://github.com/o/r/pull/103 >/dev/null \
    || fail "PR-ready path rejected a valid durable self-review report"
  FM_ROOT_OVERRIDE="$dir/root" FM_SUBSTRATE_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" "$SELF_REVIEW_CHECK" task-a no-mistakes >/dev/null \
    || fail "shared self-review check rejected a valid durable self-review report"
  fm_pr_poll_artifacts_valid "$dir/home/state" task-a "$POLL" \
    || fail "valid self-review report did not permit a valid PR poll"

  rm -f "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll" "$dir/home/state/task-a.pr-poll-registration"
  rm "$dir/wt/bin/fm-pr-create.sh"
  git -C "$dir/wt" add -u bin/fm-pr-create.sh
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm delete-surface
  write_self_review_report "$dir/home" task-a
  delivery_digest=$(git -C "$dir/wt" show "main:bin/fm-pr-create.sh" | sed -n '1p' | fm_pr_sha256_stream)
  delivery_change_digest=$(surface_change_digest_for_file "$dir" bin/fm-pr-create.sh)
  delivery_line_hex=$(git -C "$dir/wt" show "main:bin/fm-pr-create.sh" | awk 'NR == 1 { printf "%s", $0 }' | od -An -tx1 | tr -d ' \n')
  delivery_record=$(surface_review_single_record_at_line Delivery delivery bin/fm-pr-create.sh 1 "$delivery_digest" "$delivery_line_hex" "$delivery_change_digest" old)
  python3 - "$report" "$delivery_record" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
record = sys.argv[2]
text = report.read_text(encoding="utf-8")
report.write_text(re.sub(r"(?m)^Delivery: .*", record, text, count=1), encoding="utf-8")
PY
  rm -f "$report.bak"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/105 >/dev/null \
    || fail "PR-ready path rejected a deleted changed-file evidence reference"

  git -C "$dir/wt" branch fm/m1-001-provenance-validator main
  sed -i.bak 's/Base ref: main/Base ref: fm\/m1-001-provenance-validator/' "$report"
  rm -f "$report.bak"
  sed -i.bak 's/^review_base_ref=main$/review_base_ref=fm\/m1-001-provenance-validator/' "$dir/home/state/task-a.meta"
  rm -f "$dir/home/state/task-a.meta.bak"
  FM_TEST_GH_BASE=fm/m1-001-provenance-validator \
    run_check_entry "$dir" task-a https://github.com/o/r/pull/105 >/dev/null \
    || fail "PR-ready path rejected a task-approved non-default base"

  sed -i.bak 's/^review_base_ref=fm\/m1-001-provenance-validator$/review_base_ref=main/' "$dir/home/state/task-a.meta"
  rm -f "$dir/home/state/task-a.meta.bak"
  printf 'fixture\nrestored delivery surface\n' > "$dir/wt/bin/fm-pr-create.sh"
  git -C "$dir/wt" add bin/fm-pr-create.sh
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm restore-delivery
  printf '#!/usr/bin/env bash\nspaced evidence\n' > "$dir/wt/bin/fm-pr spaced.sh"
  printf '%s\n' 'fixture' 'authority spaced-path evidence' > "$dir/wt/bin/fm-pr-check.sh"
  printf '%s\n' 'fixture' 'security spaced-path evidence' > "$dir/wt/bin/fm-pr-lib.sh"
  printf '%s\n' 'fixture' 'path spaced-path evidence' > "$dir/wt/bin/fm-pr-self-review-check.sh"
  printf '%s\n' 'fixture' 'failure spaced-path evidence' > "$dir/wt/bin/fm-operational-input.sh"
  printf '%s\n' 'fixture' 'tests spaced-path evidence' > "$dir/wt/tests/fm-pr-check-security.test.sh"
  printf '%s\n' 'fixture' 'documentation spaced-path evidence' > "$dir/wt/.agents/skills/firstmate-pr-self-review/SKILL.md"
  printf '%s\n' 'fixture' 'delivery spaced-path evidence' > "$dir/wt/bin/fm-pr-create.sh"
  git -C "$dir/wt" add -- 'bin/fm-pr spaced.sh' bin tests .agents
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm spaced-path
  write_self_review_report "$dir/home" task-a
  spaced_path=$(fm_pr_review_path_encode 'bin/fm-pr spaced.sh')
  python3 - "$report" "$spaced_path" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
spaced_path = sys.argv[2]
text = report.read_text(encoding="utf-8")
text = re.sub(
    r"(?m)^Authority: .*",
    lambda match: match.group(0).replace("files=bin/fm-pr-check.sh;", "files=bin/fm-pr-check.sh," + spaced_path + ";"),
    text,
    count=1,
  )
report.write_text(text, encoding="utf-8")
PY
  rm -f "$report.bak"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/110 >/dev/null \
    || fail "PR-ready path rejected a changed file with spaces"
  rm -f "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll" "$dir/home/state/task-a.pr-poll-registration"

  printf '#!/usr/bin/env bash\ncomma evidence\n' > "$dir/wt/bin/fm-pr,comma.sh"
  printf '#!/usr/bin/env bash\nsemicolon evidence\n' > "$dir/wt/bin/fm-pr;semi.sh"
  git -C "$dir/wt" add -- 'bin/fm-pr,comma.sh' 'bin/fm-pr;semi.sh'
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm delimiter-paths
  printf '%s\n' 'fixture' 'authority delimiter evidence' > "$dir/wt/bin/fm-pr-check.sh"
  printf '%s\n' 'fixture' 'security delimiter evidence' > "$dir/wt/bin/fm-pr-lib.sh"
  printf '%s\n' 'fixture' 'path delimiter evidence' > "$dir/wt/bin/fm-pr-self-review-check.sh"
  printf '%s\n' 'fixture' 'failure delimiter evidence' > "$dir/wt/bin/fm-operational-input.sh"
  printf '%s\n' 'fixture' 'tests delimiter evidence' > "$dir/wt/tests/fm-pr-check-security.test.sh"
  printf '%s\n' 'fixture' 'documentation delimiter evidence' > "$dir/wt/.agents/skills/firstmate-pr-self-review/SKILL.md"
  printf '%s\n' 'fixture' 'delivery delimiter evidence' > "$dir/wt/bin/fm-pr-create.sh"
  git -C "$dir/wt" add bin tests .agents
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm delimiter-surface-owners
  write_self_review_report "$dir/home" task-a
  spaced_path=$(fm_pr_review_path_encode 'bin/fm-pr spaced.sh')
  comma_path=$(fm_pr_review_path_encode 'bin/fm-pr,comma.sh')
  semi_path=$(fm_pr_review_path_encode 'bin/fm-pr;semi.sh')
  python3 - "$report" "bin/fm-pr-check.sh,$spaced_path,$comma_path,$semi_path" "bin/fm-pr-lib.sh,$comma_path" "bin/fm-pr-self-review-check.sh,$semi_path" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
authority_files, security_files, path_files = sys.argv[2:5]
text = report.read_text(encoding="utf-8")
for surface, files in (("Authority", authority_files), ("Security", security_files), ("Path", path_files)):
    text = re.sub(rf"(?m)^({surface}: .*?files=)[^;]+(; evidence=)", rf"\g<1>{files}\g<2>", text, count=1)
report.write_text(text, encoding="utf-8")
PY
  run_check_entry "$dir" task-a https://github.com/o/r/pull/111 >/dev/null \
    || fail "PR-ready path rejected comma, semicolon, or space in encoded paths"
  control_path=$'.agents/control\t\n'
  printf '%s\n' 'control evidence' > "$dir/wt/$control_path"
  git -C "$dir/wt" add -- "$control_path"
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm control-path
  write_self_review_report "$dir/home" task-a
  control_path=$(fm_pr_review_path_encode "$control_path")
  control_surface_files="bin/fm-pr-check.sh,$spaced_path,$comma_path,$semi_path,$control_path"
  python3 - "$report" "$control_surface_files" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
control_surface_files = sys.argv[2]
text = report.read_text(encoding="utf-8")
text = re.sub(
    r"(?m)^(Authority: .*?files=)[^;]+(; evidence=)",
    rf"\g<1>{control_surface_files}\g<2>",
    text,
    count=1,
)
report.write_text(text, encoding="utf-8")
PY
  rm -f "$report.bak"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/112 >/dev/null \
    || fail "PR-ready path rejected a tab/newline filename"
  write_self_review_report "$dir/home" task-a
  rm -f "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll" "$dir/home/state/task-a.pr-poll-registration"
  printf 'uncommitted substrate change\n' >> "$dir/substrate/fixture.txt"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/106 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted dirty substrate evidence"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "dirty substrate evidence left a runnable poll"
  pass "PR-ready path requires a private durable findings-first self-review"
}

test_pr_ready_tracks_production_surface_ownership() {
  local dir report changed_paths changed_digest authority_record security_record path_record failure_record delivery_record tests_binding documentation_binding rc
  dir=$(make_case production-surface-ownership)
  git -C "$dir/wt" reset --hard -q main
  mkdir -p "$dir/wt/bin/firstmate_factory"
  printf '%s\n' 'fixture' 'brief production evidence' > "$dir/wt/bin/fm-brief.sh"
  printf '%s\n' 'fixture' 'spawn production evidence' > "$dir/wt/bin/fm-spawn.sh"
  printf '%s\n' 'fixture' 'failure production evidence' > "$dir/wt/bin/fm-operational-input.sh"
  printf '%s\n' 'fixture' 'delivery production evidence' > "$dir/wt/bin/fm-pr-create.sh"
  printf '%s\n' 'fixture' 'validator production evidence' > "$dir/wt/bin/firstmate_factory/validator.py"
  git -C "$dir/wt" add bin
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm production-surface-ownership
  write_task_meta "$dir"
  report="$dir/home/data/task-a/pr-self-review.md"
  changed_paths=bin/fm-brief.sh,bin/fm-spawn.sh,bin/fm-operational-input.sh,bin/fm-pr-create.sh,bin/firstmate_factory/validator.py
  changed_digest=$(sed -n 's/^Changed files: //p' "$report")
  authority_record=$(surface_review_single_record_at_line Authority authority bin/fm-brief.sh 2 "$(self_review_line_digest "$dir" bin/fm-brief.sh)" "$(self_review_line_hex "$dir" bin/fm-brief.sh)" "$(surface_change_digest_for_file "$dir" bin/fm-brief.sh)")
  security_record=$(surface_review_single_record_at_line Security security bin/firstmate_factory/validator.py 2 "$(self_review_line_digest "$dir" bin/firstmate_factory/validator.py)" "$(self_review_line_hex "$dir" bin/firstmate_factory/validator.py)" "$(surface_change_digest_for_file "$dir" bin/firstmate_factory/validator.py)")
  path_record=$(surface_review_single_record_at_line Path path bin/fm-spawn.sh 2 "$(self_review_line_digest "$dir" bin/fm-spawn.sh)" "$(self_review_line_hex "$dir" bin/fm-spawn.sh)" "$(surface_change_digest_for_file "$dir" bin/fm-spawn.sh)")
  failure_record=$(surface_review_single_record_at_line Failure failure bin/fm-operational-input.sh 2 "$(self_review_line_digest "$dir" bin/fm-operational-input.sh)" "$(self_review_line_hex "$dir" bin/fm-operational-input.sh)" "$(surface_change_digest_for_file "$dir" bin/fm-operational-input.sh)")
  delivery_record=$(surface_review_single_record_at_line Delivery delivery bin/fm-pr-create.sh 2 "$(self_review_line_digest "$dir" bin/fm-pr-create.sh)" "$(self_review_line_hex "$dir" bin/fm-pr-create.sh)" "$(surface_change_digest_for_file "$dir" bin/fm-pr-create.sh)")
  tests_binding=$(printf '%s\n' "tests|unaffected|$changed_paths|$changed_digest|behavioral|retain-regression" | fm_pr_sha256_stream)
  documentation_binding=$(printf '%s\n' "documentation|unaffected|$changed_paths|$changed_digest|contract-aligned|retain-contract" | fm_pr_sha256_stream)
  python3 - "$report" "$changed_paths" "$authority_record" "$security_record" "$path_record" "$failure_record" "$delivery_record" "$tests_binding" "$documentation_binding" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
changed_paths, authority, security, path, failure, delivery, tests_binding, documentation_binding = sys.argv[2:]
records = {
    "Authority": authority,
    "Security": security,
    "Path": path,
    "Failure": failure,
    "Delivery": delivery,
    "Tests": f"Tests: reviewed; surface=tests; scope=unaffected; files={changed_paths}; rationale=no applicable changed tests surface; binding={tests_binding}",
    "Documentation": f"Documentation: reviewed; surface=documentation; scope=unaffected; files={changed_paths}; rationale=no applicable changed documentation surface; binding={documentation_binding}",
}
text = report.read_text(encoding="utf-8")
for surface, record in records.items():
    text = re.sub(rf"(?m)^{surface}: .*", record, text, count=1)
report.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/118 >/dev/null \
    || fail "PR-ready path treated production changes as unrelated to every surface"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "production surface ownership did not publish a runnable poll"
  pass "PR-ready path derives applicability from production surface ownership"
}

write_one_new_file_surface_report() {
  local dir=$1 documentation_file=${2:-AGENTS.md} review_files=${3:-AGENTS.md}
  local report changed_digest authority_record delivery_record
  local security_record path_record failure_record tests_record documentation_record
  write_task_meta "$dir"
  report="$dir/home/data/task-a/pr-self-review.md"
  changed_digest=$(sed -n 's/^Changed files: //p' "$report")
  authority_record=$(surface_review_single_record_at_line Authority authority AGENTS.md 2 \
    "$(self_review_line_digest "$dir" AGENTS.md)" "$(self_review_line_hex "$dir" AGENTS.md)" \
    "$(surface_change_digest_for_file "$dir" AGENTS.md)")
  delivery_record=$(surface_review_single_record_at_line Delivery delivery AGENTS.md 2 \
    "$(self_review_line_digest "$dir" AGENTS.md)" "$(self_review_line_hex "$dir" AGENTS.md)" \
    "$(surface_change_digest_for_file "$dir" AGENTS.md)")
  security_record=$(surface_unaffected_record_for_file Security security AGENTS.md "$changed_digest")
  path_record=$(surface_unaffected_record_for_file Path path AGENTS.md "$changed_digest")
  failure_record=$(surface_unaffected_record_for_file Failure failure AGENTS.md "$changed_digest")
  tests_record=$(surface_unaffected_record_for_file Tests tests AGENTS.md "$changed_digest")
  documentation_record=$(surface_review_single_record_at_line Documentation documentation "$documentation_file" 2 \
    "$(self_review_line_digest "$dir" "$documentation_file")" "$(self_review_line_hex "$dir" "$documentation_file")" \
    "$(surface_change_digest_for_file "$dir" "$documentation_file")")
  python3 - "$report" "$authority_record" "$security_record" "$path_record" "$failure_record" "$tests_record" "$documentation_record" "$delivery_record" "$review_files" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
records = dict(zip(
    ("Authority", "Security", "Path", "Failure", "Tests", "Documentation", "Delivery"),
    sys.argv[2:9],
))
text = report.read_text(encoding="utf-8")
for surface, record in records.items():
    if "; scope=unaffected;" not in record:
        record = re.sub(r"; files=[^;]*;", "; files=" + sys.argv[9] + ";", record)
    text = re.sub(rf"(?m)^{surface}: .*", record, text, count=1)
report.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
}

test_pr_ready_accepts_external_rust_surface_owners() {
  local dir report changed_paths changed_digest source_file tests_file docs_file
  local source_digest tests_digest docs_digest authority_record security_record path_record
  local failure_record tests_record documentation_record delivery_record
  dir=$(make_case external-rust-surface-owners)
  git -C "$dir/wt" reset --hard -q main
  source_file=crates/factory-testkit/src/process.rs
  tests_file=crates/factory-testkit/tests/f06_review.rs
  docs_file=README.md
  mkdir -p "$dir/wt/$(dirname "$source_file")" "$dir/wt/$(dirname "$tests_file")"
  printf '%s\n' 'fixture' 'rust source evidence' > "$dir/wt/$source_file"
  printf '%s\n' 'fixture' 'rust test evidence' > "$dir/wt/$tests_file"
  printf '%s\n' 'fixture' 'F06 documentation evidence' > "$dir/wt/$docs_file"
  git -C "$dir/wt" add crates README.md
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm external-rust-surface-owners
  write_task_meta "$dir"
  report="$dir/home/data/task-a/pr-self-review.md"
  changed_paths=$(git -C "$dir/wt" diff --name-only main HEAD | paste -sd, -)
  changed_digest=$(sed -n 's/^Changed files: //p' "$report")
  source_digest=$(self_review_line_digest "$dir" "$source_file")
  tests_digest=$(self_review_line_digest "$dir" "$tests_file")
  docs_digest=$(self_review_line_digest "$dir" "$docs_file")
  authority_record=$(surface_review_single_record_at_line Authority authority "$source_file" 2 "$source_digest" "$(self_review_line_hex "$dir" "$source_file")" "$(surface_change_digest_for_file "$dir" "$source_file")")
  security_record=$(surface_review_single_record_at_line Security security "$source_file" 2 "$source_digest" "$(self_review_line_hex "$dir" "$source_file")" "$(surface_change_digest_for_file "$dir" "$source_file")")
  path_record=$(surface_review_single_record_at_line Path path "$source_file" 2 "$source_digest" "$(self_review_line_hex "$dir" "$source_file")" "$(surface_change_digest_for_file "$dir" "$source_file")")
  failure_record=$(surface_review_single_record_at_line Failure failure "$source_file" 2 "$source_digest" "$(self_review_line_hex "$dir" "$source_file")" "$(surface_change_digest_for_file "$dir" "$source_file")")
  tests_record=$(surface_review_single_record_at_line Tests tests "$tests_file" 2 "$tests_digest" "$(self_review_line_hex "$dir" "$tests_file")" "$(surface_change_digest_for_file "$dir" "$tests_file")")
  documentation_record=$(surface_review_single_record_at_line Documentation documentation "$docs_file" 2 "$docs_digest" "$(self_review_line_hex "$dir" "$docs_file")" "$(surface_change_digest_for_file "$dir" "$docs_file")")
  delivery_record=$(surface_unaffected_record_for_file Delivery delivery "$docs_file" "$changed_digest")
  python3 - "$report" "$changed_paths" "$authority_record" "$security_record" "$path_record" "$failure_record" "$tests_record" "$documentation_record" "$delivery_record" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
changed_paths = sys.argv[2]
records = dict(zip(
    ("Authority", "Security", "Path", "Failure", "Tests", "Documentation", "Delivery"),
    sys.argv[3:],
))
text = report.read_text(encoding="utf-8")
for surface, record in records.items():
    if "; scope=unaffected;" not in record:
        record = re.sub(r"; files=[^;]*;", "; files=" + changed_paths + ";", record, count=1)
    text = re.sub(rf"(?m)^{surface}: .*", record, text, count=1)
report.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/122 >/dev/null \
    || fail "PR-ready path rejected truthful Rust workspace surface evidence"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "Rust workspace surface evidence did not publish a runnable poll"
  pass "PR-ready path accepts truthful Rust workspace source and nested test surface evidence"
}

test_pr_ready_allows_one_new_file_multiple_surface_coverage() {
  local dir
  dir=$(make_case one-new-file-multiple-surfaces)
  git -C "$dir/wt" reset --hard -q main
  printf '%s\n' 'fixture' '# shared authority and delivery instructions' > "$dir/wt/AGENTS.md"
  git -C "$dir/wt" add AGENTS.md
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm one-new-file
  write_one_new_file_surface_report "$dir"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/119 >/dev/null \
    || fail "PR-ready path rejected one new AGENTS.md hunk serving authority and delivery"
  pass "PR-ready path accepts one genuine new-file hunk for multiple applicable surfaces"
}

test_pr_ready_treats_agent_section_docs_as_authority_and_delivery_owners() {
  local dir report doc changed_digest doc_digest doc_line_hex doc_change_digest surface label
  local authority_record delivery_record documentation_record security_record path_record failure_record tests_record
  dir=$(make_case agent-section-owner)
  git -C "$dir/wt" reset --hard -q main
  doc=docs/agent-sections/task-lifecycle.md
  mkdir -p "$dir/wt/docs/agent-sections"
  printf '%s\n' 'fixture' '- Merge authority and delivery-mode rules.' > "$dir/wt/$doc"
  git -C "$dir/wt" add "$doc"
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm agent-section-doc
  write_task_meta "$dir"
  report="$dir/home/data/task-a/pr-self-review.md"
  changed_digest=$(sed -n 's/^Changed files: //p' "$report")
  doc_digest=$(self_review_line_digest "$dir" "$doc")
  doc_line_hex=$(self_review_line_hex "$dir" "$doc")
  doc_change_digest=$(surface_change_digest_for_file "$dir" "$doc")
  authority_record=$(surface_review_single_record_at_line Authority authority "$doc" 2 "$doc_digest" "$doc_line_hex" "$doc_change_digest")
  delivery_record=$(surface_review_single_record_at_line Delivery delivery "$doc" 2 "$doc_digest" "$doc_line_hex" "$doc_change_digest")
  documentation_record=$(surface_review_single_record_at_line Documentation documentation "$doc" 2 "$doc_digest" "$doc_line_hex" "$doc_change_digest")
  security_record=$(surface_unaffected_record_for_file Security security "$doc" "$changed_digest")
  path_record=$(surface_unaffected_record_for_file Path path "$doc" "$changed_digest")
  failure_record=$(surface_unaffected_record_for_file Failure failure "$doc" "$changed_digest")
  tests_record=$(surface_unaffected_record_for_file Tests tests "$doc" "$changed_digest")
  python3 - "$report" "$authority_record" "$security_record" "$path_record" "$failure_record" "$tests_record" "$documentation_record" "$delivery_record" <<'PY2'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
records = dict(zip(
    ("Authority", "Security", "Path", "Failure", "Tests", "Documentation", "Delivery"),
    sys.argv[2:9],
))
text = report.read_text(encoding="utf-8")
for surface, record in records.items():
    text = re.sub(rf"(?m)^{surface}: .*", lambda _match, record=record: record, text, count=1)
report.write_text(text, encoding="utf-8")
PY2
  chmod 0600 "$report"
  FM_HOME="$dir/home" "$SELF_REVIEW_CHECK" task-a no-mistakes > "$dir/valid.out" 2> "$dir/valid.err" \
    || fail "self-review check rejected $doc as authority and delivery owner evidence: $(cat "$dir/valid.err")"
  cp "$report" "$dir/valid-report.md"
  for surface in authority delivery; do
    case "$surface" in
      authority) label=Authority ;;
      delivery) label=Delivery ;;
    esac
    cp "$dir/valid-report.md" "$report"
    python3 - "$report" "$label" "$(surface_unaffected_record_for_file "$label" "$surface" "$doc" "$changed_digest")" <<'PY2'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
text = report.read_text(encoding="utf-8")
report.write_text(re.sub(rf"(?m)^{sys.argv[2]}: .*", lambda _match: sys.argv[3], text, count=1), encoding="utf-8")
PY2
    chmod 0600 "$report"
    if FM_HOME="$dir/home" "$SELF_REVIEW_CHECK" task-a no-mistakes > "$dir/unaffected.out" 2> "$dir/unaffected.err"; then
      fail "self-review check accepted $surface scope=unaffected although $doc changed"
    fi
  done
  pass "PR-ready path treats docs/agent-sections as an authority and delivery owner and relevant changed path"
}

test_pr_ready_overlapping_owner_coverage() {
  local dir report documentation_file variant bad_record
  dir=$(make_case overlapping-owner-coverage)
  git -C "$dir/wt" reset --hard -q main
  mkdir -p "$dir/wt/docs"
  for documentation_file in AGENTS.md README.md docs/setup.md; do
    printf '%s\n' 'fixture' "new $documentation_file contract" > "$dir/wt/$documentation_file"
  done
  git -C "$dir/wt" add AGENTS.md README.md docs/setup.md
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm overlapping-owners
  report="$dir/home/data/task-a/pr-self-review.md"
  for documentation_file in README.md docs/setup.md; do
    write_one_new_file_surface_report "$dir" "$documentation_file" AGENTS.md,README.md,docs/setup.md
    FM_HOME="$dir/home" "$SELF_REVIEW_CHECK" task-a no-mistakes > "$dir/valid.out" 2> "$dir/valid.err" \
      || fail "overlapping AGENTS.md owners rejected documentation evidence from $documentation_file: $(cat "$dir/valid.err")"
  done
  write_one_new_file_surface_report "$dir" README.md AGENTS.md,README.md,docs/setup.md
  cp "$report" "$dir/valid-report.md"
  for variant in collapsed borrowed missing-file fake-bytes generic-claim missing-claim stale-head; do
    cp "$dir/valid-report.md" "$report"
    bad_record=
    case "$variant" in
      collapsed)
        bad_record=$(surface_review_single_record_at_line Documentation documentation AGENTS.md 2 \
          "$(self_review_line_digest "$dir" AGENTS.md)" "$(self_review_line_hex "$dir" AGENTS.md)" \
          "$(surface_change_digest_for_file "$dir" AGENTS.md)") ;;
      borrowed)
        bad_record=$(surface_review_single_record_at_line Authority authority README.md 2 \
          "$(self_review_line_digest "$dir" README.md)" "$(self_review_line_hex "$dir" README.md)" \
          "$(surface_change_digest_for_file "$dir" README.md)") ;;
      fake-bytes)
        bad_record=$(surface_review_single_record_at_line Authority authority AGENTS.md 2 \
          "$(printf 'invented\n' | fm_pr_sha256_stream)" 696e76656e746564 \
          "$(surface_change_digest_for_file "$dir" AGENTS.md)") ;;
    esac
    python3 - "$report" "$variant" "$bad_record" <<'PYCASE'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
variant, record = sys.argv[2:]
text = report.read_text(encoding="utf-8")
if record:
    record = re.sub(r"; files=[^;]*;", "; files=AGENTS.md,README.md,docs/setup.md;", record)
    surface = record.split(":", 1)[0]
    text = re.sub(rf"(?m)^{surface}: .*", record, text, count=1)
elif variant == "missing-file":
    text = text.replace(",docs/setup.md", "")
elif variant in ("generic-claim", "missing-claim"):
    claim = "claim=reviewed" if variant == "generic-claim" else ""
    text = re.sub(r"claim=observed:[^ ]+", claim, text, count=1)
elif variant == "stale-head":
    text = re.sub(r"(?m)^Head SHA: .*", "Head SHA: " + "0" * 40, text)
report.write_text(text, encoding="utf-8")
PYCASE
    if FM_HOME="$dir/home" "$SELF_REVIEW_CHECK" task-a no-mistakes > "$dir/$variant.out" 2> "$dir/$variant.err"; then
      fail "overlapping-owner report accepted $variant evidence"
    fi
    grep -qF 'durable findings-first self-review report is unavailable or invalid' "$dir/$variant.err" \
      || fail "$variant failed outside the report validator"
  done
  cp "$dir/valid-report.md" "$report"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/121 >/dev/null \
    || fail "PR-ready path rejected overlapping owners with complete three-file coverage"
  pass "overlapping owners retain maximum feasible file coverage, exact subject, inventory, and surface proofs"
}

test_pr_ready_rejects_irrelevant_surface_evidence_and_proves_owner_mutation() {
  local dir report bad_security mutant mutant_rc rc
  dir=$(make_case irrelevant-one-file-surface)
  git -C "$dir/wt" reset --hard -q main
  printf '%s\n' 'fixture' '# shared authority and delivery instructions' > "$dir/wt/AGENTS.md"
  git -C "$dir/wt" add AGENTS.md
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm one-new-file
  write_one_new_file_surface_report "$dir"
  report="$dir/home/data/task-a/pr-self-review.md"
  bad_security=$(surface_review_single_record_at_line Security security AGENTS.md 2 \
    "$(self_review_line_digest "$dir" AGENTS.md)" "$(self_review_line_hex "$dir" AGENTS.md)" \
    "$(surface_change_digest_for_file "$dir" AGENTS.md)")
  python3 - "$report" "$bad_security" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
record = sys.argv[2]
report.write_text(re.sub(r"(?m)^Security: .*", record, report.read_text(encoding="utf-8"), count=1), encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/120 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted borrowed evidence from an irrelevant owner surface"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "irrelevant owner evidence left a runnable poll"

  mutant="$dir/mutant-root"
  mkdir -p "$mutant/bin"
  cp "$ROOT/bin/fm-pr-self-review-check.sh" "$mutant/bin/fm-pr-self-review-check.sh"
  cp "$ROOT/bin/fm-pr-lib.sh" "$mutant/bin/fm-pr-lib.sh"
  python3 - "$mutant/bin/fm-pr-lib.sh" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
needle = '    fm_pr_review_surface_path_valid "$surface_name" "$evidence_file" || return 1\n'
replacement = '    : # mutation: omit surface-owner validation\n'
if needle not in text:
    raise SystemExit("owner-validation seam not found")
path.write_text(text.replace(needle, replacement, 1), encoding="utf-8")
PY
  set +e
  FM_ROOT_OVERRIDE="$mutant" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
    "$mutant/bin/fm-pr-self-review-check.sh" task-a no-mistakes >/dev/null 2> "$dir/mutant.err"
  mutant_rc=$?
  set -e
  [ "$mutant_rc" -eq 0 ] || fail "owner-validation mutation did not expose the borrowed-evidence negative fixture: $(cat "$dir/mutant.err")"
  pass "irrelevant owner evidence is rejected, and a source mutation demonstrates that the negative guard is load-bearing"
}

test_pr_ready_rejects_unrelated_small_diff_surface_evidence() {
  local dir report small_digest small_change_digest small_line_hex fixture_digest fixture_change_digest fixture_line_hex rc
  dir=$(make_case small-surface-relevance)
  git -C "$dir/wt" reset --hard -q main
  printf '%s\n' 'changed authority' >> "$dir/wt/bin/fm-pr-check.sh"
  printf '%s\n' 'changed fixture' >> "$dir/wt/fixture.txt"
  git -C "$dir/wt" add -- bin/fm-pr-check.sh fixture.txt
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm small-surface
  write_self_review_report "$dir/home" task-a
  report="$dir/home/data/task-a/pr-self-review.md"
  small_digest=$(self_review_line_digest "$dir" bin/fm-pr-check.sh)
  small_change_digest=$(surface_change_digest_for_file "$dir" bin/fm-pr-check.sh)
  small_line_hex=$(self_review_line_hex "$dir" bin/fm-pr-check.sh)
  fixture_digest=$(self_review_line_digest "$dir" fixture.txt)
  fixture_change_digest=$(surface_change_digest_for_file "$dir" fixture.txt)
  fixture_line_hex=$(self_review_line_hex "$dir" fixture.txt)
  python3 - "$report" "$small_digest" "$small_change_digest" "$small_line_hex" "$fixture_digest" "$fixture_change_digest" "$fixture_line_hex" <<'PY'
import hashlib
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
small_digest, small_change_digest, small_line_hex = sys.argv[2:5]
fixture_digest, fixture_change_digest, fixture_line_hex = sys.argv[5:8]
behaviors = {
    "Authority": "non-authorizing",
    "Security": "provenance-bound",
    "Path": "path-safe",
    "Failure": "fail-closed",
    "Tests": "behavioral",
    "Documentation": "contract-aligned",
    "Delivery": "no-mistakes-owned",
}
actions = {
    "Authority": "retain-owner",
    "Security": "retain-boundary",
    "Path": "retain-validation",
    "Failure": "retain-refusal",
    "Tests": "retain-regression",
    "Documentation": "retain-contract",
    "Delivery": "retain-no-mistakes",
}
def record(surface, path, digest, change_digest, line_hex):
    reference = path + ":2"
    binding = hashlib.sha256((surface.lower() + "|" + reference + "|" + digest + "|" + change_digest + "|" + line_hex + "|" + behaviors[surface] + "|" + actions[surface] + "\n").encode()).hexdigest()
    return f"{surface}: reviewed; surface={surface.lower()}; files={path}; evidence={reference} sha256={digest} change-sha256={change_digest} line-hex={line_hex} hunk={reference}; consequence=anchor={reference} sha256={digest} change-sha256={change_digest} line-hex={line_hex} behavior={behaviors[surface]} binding={binding}; fix=anchor={reference} sha256={digest} change-sha256={change_digest} line-hex={line_hex} action={actions[surface]} binding={binding}"
text = report.read_text(encoding="utf-8")
for surface in behaviors:
    text = re.sub(rf"(?m)^{surface}: .*", record(surface, "bin/fm-pr-check.sh", small_digest, small_change_digest, small_line_hex), text, count=1)
text = re.sub(r"(?m)^Authority: .*", record("Authority", "fixture.txt", fixture_digest, fixture_change_digest, fixture_line_hex), text, count=1)
report.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/113 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted unrelated evidence for a small diff"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "unrelated small-diff evidence left a runnable poll"
  pass "PR-ready path binds small-diff evidence to applicable surfaces"
}

test_pr_ready_rejects_multiple_lines_from_one_hunk() {
  local dir report second_digest second_line_hex change_digest rc
  dir=$(make_case same-hunk-evidence)
  git -C "$dir/wt" reset --hard -q main
  printf '%s\n' 'first changed line' 'second changed line' >> "$dir/wt/bin/fm-pr-check.sh"
  for fixture_file in \
    bin/fm-pr-lib.sh bin/fm-pr-self-review-check.sh bin/fm-operational-input.sh \
    tests/fm-pr-check-security.test.sh .agents/skills/firstmate-pr-self-review/SKILL.md \
    bin/fm-pr-create.sh; do
    printf '%s\n' 'changed surface' >> "$dir/wt/$fixture_file"
  done
  git -C "$dir/wt" add bin tests .agents
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm same-hunk
  write_self_review_report "$dir/home" task-a
  report="$dir/home/data/task-a/pr-self-review.md"
  second_digest=$(printf '%s\n' 'second changed line' | fm_pr_sha256_stream)
  second_line_hex=$(printf '%s' 'second changed line' | od -An -tx1 | tr -d ' \n')
  change_digest=$(surface_change_digest_for_file "$dir" bin/fm-pr-check.sh)
  python3 - "$report" "$second_digest" "$second_line_hex" "$change_digest" <<'PY'
import hashlib
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
digest, line_hex, change_digest = sys.argv[2:5]
binding = hashlib.sha256(("security|bin/fm-pr-check.sh:3|" + digest + "|" + change_digest + "|" + line_hex + "|provenance-bound|retain-boundary\n").encode()).hexdigest()
record = "Security: reviewed; surface=security; files=bin/fm-pr-check.sh; evidence=bin/fm-pr-check.sh:3 sha256=" + digest + " change-sha256=" + change_digest + " line-hex=" + line_hex + " hunk=bin/fm-pr-check.sh:3; consequence=anchor=bin/fm-pr-check.sh:3 sha256=" + digest + " change-sha256=" + change_digest + " line-hex=" + line_hex + " behavior=provenance-bound binding=" + binding + "; fix=anchor=bin/fm-pr-check.sh:3 sha256=" + digest + " change-sha256=" + change_digest + " line-hex=" + line_hex + " action=retain-boundary binding=" + binding
report.write_text(re.sub(r"(?m)^Security: .*", record, report.read_text(encoding="utf-8"), count=1), encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/116 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted two evidence lines from one diff hunk"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "same-hunk evidence left a runnable poll"
  pass "PR-ready path requires distinct diff hunks, not merely distinct line references"
}

test_pr_ready_requires_unaffected_scope_for_unrelated_surface_evidence() {
  local dir report fixture_digest fixture_change_digest fixture_line_hex rc
  dir=$(make_case unrelated-surface-evidence)
  git -C "$dir/wt" reset --hard -q main
  printf '%s\n' 'changed fixture' >> "$dir/wt/fixture.txt"
  git -C "$dir/wt" add fixture.txt
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm unrelated-surface
  write_self_review_report "$dir/home" task-a
  report="$dir/home/data/task-a/pr-self-review.md"
  fixture_digest=$(self_review_line_digest "$dir" fixture.txt)
  fixture_change_digest=$(surface_change_digest_for_file "$dir" fixture.txt)
  fixture_line_hex=$(self_review_line_hex "$dir" fixture.txt)
  python3 - "$report" "$fixture_digest" "$fixture_change_digest" "$fixture_line_hex" <<'PY'
import hashlib
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
digest, change_digest, line_hex = sys.argv[2:5]
behaviors = {
    "Authority": "non-authorizing",
    "Security": "provenance-bound",
    "Path": "path-safe",
    "Failure": "fail-closed",
    "Tests": "behavioral",
    "Documentation": "contract-aligned",
    "Delivery": "no-mistakes-owned",
}
actions = {
    "Authority": "retain-owner",
    "Security": "retain-boundary",
    "Path": "retain-validation",
    "Failure": "retain-refusal",
    "Tests": "retain-regression",
    "Documentation": "retain-contract",
    "Delivery": "retain-no-mistakes",
}
changed_files = re.search(r"(?m)^Changed files: ([0-9a-f]{64})$", report.read_text(encoding="utf-8")).group(1)
def binding(surface):
    return hashlib.sha256((surface.lower() + "|fixture.txt:2|" + digest + "|" + change_digest + "|" + line_hex + "|" + behaviors[surface] + "|" + actions[surface] + "\n").encode()).hexdigest()
def record(surface):
    ref = "fixture.txt:2"
    value = binding(surface)
    return f"{surface}: reviewed; surface={surface.lower()}; files=fixture.txt; evidence={ref} sha256={digest} change-sha256={change_digest} line-hex={line_hex} hunk={ref}; consequence=anchor={ref} sha256={digest} change-sha256={change_digest} line-hex={line_hex} behavior={behaviors[surface]} binding={value}; fix=anchor={ref} sha256={digest} change-sha256={change_digest} line-hex={line_hex} action={actions[surface]} binding={value}"
def unaffected(surface):
    value = hashlib.sha256((surface.lower() + "|unaffected|fixture.txt|" + changed_files + "|" + behaviors[surface] + "|" + actions[surface] + "\n").encode()).hexdigest()
    return f"{surface}: reviewed; surface={surface.lower()}; scope=unaffected; files=fixture.txt; rationale=no applicable changed {surface.lower()} surface; binding={value}"
text = report.read_text(encoding="utf-8")
for surface in behaviors:
    text = re.sub(rf"(?m)^{surface}: .*", record(surface), text, count=1)
report.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/114 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted reused evidence for an unrelated one-file diff"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "reused unrelated evidence left a runnable poll"
  python3 - "$report" <<'PY'
import hashlib
import pathlib
import re

report = pathlib.Path(__import__("sys").argv[1])
text = report.read_text(encoding="utf-8")
changed_files = re.search(r"(?m)^Changed files: ([0-9a-f]{64})$", text).group(1)
behavior = "non-authorizing"
action = "retain-owner"
binding = hashlib.sha256(("authority|unaffected|bin/fm-pr-check.sh|" + changed_files + "|" + behavior + "|" + action + "\n").encode()).hexdigest()
record = "Authority: reviewed; surface=authority; scope=unaffected; files=bin/fm-pr-check.sh; rationale=no applicable changed authority surface; binding=" + binding
report.write_text(re.sub(r"(?m)^Authority: .*", record, text, count=1), encoding="utf-8")
PY
  chmod 0600 "$report"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/114 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "PR-ready path accepted an unaffected file outside the target diff"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "unrelated unaffected evidence left a runnable poll"
  fm_write_meta "$dir/home/state/task-a.meta" \
    "window=firstmate:fm-task-a" "worktree=$dir/wt" 'project=x' \
    'review_base_ref=main' "review_base_sha=$(git -C "$dir/wt" rev-parse main)" \
    'kind=ship' 'mode=no-mistakes'
  python3 - "$report" <<'PY'
import hashlib
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
text = report.read_text(encoding="utf-8")
changed_files = re.search(r"(?m)^Changed files: ([0-9a-f]{64})$", text).group(1)
behaviors = {
    "Authority": ("non-authorizing", "retain-owner"),
    "Security": ("provenance-bound", "retain-boundary"),
    "Path": ("path-safe", "retain-validation"),
    "Failure": ("fail-closed", "retain-refusal"),
    "Tests": ("behavioral", "retain-regression"),
    "Documentation": ("contract-aligned", "retain-contract"),
    "Delivery": ("no-mistakes-owned", "retain-no-mistakes"),
}
def record(surface):
    behavior, action = behaviors[surface]
    value = hashlib.sha256((surface.lower() + "|unaffected|fixture.txt|" + changed_files + "|" + behavior + "|" + action + "\n").encode()).hexdigest()
    return f"{surface}: reviewed; surface={surface.lower()}; scope=unaffected; files=fixture.txt; rationale=no applicable changed {surface.lower()} surface; binding={value}"
for surface in behaviors:
    text = re.sub(rf"(?m)^{surface}: .*", record(surface), text, count=1)
report.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
  run_check_entry "$dir" task-a https://github.com/o/r/pull/115 >/dev/null \
    || fail "PR-ready path rejected an explicit unaffected-surface rationale"
  pass "PR-ready path requires explicit scope for unrelated surfaces"
}

make_large_diff_case() {  # <name> <changed-path-count>: N deleted paths outside every owner class plus one new AGENTS.md
  local name=$1 count=$2 dir i
  dir=$(make_case "$name")
  git -C "$dir/wt" checkout -q main
  mkdir -p "$dir/wt/apps/large" "$dir/wt/keep"
  i=0
  while [ "$i" -lt "$count" ]; do
    printf 'fixture %s\n' "$i" > "$dir/wt/apps/large/case-$i.json"
    i=$((i + 1))
  done
  printf 'kept\n' > "$dir/wt/keep/unchanged.txt"
  git -C "$dir/wt" add apps keep
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm large-base
  git -C "$dir/wt" checkout -q -B fm/task-a
  git -C "$dir/wt" rm -rq apps
  printf '%s\n' 'fixture' '# shared authority and delivery instructions' > "$dir/wt/AGENTS.md"
  git -C "$dir/wt" add AGENTS.md
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm large-change
  printf '%s\n' "$dir"
}

write_large_diff_surface_report() {  # <dir> <comma-separated tests-surface files>
  local dir=$1 tests_files=$2 report changed_digest first_file agents_digest agents_hex agents_change
  write_task_meta "$dir"
  report="$dir/home/data/task-a/pr-self-review.md"
  changed_digest=$(sed -n 's/^Changed files: //p' "$report")
  first_file=${tests_files%%,*}
  agents_digest=$(self_review_line_digest "$dir" AGENTS.md)
  agents_hex=$(self_review_line_hex "$dir" AGENTS.md)
  agents_change=$(surface_change_digest_for_file "$dir" AGENTS.md)
  python3 - "$report" \
    "$(surface_review_single_record_at_line Authority authority AGENTS.md 2 "$agents_digest" "$agents_hex" "$agents_change")" \
    "$(surface_unaffected_record_for_file Security security "$first_file" "$changed_digest")" \
    "$(surface_unaffected_record_for_file Path path "$first_file" "$changed_digest")" \
    "$(surface_unaffected_record_for_file Failure failure "$first_file" "$changed_digest")" \
    "$(surface_unaffected_record_for_file Tests tests "$tests_files" "$changed_digest")" \
    "$(surface_review_single_record_at_line Documentation documentation AGENTS.md 2 "$agents_digest" "$agents_hex" "$agents_change")" \
    "$(surface_review_single_record_at_line Delivery delivery AGENTS.md 2 "$agents_digest" "$agents_hex" "$agents_change")" <<'PY'
import pathlib
import re
import sys

report = pathlib.Path(sys.argv[1])
records = dict(zip(
    ("Authority", "Security", "Path", "Failure", "Tests", "Documentation", "Delivery"),
    sys.argv[2:9],
))
text = report.read_text(encoding="utf-8")
for surface, record in records.items():
    text = re.sub(rf"(?m)^{surface}: .*", lambda _m, record=record: record, text, count=1)
report.write_text(text, encoding="utf-8")
PY
  chmod 0600 "$report"
}

large_diff_tests_files() {  # <dir>: every changed path except AGENTS.md, comma-separated
  git -C "$1/wt" diff --name-only main HEAD | grep -vx AGENTS.md | paste -sd, -
}

run_large_diff_check() {  # <dir> [<shim-dir>]: the real checker, optionally with a counting shim first on PATH
  local dir=$1 shim=${2-}
  FM_HOME="$dir/home" PATH="${shim:+$shim:}$PATH" "$SELF_REVIEW_CHECK" task-a no-mistakes
}

test_pr_ready_large_diff_is_linear_and_keeps_refusals() {
  local dir count shim od_calls files without_last variant
  count=100
  dir=$(make_large_diff_case large-diff "$count")
  files=$(large_diff_tests_files "$dir")
  write_large_diff_surface_report "$dir" "$files"
  # A counting od shim measures the work without a wall-clock threshold: the checker used to
  # re-decode and re-encode every listed path once per changed path (quadratic spawns).
  shim="$dir/shim"
  mkdir -p "$shim"
  cat > "$shim/od" <<SH
#!/bin/sh
printf x >> "\$FM_TEST_OD_COUNT"
exec $(command -v od) "\$@"
SH
  chmod +x "$shim/od"
  : > "$dir/od-count"
  FM_TEST_OD_COUNT="$dir/od-count" run_large_diff_check "$dir" "$shim" > "$dir/valid.out" 2> "$dir/valid.err" \
    || fail "large-diff self-review was rejected: $(cat "$dir/valid.err")"
  od_calls=$(wc -c < "$dir/od-count" | tr -d '[:space:]')
  [ "$od_calls" -le $((count * 6 + 100)) ] \
    || fail "large-diff validation ran od $od_calls times for $count changed paths (expected linear)"
  # Same diff, each refusal the validator must keep at scale.
  cp "$dir/home/data/task-a/pr-self-review.md" "$dir/valid-report.md"
  without_last=${files%,*}
  for variant in omitted-path unchanged-file-listed malformed-hex head-forged; do
    cp "$dir/valid-report.md" "$dir/home/data/task-a/pr-self-review.md"
    case "$variant" in
      omitted-path) write_large_diff_surface_report "$dir" "$without_last" ;;
      unchanged-file-listed) write_large_diff_surface_report "$dir" "$files,keep/unchanged.txt" ;;
      malformed-hex) write_large_diff_surface_report "$dir" "hex:abc,$files" ;;
      head-forged) sed -i.bak "s/^Head SHA: .*/Head SHA: $(printf '0%.0s' $(seq 1 40))/" "$dir/home/data/task-a/pr-self-review.md" && rm -f "$dir/home/data/task-a/pr-self-review.md.bak" ;;
    esac
    if run_large_diff_check "$dir" > "$dir/$variant.out" 2> "$dir/$variant.err"; then
      fail "large-diff validation accepted $variant"
    fi
    grep -qF 'durable findings-first self-review report is unavailable or invalid' "$dir/$variant.err" \
      || fail "$variant was refused outside the report validator: $(cat "$dir/$variant.err")"
  done
  cp "$dir/valid-report.md" "$dir/home/data/task-a/pr-self-review.md"
  run_large_diff_check "$dir" > /dev/null 2>&1 || fail "large-diff report no longer validates after refusal cases"
  pass "PR-ready validation does linear work on a large diff and keeps omitted, unchanged, malformed and forged refusals"
}

test_pr_ready_refuses_path_whose_encoding_od_squeezes() {
  local dir long_name
  long_name=$(printf 'a%.0s' $(seq 1 64)).json
  dir=$(make_large_diff_case squeezed-path 3)
  git -C "$dir/wt" checkout -q main
  mkdir -p "$dir/wt/apps/large"
  printf 'x\n' > "$dir/wt/apps/large/$long_name"
  git -C "$dir/wt" add apps
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm squeeze-base
  git -C "$dir/wt" checkout -q -B fm/task-a
  git -C "$dir/wt" rm -rq apps
  printf '%s\n' 'fixture' '# shared authority and delivery instructions' > "$dir/wt/AGENTS.md"
  git -C "$dir/wt" add AGENTS.md
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm squeeze-change
  write_large_diff_surface_report "$dir" "$(large_diff_tests_files "$dir")"
  if run_large_diff_check "$dir" > "$dir/squeeze.out" 2> "$dir/squeeze.err"; then
    fail "a changed path with a repeated 32-byte run was accepted"
  fi
  grep -qF 'durable findings-first self-review report is unavailable or invalid' "$dir/squeeze.err" \
    || fail "squeezed path was refused outside the report validator: $(cat "$dir/squeeze.err")"
  pass "PR-ready validation keeps refusing a changed path whose od encoding is squeezed (current behavior, unchanged)"
}

test_local_landing_refuses_advanced_default_after_review() {
  local dir fake_root base_head task_head advanced_head rc
  dir="$TMP_ROOT/local-landing-stale-base"
  fake_root="$dir/root"
  mkdir -p "$dir/home/state" "$dir/home/data/local-stale" "$dir/substrate" "$fake_root/bin"
  git init -q "$dir/project"
  git -C "$dir/project" config user.name fmtest
  git -C "$dir/project" config user.email fmtest@example.invalid
  printf '%s\n' initial > "$dir/project/README.md"
  git -C "$dir/project" add README.md
  git -C "$dir/project" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm initial
  git -C "$dir/project" branch -M main
  base_head=$(git -C "$dir/project" rev-parse HEAD)
  git -C "$dir/project" worktree add -q -b fm/local-stale "$dir/wt" main
  printf '%s\n' task > "$dir/wt/task.txt"
  git -C "$dir/wt" add task.txt
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm task
  task_head=$(git -C "$dir/wt" rev-parse HEAD)
  printf '%s\n' advanced > "$dir/project/advanced.txt"
  git -C "$dir/project" add advanced.txt
  git -C "$dir/project" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm advanced
  advanced_head=$(git -C "$dir/project" rev-parse HEAD)
  git -C "$dir/substrate" init -q
  git -C "$dir/substrate" config user.name fmtest
  git -C "$dir/substrate" config user.email fmtest@example.invalid
  printf '%s\n' substrate > "$dir/substrate/README.md"
  git -C "$dir/substrate" add README.md
  git -C "$dir/substrate" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm substrate
  printf '%s\n' "- Firstmate substrate root: \`$dir/substrate\`" \
    "Target-project approved base: ref=main; sha=$base_head" > "$dir/home/data/local-stale/brief.md"
  fm_write_meta "$dir/home/state/local-stale.meta" \
    "window=firstmate:fm-local-stale" "worktree=$dir/wt" "project=$dir/project" \
    'review_base_ref=main' "review_base_sha=$base_head" 'kind=ship' 'mode=local-only'
  cat > "$fake_root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$fake_root/bin/fm-pr-self-review-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fake_root/bin/fm-guard.sh" "$fake_root/bin/fm-pr-self-review-check.sh"
  set +e
  FM_ROOT_OVERRIDE="$fake_root" FM_HOME="$dir/home" "$ROOT/bin/fm-merge-local.sh" local-stale \
    > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "local landing accepted a default branch advanced after review"
  grep -q "advanced beyond the approved review base $base_head" "$dir/stderr" \
    || fail "stale local landing refusal did not name the approved review base"
  [ "$(git -C "$dir/project" rev-parse refs/heads/main)" = "$advanced_head" ] \
    || fail "stale local landing changed the advanced default branch"
  [ "$(git -C "$dir/project" rev-parse refs/heads/fm/local-stale)" = "$task_head" ] \
    || fail "stale local landing changed the reviewed task branch"
  pass "local-only landing refuses a moving default after the self-review snapshot"

  git -C "$dir/wt" merge --no-edit -q main
  report="$dir/home/data/local-stale/pr-self-review.md"
  printf '%s\n' stale > "$report"
  chmod 0600 "$report"
  FM_ROOT_OVERRIDE="$fake_root" FM_HOME="$dir/home" "$ROOT/bin/fm-merge-local.sh" local-stale --reconcile \
    > "$dir/reconcile.out" 2> "$dir/reconcile.err" \
    || fail "local-only reconciliation did not update the approved base"
  grep -q "reconciled local-stale to approved base main ($advanced_head)" "$dir/reconcile.out" \
    || fail "local-only reconciliation did not report the new exact base"
  grep -qxF "review_base_ref=main" "$dir/home/state/local-stale.meta" \
    || fail "local-only reconciliation did not retain the approved base ref"
  grep -qxF "review_base_sha=$advanced_head" "$dir/home/state/local-stale.meta" \
    || fail "local-only reconciliation did not persist the approved base SHA"
  grep -qxF "Target-project approved base: ref=main; sha=$advanced_head" "$dir/home/data/local-stale/brief.md" \
    || fail "local-only reconciliation did not update the brief contract"
  [ ! -e "$report" ] || fail "local-only reconciliation reused the stale self-review report"
  pass "local-only reconciliation updates the base contract and invalidates stale review evidence"
}

test_pr_check_rejects_local_only_remote_delivery() {
  local dir rc
  dir=$(make_case local-only-pr-ready)
  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' "worktree=$dir/wt" 'review_base_ref=main' \
    "review_base_sha=$(git -C "$dir/wt" rev-parse main)" 'kind=ship' 'mode=local-only'
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/117 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "local-only task entered remote PR-ready delivery"
  grep -qxF 'error: local-only tasks must use fm-merge-local.sh' "$dir/stderr" \
    || fail "local-only remote-delivery refusal was not explicit"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "local-only refusal published a PR poll"
  [ ! -s "$dir/gh.log" ] || fail "local-only refusal called the forge"
  pass "local-only tasks cannot enter remote PR-ready delivery"
}

test_direct_pr_creation_requires_self_review() {
  local dir rc report
  dir=$(make_case direct-pr-create)
  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' "worktree=$dir/wt" 'review_base_ref=main' \
    "review_base_sha=$(git -C "$dir/wt" rev-parse main)" 'kind=ship' 'mode=direct-PR'
  git -C "$dir/wt" checkout -q fm/task-a
  report="$dir/home/data/task-a/pr-self-review.md"
  rm -f "$report"
  set +e
  run_create_entry "$dir" task-a --title blocked > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct PR creation accepted a missing self-review report"
  [ ! -s "$dir/gh-axi.log" ] || fail "direct PR creation called gh-axi after validation refusal"
  write_self_review_report "$dir/home" task-a
  run_create_entry "$dir" task-a --title accepted >/dev/null \
    || fail "direct PR creation rejected a valid self-review report"
  grep -qxF "pr create --repo o/r --head fm/task-a --base main --title accepted" "$dir/gh-axi.log" \
    || fail "direct PR creation did not forward arguments after validation"
  set +e
  run_create_entry "$dir" task-a --base other --title rejected > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct PR creation accepted a base override"
  set +e
  run_create_entry "$dir" task-a --hostname forge.example --title rejected > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct PR creation accepted a hostname override"
  set +e
  run_create_entry "$dir" task-a --repo attacker/repo --title rejected > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct PR creation accepted a repository override"
  [ "$(wc -l < "$dir/gh-axi.log" | tr -d '[:space:]')" = 1 ] \
    || fail "direct PR creation invoked gh-axi after rejecting a repository override"
  pass "direct PR creation enforces self-review before gh-axi"
}

# shellcheck disable=SC2016 # Literal rejected URL bytes are parser test data.
INVALID_URLS=(
  'https://gitlab.com/single/-/merge_requests/1'
  'https://gitlab.com/g/p/-/merge_requests/0'
  'https://gitlab.com/g/p/-/merge_requests/01'
  'https://GitLab.com/g/p/-/merge_requests/1'
  'https://gitlab.com:443/g/p/-/merge_requests/1'
  'https://user@gitlab.com/g/p/-/merge_requests/1'
  'https://gitlab.com/g/p/-/merge_requests/1/'
  'https://gitlab.com/-/p/-/merge_requests/1'
  'https://gitlab.com/g/p.git/-/merge_requests/1'
  'https://gitlab.com/g/p.atom/-/merge_requests/1'
  'https://gitlab.com/g/p/-/merge_requests/1?x=1'
  'https://gitlab.com/g/p/-/merge_requests/1#note'
  'https://gitlab.com/g/p/-/issues/1'
  'https://gitlab.com//p/-/merge_requests/1'
  'https://.gitlab.com/g/p/-/merge_requests/1'
  'https://gitlab.com./g/p/-/merge_requests/1'
  'http://gitlab.com/g/p/-/merge_requests/1'
  'https://github.com/o/r/pull/1/'
  ' https://github.com/o/r/pull/1'
  'https://github.com/o/r/pull/1 '
  'https://github.com/o /r/pull/1'
  $'https://github.com/o/r/pull/1\t'
  $'https://github.com/o/r/pull/1\r'
  $'https://github.com/o/r/pull/1\nnext'
  $'https://github.com/o/r/pull/1\r\nnext'
  $'https://github.com/o/r/pull/1\001'
  $'https://github.com/o/r/pull/1\033'
  $'https://github.com/o/r/pull/1\177'
  'https://user@github.com/o/r/pull/1'
  'https://user:pass@github.com/o/r/pull/1'
  'https://github.com:443/o/r/pull/1'
  'https://github.com/o%2Fr/pull/1'
  'https://github.com/o/r%2Fz/pull/1'
  'https://github.com/o/r/pull/1%3Fq'
  'https://github.com/o/r/pull/1%23f'
  'https://github.com/o/r/pull/1%24x'
  'https://github.com/o/r/pull/1%28x%29'
  'https://github.com/o/r/pull/1%60x'
  'https://github.com/o/r/pull/1%0D'
  'https://github.com/o/r/pull/1%0A'
  'https://github.com/o/r/pull/1%252Fz'
  'https://github.com//r/pull/1'
  'https://github.com/o//pull/1'
  'https://github.com/o/r//1'
  'https://github.com/o/r/1'
  'https://github.com/o/r/pull/'
  'https://github.com/-owner/r/pull/1'
  'https://github.com/owner-/r/pull/1'
  'https://github.com/owner--name/r/pull/1'
  'https://github.com/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/r/pull/1'
  'https://github.com/o/./pull/1'
  'https://github.com/o/../pull/1'
  'https://github.com/o/r+z/pull/1'
  'https://github.com/o/r/pull/+1'
  'https://github.com/o/r/pull/0'
  'https://github.com/o/r/pull/-1'
  'https://github.com/o/r/pull/01'
  'https://github.com/o/r/pull/0x1'
  'https://github.com/o/r/pull/1e2'
  'https://github.com/o/r/pull/1.0'
  'https://github.com/o/r/issues/1'
  'https://github.com/o/r/x/pull/1'
  'https://github.com/o/r/pull/1/files'
  'https://github.com/o/r/pull/1?q=x'
  'https://github.com/o/r/pull/1#f'
  'https://github.com.evil/o/r/pull/1'
  'https://evilgithub.com/o/r/pull/1'
  'https://gıthub.com/o/r/pull/1'
  'https://xn--gthub-3va.com/o/r/pull/1'
  'http://github.com/o/r/pull/1'
  'ssh://github.com/o/r/pull/1'
  'git://github.com/o/r/pull/1'
  'file://github.com/o/r/pull/1'
  '//github.com/o/r/pull/1'
  'HTTPS://github.com/o/r/pull/1'
  'https://GitHub.com/o/r/pull/1'
  'https://github.com/o$/r/pull/1'
  'https://github.com/o(/r/pull/1'
  'https://github.com/o)/r/pull/1'
  'https://github.com/o`/r/pull/1'
  'https://github.com/o/r`/pull/1'
  'https://github.com/o/r/pull/1`'
  "https://github.com/o/'r'/pull/1"
  'https://github.com/o/"r"/pull/1'
  'https://github.com/o/'\''"r"'\''/pull/1'
  "https://github.com/o/r/pull/1'"
  'https://github.com/o/r/pull/1"'
)

# shellcheck disable=SC2016 # Literal shell syntax is task-ID test data.
INVALID_IDS=(
  '../escape'
  'a/b'
  '.'
  '..'
  '.task'
  'task a'
  $'task\ta'
  $'task\na'
  'task*'
  "task'a"
  'task"a'
  'task;a'
  'task$a'
)

# shellcheck disable=SC2016 # Literal shell syntax is task-ID test data.
UNSAFE_LIFECYCLE_IDS=(
  '../escape'
  'a/b'
  '.'
  '..'
  '.task'
  'task a'
  $'task\ta'
  $'task\na'
  'task*'
  "task'a"
  'task"a'
  'task;a'
  'task$a'
)

test_parser_matrix() {
  local id row url owner repo number
  while IFS='|' read -r url owner repo number; do
    [ -n "$url" ] || continue
    fm_pr_url_parse "$url" || fail "parser rejected canonical URL"
    [ "$FM_PR_URL" = "$url" ] || fail "parser changed canonical URL"
    [ "$FM_PR_OWNER" = "$owner" ] || fail "parser returned wrong owner"
    [ "$FM_PR_REPO" = "$repo" ] || fail "parser returned wrong repository"
    [ "$FM_PR_NUMBER" = "$number" ] || fail "parser returned wrong PR number"
  done <<'EOF'
https://github.com/a/b/pull/1|a|b|1
https://github.com/my-org/repo/pull/42|my-org|repo|42
https://github.com/Owner/repo-name_with.parts/pull/123456|Owner|repo-name_with.parts|123456
EOF
  while IFS='|' read -r url host path number; do
    [ -n "$url" ] || continue
    fm_pr_url_parse "$url" || fail "parser rejected a canonical merge request URL"
    [ "$FM_PR_PROVIDER" = gitlab ] || fail "parser did not tag a merge request URL as gitlab"
    [ "$FM_PR_URL" = "$url" ] || fail "parser changed a canonical merge request URL"
    [ "$FM_PR_HOST" = "$host" ] || fail "parser returned wrong GitLab host"
    [ "$FM_PR_PATH" = "$path" ] || fail "parser returned wrong GitLab project path"
    [ "$FM_PR_NUMBER" = "$number" ] || fail "parser returned wrong merge request number"
    [ -z "$FM_PR_OWNER" ] && [ -z "$FM_PR_REPO" ] \
      || fail "parser set GitHub owner/repository for a merge request URL"
  done <<'EOF'
https://gitlab.com/group/project/-/merge_requests/1|gitlab.com|group/project|1
https://gitlab.com/group/sub/deep/project/-/merge_requests/42|gitlab.com|group/sub/deep/project|42
https://gitlab.example.co.uk/g/p/-/merge_requests/7|gitlab.example.co.uk|g/p|7
https://code.internal/team/tools/ci-runner/-/merge_requests/123456|code.internal|team/tools/ci-runner|123456
EOF
  fm_pr_url_parse https://github.com/a/b/pull/1 || fail "parser rejected canonical URL"
  [ "$FM_PR_PROVIDER" = github ] || fail "parser did not tag a pull request URL as github"
  [ "$FM_PR_HOST" = github.com ] || fail "parser returned wrong GitHub host"
  [ "$FM_PR_PATH" = a/b ] || fail "parser returned wrong GitHub project path"
  for row in "${INVALID_URLS[@]}"; do
    ! fm_pr_url_parse "$row" || fail "parser accepted a rejected raw-byte URL class"
  done
  for id in -task task- task--a Task-a task_a task.a; do
    fm_pr_task_id_valid "$id" || fail "task ID validator rejected a safe lifecycle-compatible slug"
  done
  fm_task_id_creation_valid _noncanonical \
    || fail "creation validator rejected a task ID after its reserved namespace moved"
  id=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  fm_pr_task_id_valid "$id" || fail "operational validator rejected a path-safe legacy task ID"
  ! fm_task_id_creation_valid "$id" || fail "creation validator accepted an overlong task ID"
  pass "raw-byte parser accepts canonical URLs and rejects the complete adversarial matrix"
}

test_invalid_entrypoints_have_zero_side_effects() {
  local dir before after value rc
  dir=$(make_case invalid-entrypoints)
  write_task_meta "$dir"
  printf 'existing-check\n' > "$dir/home/state/task-a.check.sh"
  printf 'existing-data\n' > "$dir/home/state/task-a.pr-poll"
  chmod 0600 "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll"

  for value in "${INVALID_URLS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_check_entry "$dir" task-a "$value" > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "direct entrypoint accepted invalid URL"
    [ "$(cat "$dir/stderr")" = 'error: invalid PR check request' ] || fail "direct invalid URL diagnostic was not fixed"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "direct invalid URL changed prior state"
  done

  for value in "${INVALID_IDS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_check_entry "$dir" "$value" https://github.com/o/r/pull/1 > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "direct entrypoint accepted invalid task ID"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "invalid task ID changed state or traversed a path"
  done

  for value in "${INVALID_URLS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_merge_entry "$dir" task-a "$value" > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "merge entrypoint accepted invalid URL"
    [ "$(cat "$dir/stderr")" = 'error: invalid PR merge request' ] || fail "merge invalid URL diagnostic was not fixed"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "merge invalid URL changed prior state"
  done

  for value in "${INVALID_IDS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    run_merge_entry "$dir" "$value" https://github.com/o/r/pull/1 > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "merge entrypoint accepted invalid task ID"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "merge invalid task ID changed state"
  done

  for value in "${UNSAFE_LIFECYCLE_IDS[@]}"; do
    before=$(state_snapshot "$dir/home/state")
    set +e
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/root" FM_TEST_GUARD_LOG="$dir/guard.log" \
      "$TEARDOWN" "$value" --force > "$dir/stdout" 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "teardown accepted invalid task ID"
    [ "$(cat "$dir/stderr")" = 'error: invalid teardown request' ] \
      || fail "teardown invalid task ID diagnostic was not fixed"
    after=$(state_snapshot "$dir/home/state")
    [ "$after" = "$before" ] || fail "teardown invalid task ID changed state"
  done

  set +e
  run_check_entry "$dir" > /dev/null 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct entrypoint accepted zero arguments"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/1 extra > /dev/null 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "direct entrypoint accepted extra arguments"
  set +e
  run_merge_entry "$dir" > /dev/null 2> "$dir/stderr"; rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "merge entrypoint accepted zero arguments"

  [ ! -s "$dir/gh.log" ] || fail "invalid direct or merge data called gh"
  [ ! -s "$dir/gh-axi.log" ] || fail "invalid direct or merge data called gh-axi"
  [ ! -s "$dir/guard.log" ] || fail "invalid direct or merge data called the guard"
  [ ! -e "$TMP_ROOT/escape.check.sh" ] || fail "task traversal wrote outside state"
  pass "PR and teardown entrypoints reject invalid arguments before every side effect"
}

test_valid_recording_and_merge_derivation() {
  local dir expected sidecar count rc
  dir=$(make_case valid-recording)
  git -C "$dir/wt" remote set-url origin https://github.com/my-org/repo_name.with-dots.git
  write_task_meta "$dir"
  expected=$(git -C "$dir/wt" rev-parse HEAD)
  FM_TEST_GH_HEAD=$expected run_check_entry "$dir" task-a https://github.com/my-org/repo_name.with-dots/pull/37 \
    > "$dir/stdout" 2> "$dir/stderr" || fail "valid direct check failed"

  grep -qxF 'pr=https://github.com/my-org/repo_name.with-dots/pull/37' "$dir/home/state/task-a.meta" \
    || fail "canonical pr metadata was not exact"
  grep -qxF "pr_head=$expected" "$dir/home/state/task-a.meta" || fail "PR head metadata was not exact"
  cmp -s "$POLL" "$dir/home/state/task-a.check.sh" || fail "published check was not byte-for-byte static"
  [ "$(file_mode "$dir/home/state/task-a.check.sh")" = 600 ] || fail "published check mode was not 0600"
  [ "$(file_mode "$dir/home/state/task-a.pr-poll")" = 600 ] || fail "published sidecar mode was not 0600"
  [ "$(file_mode "$dir/home/state/task-a.pr-poll-registration")" = 600 ] \
    || fail "published registration mode was not 0600"
  [ "$(fm_pr_file_link_count "$dir/home/state/task-a.check.sh")" = 1 ] \
    && [ "$(fm_pr_file_link_count "$dir/home/state/task-a.pr-poll")" = 1 ] \
    && [ "$(fm_pr_file_link_count "$dir/home/state/task-a.pr-poll-registration")" = 1 ] \
    || fail "published poll artifacts were not single-link files"
  fm_pr_poll_artifacts_valid "$dir/home/state" task-a "$POLL" \
    || fail "published poll provenance or metadata binding was invalid"
  sidecar=$(cat "$dir/home/state/task-a.pr-poll")
  [ "$sidecar" = $'github\nhttps://github.com/my-org/repo_name.with-dots/pull/37\ngithub.com\nmy-org/repo_name.with-dots\n37' ] \
    || fail "published sidecar bytes were not exact"

  FM_TEST_GH_HEAD=$expected run_check_entry "$dir" task-a https://github.com/my-org/repo_name.with-dots/pull/37 \
    >/dev/null 2>/dev/null || fail "valid duplicate check failed"
  count=$(grep -c '^pr=' "$dir/home/state/task-a.meta")
  [ "$count" -eq 1 ] || fail "duplicate pr metadata was appended"
  count=$(grep -c '^pr_head=' "$dir/home/state/task-a.meta")
  [ "$count" -eq 1 ] || fail "duplicate pr_head metadata was appended"

  : > "$dir/gh-axi.log"
  run_merge_entry "$dir" task-a https://github.com/my-org/repo_name.with-dots/pull/37 -- --merge \
    >/dev/null 2>/dev/null || fail "valid merge wrapper failed"
  grep -qxF 'pr merge 37 --repo my-org/repo_name.with-dots --merge' "$dir/gh-axi.log" \
    || fail "merge wrapper did not preserve repository derivation and method"
  # A merge this home performed leaves its own durable outcome, so the poll's
  # confirmation is no longer the first the captain hears of it. Acknowledge that
  # record before the watcher cycle below, which is what still retires the poll.
  assert_grep 'https://github.com/my-org/repo_name.with-dots/pull/37' "$dir/home/state/.wake-queue" \
    "a merge this home performed left no durable outcome"
  ack_watcher_cycle "$dir/home/state" || fail "merge outcome acknowledgement failed"
  # With the merge already reported, the poll's own detection is a duplicate the
  # watcher absorbs, so this cycle needs its own reason to end.
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/merged-watch.out" 2> "$dir/merged-watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "guarded merge poll retirement failed: $(cat "$dir/merged-watch.err")"
  assert_poll_absent "$dir/home/state" task-a
  assert_no_grep "merged-task-a" "$dir/home/state/.wake-queue" \
    "the drained self-merge outcome was republished by its poll"
  grep -qxF 'pr=https://github.com/my-org/repo_name.with-dots/pull/37' "$dir/home/state/task-a.meta" \
    || fail "guarded merge retirement removed pr metadata"
  grep -qxF "pr_head=$expected" "$dir/home/state/task-a.meta" \
    || fail "guarded merge retirement removed pr_head metadata"

  dir=$(make_case newline-head)
  write_task_meta "$dir"
  set +e
  FM_TEST_GH_HEAD=$'0123456789abcdef0123456789abcdef01234567\nwindow=unexpected' \
    run_check_entry "$dir" task-a https://github.com/o/r/pull/2 >/dev/null 2>/dev/null
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "check accepted a malformed forge head"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "malformed forge head armed a poll"
  assert_no_grep 'pr_head=' "$dir/home/state/task-a.meta" "multiline PR head reached metadata"
  assert_no_grep 'window=unexpected' "$dir/home/state/task-a.meta" "newline metadata key was injected"

  dir=$(make_case lifecycle-compatible-id)
  write_task_meta "$dir" Task_A.1
  run_merge_entry "$dir" Task_A.1 https://github.com/o/r/pull/3 \
    > "$dir/stdout" 2> "$dir/stderr" \
    || fail "safe lifecycle-compatible task ID could not use the PR merge flow: stderr=$(cat "$dir/stderr") stdout=$(cat "$dir/stdout")"
  fm_pr_poll_artifacts_valid "$dir/home/state" Task_A.1 "$POLL" \
    || fail "safe lifecycle-compatible task ID did not publish an authenticated poll"
  rm -rf "$dir/wt"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod 0700 "$dir/fakebin/tmux"
  touch "$dir/home/state/.last-watcher-beat"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_SUBSTRATE_ROOT_OVERRIDE="$ROOT" PATH="$dir/fakebin:$BASE_PATH" \
    "$TEARDOWN" Task_A.1 --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
    || fail "safe lifecycle-compatible task ID could not be torn down"
  [ ! -e "$dir/home/state/Task_A.1.meta" ] \
    || fail "safe lifecycle-compatible task teardown retained metadata"

  for id in _noncanonical aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; do
    dir=$(make_case "legacy-teardown-${id:0:12}")
    fm_write_meta "$dir/home/state/$id.meta" \
      "window=firstmate:fm-$id" \
      "endpoint_task_id=$id" \
      "worktree=$dir/wt" \
      "project=$dir/project" \
      'review_base_ref=main' \
      "review_base_sha=$(git -C "$dir/wt" rev-parse main)" \
      'kind=ship' \
      'mode=local-only'
    cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    chmod 0700 "$dir/fakebin/tmux"
    touch "$dir/home/state/.last-watcher-beat"
    mkdir "$dir/home/state/$id.check.sh"
    set +e
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_SUBSTRATE_ROOT_OVERRIDE="$dir/substrate" PATH="$dir/fakebin:$BASE_PATH" \
      "$TEARDOWN" "$id" --force > "$dir/unsafe-teardown.out" 2> "$dir/unsafe-teardown.err"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "legacy task teardown accepted an unsafe direct artifact"
    [ -e "$dir/home/state/$id.meta" ] \
      || fail "legacy task teardown mutated lifecycle state before artifact refusal"
    [ -d "$dir/home/state/$id.check.sh" ] \
      || fail "legacy task teardown changed the unsafe direct artifact"
    rmdir "$dir/home/state/$id.check.sh"
    FM_HOME="$dir/home" "$ROOT/bin/fm-x-link.sh" "$id" req-legacy \
      --carry-count 0 --carry-ts 1700000000 --carry-platform x --carry-max 280 \
      > "$dir/x-link.out" 2> "$dir/x-link.err" \
      || fail "path-safe legacy task ID could not link an X request"
    run_merge_entry "$dir" "$id" https://github.com/o/r/pull/4 \
      > "$dir/merge.out" 2> "$dir/merge.err" \
      || fail "path-safe legacy task ID could not use the PR merge flow"
    fm_pr_poll_artifacts_valid "$dir/home/state" "$id" "$POLL" \
      || fail "path-safe legacy task ID did not publish an authenticated poll"
    rm -rf "$dir/wt"
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$dir/fakebin:$BASE_PATH" \
      "$TEARDOWN" "$id" --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
      || fail "legacy path-safe task ID could not be torn down"
    [ ! -e "$dir/home/state/$id.meta" ] || fail "legacy task teardown retained metadata"
  done
  pass "valid direct and merge flows record exact metadata and reject multiline head metadata"
}

run_watcher_bounded() {
  local home=$1 fakebin=$2 check_interval=${FM_TEST_CHECK_INTERVAL:-0} watch_root=${FM_TEST_WATCH_ROOT:-$ROOT}
  shift 2
  perl -e 'my $pid=fork; die unless defined $pid; if (!$pid) { exec @ARGV } local $SIG{ALRM}=sub { kill "TERM", $pid; waitpid $pid, 0; exit 124 }; alarm 10; waitpid $pid, 0; alarm 0; exit($? >> 8)' \
    env FM_HOME="$home" FM_ROOT_OVERRIDE="$watch_root" FM_CHECK_INTERVAL="$check_interval" FM_CHECK_TIMEOUT=1 \
      FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 PATH="$fakebin:$BASE_PATH" "$WATCH" "$@"
}

test_rejected_metacharacter_bytes_are_inert() {
  local dir family rc before after
  dir=$(make_case rejected-metacharacters)
  write_task_meta "$dir"
  write_poll_meta "$dir/home/state" safe-check https://github.com/o/r/pull/99
  families=(
    'https://github.com/o$/r/pull/1'
    'https://github.com/o(/r/pull/1'
    'https://github.com/o)/r/pull/1'
    'https://github.com/o`/r/pull/1'
  )
  for family in "${families[@]}"; do
    rm -f "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll"
    set +e
    run_check_entry "$dir" task-a "$family" > /dev/null 2> "$dir/stderr"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "rejected metacharacter byte was accepted"
    [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "rejected input left a runnable task check"
    [ ! -e "$dir/home/state/task-a.pr-poll" ] || fail "rejected input left a sidecar"
    fm_pr_poll_prepare "$dir/home/state" safe-check github https://github.com/o/r/pull/99 github.com o/r 99 "$POLL" \
      || fail "could not prepare bounded watcher poll"
    fm_pr_poll_publish_prepared || fail "could not publish bounded watcher poll"

    set +e
    FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through the authenticated poll"
    rm -f "$dir/home/state/.last-check"
  done

  FM_TEST_GH_STATE=OPEN run_check_entry "$dir" task-a https://github.com/o/r/pull/1 >/dev/null 2>/dev/null \
    || fail "could not seed a prior valid static poll"
  before=$(state_snapshot "$dir/home/state")
  set +e
  run_check_entry "$dir" task-a "${families[0]}" >/dev/null 2>/dev/null
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "rejected replacement was accepted"
  after=$(state_snapshot "$dir/home/state")
  [ "$after" = "$before" ] || fail "rejected replacement changed a prior valid static poll"
  pass "rejected metacharacter bytes remain inert at generation and watcher time"
}

make_poll_fixture() {
  local dir=$1
  cp "$POLL" "$dir/home/state/task-a.check.sh"
  printf '%s\n%s\n%s\n%s\n%s\n' \
    github https://github.com/o/r/pull/1 github.com o/r 1 > "$dir/home/state/task-a.pr-poll"
  chmod 0600 "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll"
}

run_poll() {
  local dir=$1
  FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    PATH="$dir/fakebin:$BASE_PATH" \
    bash "$dir/home/state/task-a.check.sh"
}

test_static_poll_contract() {
  local dir state out rc
  dir=$(make_case poll-contract)
  make_poll_fixture "$dir"

  for state in OPEN CLOSED EMPTY MALFORMED; do
    case "$state" in
      EMPTY) value= ;;
      MALFORMED) value='not-a-state' ;;
      *) value=$state ;;
    esac
    out=$(FM_TEST_GH_STATE="$value" run_poll "$dir")
    [ -z "$out" ] || fail "static poll emitted for non-merged state"
  done
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ "$out" = merged ] || fail "static poll did not emit exactly one merged line"
  out=$(FM_TEST_GH_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted after gh failure"

  mv "$dir/home/state/task-a.pr-poll" "$dir/home/state/task-a.pr-poll.missing"
  out=$(run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with missing sidecar"
  mv "$dir/home/state/task-a.pr-poll.missing" "$dir/home/state/task-a.pr-poll"
  printf '%s\n%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/1 github.com o/r 1 extra > "$dir/home/state/task-a.pr-poll"
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with multiline sidecar"
  printf '%s\n%s\n%s\n%s\n%s\n' github https://github.com/o/r/pull/1x github.com o/r 1x > "$dir/home/state/task-a.pr-poll"
  out=$(FM_TEST_GH_STATE=MERGED run_poll "$dir")
  [ -z "$out" ] || fail "static poll emitted with malformed numeric data"

  make_poll_fixture "$dir"
  set +e
  out=$(FM_STATE_OVERRIDE="$dir/home/state" FM_CHECK_TIMEOUT=1 FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_SLEEP=3 PATH="$dir/fakebin:$BASE_PATH" \
    bash -c '. "$1"; run_check "$2"' bash "$WATCH" "$dir/home/state/task-a.check.sh")
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "watcher run_check timeout wrapper failed"
  [ -z "$out" ] || fail "timed-out static poll emitted output"

  write_poll_meta "$dir/home/state" task-a https://github.com/o/r/pull/1
  fm_pr_poll_prepare "$dir/home/state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
    || fail "could not prepare authenticated watcher poll"
  fm_pr_poll_publish_prepared || fail "could not publish authenticated watcher poll"
  rm -f "$dir/home/state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "watcher did not surface merged poll"
  [ "$(grep -c '^check: .*: merged$' "$dir/watch.out")" -eq 1 ] || fail "watcher did not convert merged output into exactly one wake"
  pass "static poll is silent except for one merged line and remains watcher-bounded"
}

test_atomic_interruption_leaves_no_partial_artifact() {
  local dir rc
  dir=$(make_case interrupted-write)
  write_task_meta "$dir"
  cat > "$dir/fakebin/cp" <<SH
#!/usr/bin/env bash
'$REAL_CP' "\$@" || exit 1
kill -TERM "\$PPID"
exit 0
SH
  chmod +x "$dir/fakebin/cp"

  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/1 > "$dir/stdout" 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "interrupted publication unexpectedly succeeded"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "interrupted publication left a runnable check"
  [ ! -e "$dir/home/state/task-a.pr-poll" ] || fail "interrupted publication left a sidecar"
  [ ! -e "$dir/home/state/task-a.pr-poll-registration" ] \
    || fail "interrupted publication left a registration"
  ! find "$dir/home/state" -name '.fm-pr-poll-*' -print | grep . >/dev/null \
    || fail "interrupted publication left temporary files"
  assert_no_grep 'pr=' "$dir/home/state/task-a.meta" "interrupted preparation changed metadata"
  pass "interrupted atomic preparation cleans private temporaries and publishes nothing"
}

test_concurrent_watcher_sees_only_complete_publication() {
  local n dir direct_pid rc i
  n=1
  while [ "$n" -le 3 ]; do
    dir=$(make_case "concurrent-$n")
    write_task_meta "$dir"
    cat > "$dir/fakebin/cp" <<SH
#!/usr/bin/env bash
'$REAL_CP' "\$@" || exit 1
sleep 0.3
SH
    chmod +x "$dir/fakebin/cp"

    run_check_entry "$dir" task-a https://github.com/o/r/pull/1 > "$dir/direct.out" 2> "$dir/direct.err" &
    direct_pid=$!
    i=0
    while [ "$i" -lt 500 ] && ! find "$dir/home/state" -name '.fm-pr-poll-check.*' -print | grep . >/dev/null; do
      sleep 0.01
      i=$((i + 1))
    done
    [ "$i" -lt 500 ] || fail "atomic publication did not reach staged check"

    set +e
    FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
    rc=$?
    set -e
    wait "$direct_pid" || fail "concurrent direct arming failed"
    [ "$rc" -eq 0 ] || fail "concurrent watcher did not complete"
    grep -q '^check: .*: merged$' "$dir/watch.out" || fail "concurrent watcher never saw complete poll"
    [ ! -s "$dir/watch.err" ] || fail "concurrent watcher observed a partial artifact error"
    if [ -e "$dir/home/state/task-a.check.sh" ]; then
      cmp -s "$POLL" "$dir/home/state/task-a.check.sh" || fail "concurrent publication check bytes changed"
      [ "$(file_mode "$dir/home/state/task-a.check.sh")" = 600 ] || fail "concurrent check mode was not private"
      [ "$(file_mode "$dir/home/state/task-a.pr-poll")" = 600 ] || fail "concurrent sidecar mode was not private"
      [ "$(file_mode "$dir/home/state/task-a.pr-poll-registration")" = 600 ] \
        || fail "concurrent registration mode was not private"
      fm_pr_poll_artifacts_valid "$dir/home/state" task-a "$POLL" \
        || fail "concurrent publication did not leave canonical provenance"
    else
      assert_poll_absent "$dir/home/state" task-a
    fi
    n=$((n + 1))
  done
  pass "concurrent watchers observe only complete private poll publications"
}

test_poll_publication_refuses_unsafe_destinations() {
  local artifact kind dir state destination
  for artifact in task-a.pr-poll task-a.pr-poll-registration task-a.check.sh; do
    for kind in regular dangling directory; do
      dir=$(make_case "poll-path-${artifact//./-}-$kind")
      state="$dir/home/state"
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
        || fail "could not stage poll symlink refusal fixture"
      destination="$state/$artifact"
      make_private_symlink "$dir" "$destination" "$kind"
      if fm_pr_poll_publish_prepared; then
        fail "poll publication accepted a private destination symlink"
      fi
      fm_pr_poll_cleanup
      assert_private_symlink_unchanged "$destination"
      [ ! -e "$state/task-a.pr-poll" ] || [ "$artifact" = task-a.pr-poll ] \
        || fail "check destination refusal published the sidecar"
    done

    dir=$(make_case "poll-path-${artifact//./-}-direct-directory")
    state="$dir/home/state"
    fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
      || fail "could not stage poll directory refusal fixture"
    destination="$state/$artifact"
    mkdir "$destination"
    if fm_pr_poll_publish_prepared; then
      fail "poll publication accepted a directory destination"
    fi
    fm_pr_poll_cleanup
    [ -d "$destination" ] || fail "poll publication replaced a directory destination"
    [ -z "$(find "$destination" -mindepth 1 -maxdepth 1 -print)" ] \
      || fail "poll publication wrote inside a directory destination"
  done
  pass "poll publication paths refuse symlinks and directories"
}

test_live_artifact_single_link_and_privacy_validation() {
  local artifact dir state alias rc
  for artifact in check.sh pr-poll pr-poll-registration; do
    dir=$(make_case "single-link-live-${artifact//./-}")
    state="$dir/home/state"
    write_task_meta "$dir"
    run_check_entry "$dir" task-a https://github.com/o/r/pull/10 >/dev/null 2>/dev/null \
      || fail "could not publish $artifact hard-link fixture"
    fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
      || fail "$artifact fixture was not initially authenticated"
    alias="$dir/$artifact.alias"
    ln "$state/task-a.$artifact" "$alias"
    if [ "$artifact" = pr-poll ]; then
      printf '%s\n%s\n%s\n%s\n' https://github.com/o/r/pull/11 o r 11 > "$alias"
    fi
    ! fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
      || fail "$artifact hard link remained authenticated"
    [ -e "$alias" ] || fail "$artifact hard-link refusal removed the external alias"
  done

  dir=$(make_case single-link-custom-check-registration)
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "custom-ready\\n"\n' > "$state/custom.check.sh"
  chmod 0700 "$state/custom.check.sh"
  alias="$dir/custom-check.alias"
  ln "$state/custom.check.sh" "$alias"
  set +e
  FM_HOME="$dir/home" "$REGISTER" custom > "$dir/register.out" 2> "$dir/register.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "custom check registration accepted a hard-linked source"
  [ ! -e "$state/custom.check-trust" ] || fail "rejected hard-linked custom check received a trust record"
  rm -f "$alias"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null \
    || fail "could not register the custom check single-link fixture"
  ln "$state/custom.check.sh" "$alias"
  ! fm_custom_check_registered "$state" custom \
    || fail "registered custom check remained authenticated after source hard-linking"
  ! fm_custom_check_snapshot_prepare "$state" custom \
    || fail "watcher snapshot accepted a hard-linked custom check source"
  fm_custom_check_snapshot_cleanup
  rm -f "$alias"
  alias="$dir/custom-trust.alias"
  ln "$state/custom.check-trust" "$alias"
  ! fm_custom_check_registered "$state" custom \
    || fail "hard-linked custom check trust remained authenticated"
  ! fm_custom_check_snapshot_prepare "$state" custom \
    || fail "watcher snapshot accepted a hard-linked custom check trust record"
  fm_custom_check_snapshot_cleanup
  [ -e "$alias" ] || fail "custom-check hard-link refusal removed the external alias"

  dir=$(make_case private-custom-check-source)
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "custom-ready\\n"\n' > "$state/custom.check.sh"
  chmod 0755 "$state/custom.check.sh"
  set +e
  FM_HOME="$dir/home" "$REGISTER" custom > "$dir/register.out" 2> "$dir/register.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "custom check registration accepted a non-private source"
  [ ! -e "$state/custom.check-trust" ] || fail "non-private custom check received a trust record"
  chmod 0700 "$state/custom.check.sh"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null \
    || fail "could not register private custom check fixture"
  chmod 0755 "$state/custom.check.sh"
  ! fm_custom_check_registered "$state" custom \
    || fail "registered custom check remained authenticated after becoming non-private"
  ! fm_custom_check_snapshot_prepare "$state" custom \
    || fail "watcher snapshot accepted a non-private custom check source"
  fm_custom_check_snapshot_cleanup
  pass "live poll and custom-check artifacts require private single-link files"
}

install_final_publication_fault() {
  local dir=$1
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
last=${!#}
"${FM_TEST_REAL_MV:?}" "$@" || exit $?
[ "$last" = "${FM_TEST_FINAL_PATH:?}" ] || exit 0
case "${FM_TEST_FINAL_ACTION:?}" in
  type)
    rm -f -- "$last"
    ln -s "${FM_TEST_FAULT_LINK_TARGET:?}" "$last"
    ;;
  mode) "${FM_TEST_REAL_CHMOD:?}" 0644 "$last" ;;
  content) printf 'faulted final bytes\n' > "$last" ;;
  device) : > "${FM_TEST_FAULT_GATE:?}" ;;
  *) exit 2 ;;
esac
SH
  cat > "$dir/fakebin/stat" <<'SH'
#!/usr/bin/env bash
last=${!#}
if [ "$last" = "${FM_TEST_FINAL_PATH:-}" ] && [ -e "${FM_TEST_FAULT_GATE:-/nonexistent}" ]; then
  case " $* " in
    *" %d "*) printf '%s\n' 999999; exit 0 ;;
  esac
fi
exec "${FM_TEST_REAL_STAT:?}" "$@"
SH
  chmod +x "$dir/fakebin/mv" "$dir/fakebin/stat"
}

assert_no_final_poll() {
  local state=$1
  [ ! -e "$state/task-a.check.sh" ] && [ ! -L "$state/task-a.check.sh" ] \
    || fail "failed publication left a runnable check name"
  [ ! -e "$state/task-a.pr-poll" ] && [ ! -L "$state/task-a.pr-poll" ] \
    || fail "failed publication left a sidecar name"
  [ ! -e "$state/task-a.pr-poll-registration" ] && [ ! -L "$state/task-a.pr-poll-registration" ] \
    || fail "failed publication left a registration name"
}

test_postrename_poll_validation_revokes_and_retries() {
  local artifact action dir state destination link_target gate
  for artifact in data registration check; do
    for action in type mode device content; do
      dir=$(make_case "poll-final-$artifact-$action")
      state="$dir/home/state"
      write_poll_meta "$state" task-a https://github.com/o/r/pull/1
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/1 github.com o/r 1 "$POLL" \
        || fail "could not prepare prior poll"
      fm_pr_poll_publish_prepared || fail "could not publish prior poll"
      write_poll_meta "$state" task-a https://github.com/o/r/pull/2
      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/2 github.com o/r 2 "$POLL" \
        || fail "could not stage replacement poll"
      case "$artifact" in
        data) destination="$state/task-a.pr-poll" ;;
        registration) destination="$state/task-a.pr-poll-registration" ;;
        check) destination="$state/task-a.check.sh" ;;
      esac
      link_target="$dir/external-sentinel"
      gate="$dir/device-fault"
      printf 'external sentinel\n' > "$link_target"
      chmod 0644 "$link_target"
      install_final_publication_fault "$dir"
      if FM_TEST_FINAL_PATH="$destination" FM_TEST_FINAL_ACTION="$action" \
        FM_TEST_FAULT_LINK_TARGET="$link_target" FM_TEST_FAULT_GATE="$gate" \
        FM_TEST_REAL_MV="$REAL_MV" FM_TEST_REAL_STAT="$REAL_STAT" FM_TEST_REAL_CHMOD="$REAL_CHMOD" \
        PATH="$dir/fakebin:$BASE_PATH" fm_pr_poll_publish_prepared; then
        fail "post-rename $artifact $action fault was reported as success"
      fi
      fm_pr_poll_cleanup
      assert_no_final_poll "$state"
      [ "$(cat "$link_target")" = 'external sentinel' ] || fail "poll type fault changed an external target"
      [ "$(file_mode "$link_target")" = 644 ] || fail "poll type fault changed an external target mode"

      fm_pr_poll_prepare "$state" task-a github https://github.com/o/r/pull/2 github.com o/r 2 "$POLL" \
        || fail "could not prepare poll retry"
      PATH="$BASE_PATH" fm_pr_poll_publish_prepared || fail "poll retry did not recover after final validation fault"
      fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "poll retry did not publish a valid pair"
    done
  done
  pass "post-rename poll validation faults revoke both names and allow a clean retry"
}

test_bootstrap_leaves_unauthenticated_checks() {
  local dir state
  dir=$(make_case bootstrap-no-legacy-rewrite)
  state="$dir/home/state"
  fm_write_meta "$state/task-a.meta" \
    'window=fm-task-a' \
    'pr=https://github.com/o/r/pull/11'
  printf 'legacy bytes\n' > "$state/task-a.check.sh"
  chmod 0700 "$state/task-a.check.sh"

  mkdir -p "$dir/home/config"
  printf '%s\n' manual > "$dir/home/config/backlog-backend"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_BOOTSTRAP_NETWORK=skip \
    PATH="$dir/fakebin:$BASE_PATH" \
    "$ROOT/bin/fm-bootstrap.sh" > "$dir/bootstrap.out" 2> "$dir/bootstrap.err" \
    || fail "bootstrap failed after migration retirement"
  [ "$(cat "$state/task-a.check.sh")" = 'legacy bytes' ] \
    || fail "bootstrap rewrote an unauthenticated check after migration retirement"
  assert_no_grep 'PR_CHECK_MIGRATION' "$dir/bootstrap.out" \
    "bootstrap still emitted a retired migration diagnostic on stdout"
  assert_no_grep 'PR_CHECK_MIGRATION' "$dir/bootstrap.err" \
    "bootstrap still emitted a retired migration diagnostic on stderr"
  pass "bootstrap does not rewrite unauthenticated checks or emit retired migration diagnostics"
}

test_custom_snapshot_cleanup_on_signal() {
  local dir state child_pid_file pid child_pid i rc
  dir=$(make_case custom-snapshot-signal)
  state="$dir/home/state"
  child_pid_file="$dir/custom-child.pid"
  # shellcheck disable=SC2016  # The generated child expands $$ when it runs.
  printf '%s\n' '#!/usr/bin/env bash' 'trap "" TERM' \
    'printf "%s\n" "$$" > "$FM_TEST_CUSTOM_CHILD_PID"' 'while :; do sleep 1; done' \
    > "$state/custom.check.sh"
  chmod 0700 "$state/custom.check.sh"
  cat > "$dir/fakebin/timeout" <<'SH'
#!/usr/bin/env bash
shift
"$@" &
child=$!
trap 'kill -TERM "$child" 2>/dev/null; exit 124' TERM
wait "$child"
SH
  chmod 0700 "$dir/fakebin/timeout"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null \
    || fail "could not register signal cleanup custom check"

  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_POLL=0 FM_CHECK_INTERVAL=0 \
    FM_SIGNAL_GRACE=0 FM_TEST_CUSTOM_CHILD_PID="$child_pid_file" \
    PATH="$dir/fakebin:$BASE_PATH" "$WATCH" \
    > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ]; do
    [ -s "$child_pid_file" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.02
    i=$((i + 1))
  done
  [ -s "$child_pid_file" ] || fail "watcher did not start the custom check child"
  find "$state" -maxdepth 1 -name '.fm-custom-check.*' -print | grep . >/dev/null \
    || fail "watcher did not create the custom check snapshot"
  child_pid=$(cat "$child_pid_file")
  kill -TERM "$pid" 2>/dev/null || fail "could not signal watcher during custom check"
  i=0
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.02
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "signaled watcher did not exit promptly"
  fi
  rc=0
  wait "$pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "signaled watcher exited successfully"
  ! kill -0 "$child_pid" 2>/dev/null || fail "signaled watcher left the custom check child running"
  ! find "$state" -maxdepth 1 -name '.fm-custom-check.*' -print | grep . >/dev/null \
    || fail "signaled watcher left a private custom check snapshot"
  ! find "$state" -maxdepth 1 -name '.fm-check-output.*' -print | grep . >/dev/null \
    || fail "signaled watcher left a private check output file"
  [ ! -e "$state/.watch.lock/pid" ] || fail "signaled watcher left its singleton lock"
  pass "watcher signals promptly stop custom checks and clean private state"
}

test_returned_custom_check_descendants_are_drained() {
  local backend dir state fakebin ready direct_done child_pid_file sentinel watcher_pid child_pid i rc alive force_fallback
  for backend in installed-timeout fallback-timeout; do
    dir=$(make_case "returned-custom-descendant-$backend")
    state="$dir/home/state"
    fakebin="$dir/fakebin"
    ready="$dir/descendant-ready"
    direct_done="$dir/direct-check-done"
    child_pid_file="$dir/descendant.pid"
    sentinel="$dir/descendant-sentinel"
    cat > "$state/custom.check.sh" <<'SH'
#!/usr/bin/env bash
perl -e '$SIG{TERM}="IGNORE"; open my $ready, ">", $ENV{FM_TEST_DESCENDANT_READY} or die $!; print {$ready} "ready\n"; close $ready; select undef, undef, undef, 4; open my $sentinel, ">", $ENV{FM_TEST_DESCENDANT_SENTINEL} or die $!; print {$sentinel} "late\n"; close $sentinel; select undef, undef, undef, 1' &
printf '%s\n' "$!" > "$FM_TEST_DESCENDANT_PID"
while [ ! -s "$FM_TEST_DESCENDANT_READY" ]; do sleep 0.01; done
: > "$FM_TEST_DIRECT_DONE"
SH
    chmod 0700 "$state/custom.check.sh"
    FM_HOME="$dir/home" "$REGISTER" custom >/dev/null \
      || fail "could not register $backend returned-descendant check"
    if [ "$backend" = installed-timeout ]; then
      cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env bash
shift
exec "$@"
SH
      chmod 0700 "$fakebin/timeout"
      force_fallback=0
    else
      rm -f "$fakebin/timeout" "$fakebin/gtimeout"
      force_fallback=1
    fi

    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_POLL=0.1 FM_CHECK_INTERVAL=999999 \
      FM_CHECK_TIMEOUT=10 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 \
      FM_CHECK_FORCE_FALLBACK="$force_fallback" FM_TEST_DESCENDANT_READY="$ready" \
      FM_TEST_DESCENDANT_SENTINEL="$sentinel" FM_TEST_DESCENDANT_PID="$child_pid_file" \
      FM_TEST_DIRECT_DONE="$direct_done" PATH="$fakebin:$BASE_PATH" "$WATCH" \
      > "$dir/watch.out" 2> "$dir/watch.err" &
    watcher_pid=$!
    i=0
    while [ "$i" -lt 200 ]; do
      [ -s "$ready" ] && [ -s "$child_pid_file" ] && [ -e "$direct_done" ] \
        && [ -e "$state/.last-check" ] && break
      kill -0 "$watcher_pid" 2>/dev/null || break
      sleep 0.02
      i=$((i + 1))
    done
    [ -s "$ready" ] && [ -s "$child_pid_file" ] && [ -e "$direct_done" ] \
      && [ -e "$state/.last-check" ] \
      || fail "$backend watcher did not complete the direct custom check"
    child_pid=$(cat "$child_pid_file")
    kill -TERM "$watcher_pid" 2>/dev/null || fail "could not stop $backend watcher"
    i=0
    while process_is_live_non_zombie "$watcher_pid" && [ "$i" -lt 150 ]; do
      sleep 0.02
      i=$((i + 1))
    done
    if process_is_live_non_zombie "$watcher_pid"; then
      kill -KILL "$watcher_pid" 2>/dev/null || true
      wait "$watcher_pid" 2>/dev/null || true
      kill -KILL "$child_pid" 2>/dev/null || true
      fail "$backend watcher did not stop after the direct check returned"
    fi
    rc=0
    wait "$watcher_pid" || rc=$?
    [ "$rc" -ne 0 ] || fail "$backend signaled watcher exited successfully"
    alive=0
    process_is_live_non_zombie "$child_pid" && alive=1
    [ "$alive" -eq 0 ] || kill -KILL "$child_pid" 2>/dev/null || true
    wait "$child_pid" 2>/dev/null || true
    [ "$alive" -eq 0 ] || fail "$backend watcher left a returned check descendant alive"
    [ ! -e "$sentinel" ] || fail "$backend returned check descendant reached its sentinel"
    ! find "$state" -maxdepth 1 -name '.fm-custom-check.*' -print | grep . >/dev/null \
      || fail "$backend watcher left a private custom check snapshot"
    ! find "$state" -maxdepth 1 -name '.fm-check-output.*' -print | grep . >/dev/null \
      || fail "$backend watcher left a private check output file"
    [ ! -e "$state/.watch.lock/pid" ] || fail "$backend watcher left its singleton lock"
  done
  pass "returned custom check descendants are drained on installed and fallback timeout paths"
}

test_teardown_removes_poll_artifacts() {
  local dir fakebin artifact counterpart rc
  dir=$(make_case teardown-cleanup)
  fakebin="$dir/fakebin"
  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' \
    'endpoint_task_id=task-a' \
    "worktree=$dir/missing-worktree" \
    "project=$dir/project" \
    'kind=ship' \
    'mode=local-only'
  printf 'check\n' > "$dir/home/state/task-a.check.sh"
  printf 'data\n' > "$dir/home/state/task-a.pr-poll"
  printf 'registration\n' > "$dir/home/state/task-a.pr-poll-registration"
  printf 'trust\n' > "$dir/home/state/task-a.check-trust"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  touch "$dir/home/state/.last-watcher-beat"

  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$BASE_PATH" \
    "$TEARDOWN" task-a --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
    || fail "teardown cleanup fixture failed"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "teardown left the runnable check"
  [ ! -e "$dir/home/state/task-a.pr-poll" ] || fail "teardown left the sidecar"
  [ ! -e "$dir/home/state/task-a.pr-poll-registration" ] || fail "teardown left the PR poll registration"
  [ ! -e "$dir/home/state/task-a.check-trust" ] || fail "teardown left the custom check registration"

  dir=$(make_case teardown-retirement-receipt)
  fakebin="$dir/fakebin"
  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' \
    'endpoint_task_id=task-a' \
    "worktree=$dir/missing-worktree" \
    "project=$dir/project" \
    'kind=ship' \
    'mode=local-only' \
    'pr=https://github.com/o/r/pull/18'
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/18
  fm_pr_poll_snapshot_capture "$dir/home/state" task-a "$POLL" \
    || fail "could not snapshot teardown receipt fixture"
  fm_pr_poll_retirement_publish "$dir/home/state" task-a "$POLL" merged \
    || fail "could not publish teardown receipt fixture"
  rm -f "$dir/home/state/task-a.check.sh"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/tmux"
  touch "$dir/home/state/.last-watcher-beat"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" PATH="$fakebin:$BASE_PATH" \
    "$TEARDOWN" task-a --force > "$dir/teardown.out" 2> "$dir/teardown.err" \
    || fail "teardown could not finish a valid crash-left retirement receipt"
  assert_poll_absent "$dir/home/state" task-a
  [ ! -e "$dir/home/state/task-a.meta" ] || fail "receipt-aware teardown left task metadata"

  for artifact in check.sh pr-poll; do
    dir=$(make_case "teardown-final-directory-${artifact//./-}")
    fakebin="$dir/fakebin"
    fm_write_meta "$dir/home/state/task-a.meta" \
      'window=firstmate:fm-task-a' \
      'endpoint_task_id=task-a' \
      "worktree=$dir/missing-worktree" \
      "project=$dir/project" \
      'kind=ship' \
      'mode=local-only'
    if [ "$artifact" = check.sh ]; then
      counterpart=pr-poll
    else
      counterpart=check.sh
    fi
    mkdir "$dir/home/state/task-a.$artifact"
    printf 'directory sentinel\n' > "$dir/home/state/task-a.$artifact/sentinel"
    printf 'counterpart sentinel\n' > "$dir/home/state/task-a.$counterpart"
    cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_TMUX_LOG:?}"
exit 0
SH
    chmod +x "$fakebin/tmux"
    touch "$dir/home/state/.last-watcher-beat"
    set +e
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_LOG="$dir/tmux.log" \
      PATH="$fakebin:$BASE_PATH" "$TEARDOWN" task-a --force \
      > "$dir/teardown.out" 2> "$dir/teardown.err"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "teardown accepted a directory-shaped $artifact"
    [ -e "$dir/home/state/task-a.meta" ] || fail "teardown removed metadata before $artifact refusal"
    [ "$(cat "$dir/home/state/task-a.$artifact/sentinel")" = 'directory sentinel' ] \
      || fail "teardown changed the directory-shaped $artifact"
    [ "$(cat "$dir/home/state/task-a.$counterpart")" = 'counterpart sentinel' ] \
      || fail "teardown removed the counterpart before $artifact refusal"
    grep -F 'kill-window' "$dir/tmux.log" >/dev/null 2>&1 \
      && fail "teardown killed the endpoint before $artifact refusal"
  done

  pass "teardown removes safe poll artifacts and refuses directory-shaped check files without traversal"
}

# The GitLab watch must follow a merge request exactly as the GitHub watch
# follows a pull request, on any instance, and must never turn an unreadable
# merge request into a merge. Its evidence against the public fixture project
# https://gitlab.com/KarotKris/gitlab-merge-watch-fixture is in
# docs/gitlab-merge-watch.md; this exercises the same paths hermetically.
test_gitlab_merge_watch() {
  local dir state out rc url value noglab entry bindir name
  dir=$(make_case gitlab-merge-watch)
  state="$dir/home/state"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare a GitLab poll"
  fm_pr_poll_publish_prepared || fail "could not publish a GitLab poll"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "published GitLab poll provenance or metadata binding was invalid"
  [ "$(cat "$state/task-a.pr-poll")" = "gitlab
$url
gitlab.example
group/subgroup/project
7" ] || fail "published GitLab sidecar bytes were not exact"

  # Only an exact merged state wakes firstmate. Every other reading, including
  # an unreadable merge request and a changed output format, stays silent.
  for value in opened closed locked '' not-a-state MERGED merged-but-not; do
    out=$(FM_TEST_GLAB_STATE="$value" run_poll "$dir")
    [ -z "$out" ] || fail "GitLab poll emitted for a non-merged state"
  done
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ "$out" = merged ] || fail "GitLab poll did not emit exactly one merged line"
  out=$(FM_TEST_GLAB_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted after a glab failure"

  # glab is addressed by project URL and merge request number, never by the
  # merge request URL, which the real CLI resolves through the current git
  # repository the watcher does not have.
  grep -qF -- "mr view 7 -R https://gitlab.example/group/subgroup/project" "$dir/glab.log" \
    || fail "GitLab poll did not address glab by project URL and merge request number"
  ! grep -qF -- "$url" "$dir/glab.log" \
    || fail "GitLab poll passed a merge request URL to glab"

  # An absent CLI must produce no wake rather than a false merge. The whole
  # search path is mirrored without glab, because a real glab anywhere on
  # PATH would make this prove nothing.
  noglab="$dir/noglab"
  mkdir -p "$noglab"
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=$(basename "$entry")
      [ "$name" = glab ] && continue
      [ -e "$noglab/$name" ] || ln -s "$entry" "$noglab/$name" 2>/dev/null
    done
  done <<EOF
$dir/fakebin
$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')
EOF
  ! PATH="$noglab" command -v glab >/dev/null 2>&1 \
    || fail "the glab-free search path still resolved glab"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    PATH="$noglab" \
    bash "$state/task-a.check.sh")
  [ -z "$out" ] || fail "GitLab poll emitted with glab absent from PATH"

  # A doctored sidecar cannot redirect the poll: the stored parts must rebuild
  # the stored URL exactly.
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" elsewhere.example group/subgroup/project 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted for a sidecar whose host was swapped"
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" gitlab.example group/subgroup/other 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted for a sidecar whose project was swapped"

  # Arming is where a missing CLI can still be reported, so it refuses there.
  git -C "$dir/wt" remote set-url origin https://gitlab.example/group/subgroup/project.git
  write_task_meta "$dir" task-b
  set +e
  out=$(FM_ROOT_OVERRIDE="$dir/root" FM_SUBSTRATE_ROOT_OVERRIDE="$dir/substrate" FM_HOME="$dir/home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$noglab" \
    "$PR_CHECK" task-b "$url" 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "arming a GitLab watch succeeded with glab absent"
  case "$out" in
    *"requires glab on PATH"*) ;;
    *) fail "arming a GitLab watch with glab absent did not report the missing CLI" ;;
  esac
  [ ! -e "$state/task-b.check.sh" ] || fail "refused GitLab arming left a poll armed"

  # The merge path addresses the forge the URL names, and never the other one.
  # This fixture's glab answers with the field output the poll reads, so the
  # merge's JSON read cannot be parsed, which must refuse rather than merge on a
  # state it could not read.
  write_task_meta "$dir" task-c
  : > "$dir/glab.log"
  # The merge path needs jq before it reads anything, so this case supplies it
  # and the refusal below is the unreadable state rather than a missing tool.
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  set +e
  FM_TEST_GLAB_HEAD=$(git -C "$dir/wt" rev-parse HEAD) \
    FM_TEST_GLAB_MERGE_UNREADABLE=1 run_merge_entry "$dir" task-c "$url" >/dev/null 2> "$dir/merge-c.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "merge wrapper merged a GitLab merge request it could not read"
  grep -qF 'could not read the GitLab merge request state before merging' "$dir/merge-c.err" \
    || { cat "$dir/merge-c.err" >&2; fail "merge wrapper refused for some reason other than the state it could not read"; }
  [ ! -s "$dir/gh-axi.log" ] || fail "merge wrapper reached the GitHub CLI for a GitLab URL"
  grep -qF "mr view 7 -R https://gitlab.example/group/subgroup/project" "$dir/glab.log" \
    || fail "merge wrapper did not read the merge request through glab at its own instance"
  ! grep -qF ' mr merge ' "$dir/glab.log" \
    || fail "merge wrapper merged despite an unreadable merge request state"

  pass "GitLab merge requests are followed on any instance and never wake falsely"
}

seed_canonical_poll() {
  local dir=$1 id=$2 url=$3 template=${4:-$POLL} state provider host path number
  state="$dir/home/state"
  fm_pr_url_parse "$url" || fail "retirement fixture URL was invalid"
  provider=$FM_PR_PROVIDER
  host=$FM_PR_HOST
  path=$FM_PR_PATH
  number=$FM_PR_NUMBER
  fm_pr_poll_prepare "$state" "$id" "$provider" "$url" "$host" "$path" "$number" "$template" \
    || fail "could not prepare retirement fixture"
  fm_pr_poll_publish_prepared || fail "could not publish retirement fixture"
}

add_stop_custom_check() {
  local dir=$1 state
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "stop-cycle\\n"\n' > "$state/z-stop.check.sh"
  chmod 0700 "$state/z-stop.check.sh"
  FM_HOME="$dir/home" "$REGISTER" z-stop >/dev/null \
    || fail "could not register stop-cycle custom check"
}

assert_poll_absent() {
  local state=$1 id=$2 suffix
  for suffix in check.sh pr-poll pr-poll-registration pr-poll-retirement; do
    [ ! -e "$state/$id.$suffix" ] && [ ! -L "$state/$id.$suffix" ] \
      || fail "retired poll left $id.$suffix"
  done
}

poll_artifact_snapshot() {
  local state=$1 id=$2 suffix path
  for suffix in check.sh pr-poll pr-poll-registration pr-poll-retirement meta; do
    path="$state/$id.$suffix"
    [ -e "$path" ] || [ -L "$path" ] || continue
    if [ -L "$path" ]; then
      printf 'link %s %s\n' "$suffix" "$(readlink "$path")"
    elif [ -f "$path" ]; then
      printf 'file %s %s ' "$suffix" "$(file_mode "$path")"
      shasum -a 256 "$path" | awk '{print $1}'
    else
      printf 'other %s\n' "$suffix"
    fi
  done
}

test_merged_poll_retires_once() {
  local dir state rc first second meta_before
  dir=$(make_case merged-retirement-once)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  meta_before=$(cat "$state/task-a.meta")
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged retirement watcher failed: $(cat "$dir/watch-1.err")"
  first=$(cat "$dir/watch-1.out")
  case "$first" in check:*task-a.check.sh:*merged) ;; *) fail "first merged notification was not preserved: $first" ;; esac
  ack_watcher_cycle "$state" || fail "first merged notification handling acknowledgement failed"
  assert_poll_absent "$state" task-a
  [ "$(cat "$state/task-a.meta")" = "$meta_before" ] || fail "merged retirement changed canonical metadata"

  rm -f "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "second watcher cycle failed: $(cat "$dir/watch-2.err")"
  second=$(cat "$dir/watch-2.out")
  case "$second" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "second cycle did not reach the control check: $second" ;; esac
  ! grep -F 'task-a.check.sh: merged' "$dir/watch-2.out" >/dev/null \
    || fail "retired merged poll executed a second time"
  ! grep "$(printf '\tcheck\ttask-a.check.sh\t')" "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "handled merged notification remained queued after acknowledgement"
  pass "validated merged polls notify once and retire before the next watcher cycle"
}

# A poll's own retirement state is scoped to ONE registration, so it cannot by
# itself catch a poll re-registered for a task whose merge was already
# surfaced (e.g. bin/fm-pr-check.sh re-armed after the fact). The per-task
# merge-notified marker (bin/fm-pr-lib.sh) is what stops that re-registration
# from producing a second main-blocking wake for the identical merge, while a
# genuinely first notification (test_merged_poll_retires_once above) still
# reaches main.
test_merged_poll_reregistration_after_notification_is_absorbed() {
  local dir state rc first
  dir=$(make_case merged-reregistration-absorbed)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "first merged watcher cycle failed: $(cat "$dir/watch-1.err")"
  first=$(cat "$dir/watch-1.out")
  case "$first" in check:*task-a.check.sh:*merged) ;; *) fail "first merge confirmation was not delivered: $first" ;; esac
  ack_watcher_cycle "$state" || fail "first merge confirmation acknowledgement failed"
  assert_poll_absent "$state" task-a
  [ -f "$state/task-a.pr-poll-merge-notified" ] || fail "the merge-notified marker was not recorded"

  # Re-registration: fm-pr-check.sh re-armed for a task whose PR is already
  # merged (a fresh check.sh/pr-poll/pr-poll-registration, a distinct
  # retirement identity from the one just retired).
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1
  rm -f "$state/.last-check"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "second watcher cycle failed: $(cat "$dir/watch-2.err")"
  case "$(cat "$dir/watch-2.out")" in
    check:*z-stop.check.sh:*stop-cycle) ;;
    *) fail "the re-registered duplicate did not fall through to the next check: $(cat "$dir/watch-2.out")" ;;
  esac
  ! grep -F 'task-a.check.sh: merged' "$dir/watch-2.out" >/dev/null \
    || fail "a repeat identical merged poll opened a main-blocking row: $(cat "$dir/watch-2.out")"
  ! grep "$(printf '\tcheck\ttask-a.check.sh\t')" "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "the absorbed duplicate merge notice was queued as a main-blocking row"
  assert_poll_absent "$state" task-a
  pass "a repeat identical merged poll for an already-notified task is absorbed, never queued as a main-blocking row"
}

# The captain merging a PR himself on the forge is the same outcome as a merge
# this home performed: bin/fm-merge-outcome-lib.sh carries both to the parent on
# the one reply channel, so no second watch path exists for the captain's case.
# The poll's own durable row still lands here, because the mate that owns the
# task still has to act on it.
seed_secondmate_home() {  # <dir> [<route>]
  local dir=$1 route=${2:-remote}
  printf '%s\n' mate-x > "$dir/home/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=%s\n' "$route" \
    > "$dir/home/.fm-secondmate-parent"
}

test_merged_poll_retries_a_failed_upward_report() {
  local dir state rc replies url
  url=https://github.com/o/r/pull/1
  dir=$(make_case merged-poll-upward-retry)
  state="$dir/home/state"
  replies="$state/parent-replies.status"
  printf '%s\n' mate-x > "$dir/home/.fm-secondmate-home"
  write_poll_meta "$state" task-a "$url"
  seed_canonical_poll "$dir" task-a "$url"
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "merged-poll-upward-retry: failed report did not keep the watcher loud"
  [ -f "$state/task-a.check.sh" ] \
    || fail "merged-poll-upward-retry: failed report retired its retry poll"
  [ ! -e "$state/task-a.pr-poll-merge-notified" ] \
    || fail "merged-poll-upward-retry: failed report was marked notified"
  [ ! -e "$replies" ] \
    || fail "merged-poll-upward-retry: failed report wrote a parent reply"

  printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' \
    > "$dir/home/.fm-secondmate-parent"
  rm -f "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged-poll-upward-retry: retry failed: $(cat "$dir/watch-2.err")"
  if [ ! -e "$replies" ]; then
    ack_watcher_cycle "$state" \
      || fail "merged-poll-upward-retry: recovery acknowledgement failed"
    rm -f "$state/.last-check"
    set +e
    FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
      > "$dir/watch-3.out" 2> "$dir/watch-3.err"
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "merged-poll-upward-retry: post-recovery retry failed: $(cat "$dir/watch-3.err")"
  fi
  assert_grep "done [key=merged-task-a]: merged task-a $url" "$replies" \
    "merged-poll-upward-retry: repaired binding did not receive the retry"
  assert_poll_absent "$state" task-a
  pass "a failed upward merge report keeps its poll armed for repair and retry"
}

test_self_merge_and_poll_publish_one_outcome() {
  local dir state replies url rc
  url=https://github.com/o/r/pull/1

  # Interleaving one: self publication commits before the poll observes the
  # merge, so the poll absorbs the committed identity without reporting again.
  dir=$(make_case merge-outcome-committed)
  state="$dir/home/state"
  replies="$state/parent-replies.status"
  seed_secondmate_home "$dir"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/seed.err" \
    || fail "merge-outcome-committed: could not arm merge poll"
  run_merge_entry "$dir" task-a "$url" >"$dir/merge.out" 2>"$dir/merge.err" \
    || fail "merge-outcome-committed: merge entrypoint failed: $(cat "$dir/merge.err")"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    >"$dir/watch.out" 2>"$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "merge-outcome-committed: watcher failed: $(cat "$dir/watch.err")"
  [ "$(grep -c -F "$url" "$replies")" -eq 1 ] \
    || fail "merge-outcome-committed: self and poll reports produced duplicate outcomes"
  assert_no_grep "check: $state/task-a.check.sh: merged" "$state/.wake-queue" \
    "merge-outcome-committed: absorbed poll published a second outcome"
  assert_poll_absent "$state" task-a

  # Interleaving two: self publication lands but its marker commit fails. After
  # that outcome is drained, the still-armed poll must publish it again rather
  # than treating the interrupted attempt as complete and going silent.
  dir=$(make_case merge-outcome-uncommitted)
  state="$dir/home/state"
  write_task_meta "$dir" task-a
  run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/seed.err" \
    || fail "merge-outcome-uncommitted: could not arm merge poll"
  cat >"$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *pr-poll-merge-notified*) exit 1 ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  set +e
  FM_TEST_REAL_MV="$REAL_MV" run_merge_entry "$dir" task-a "$url" \
    >"$dir/merge.out" 2>"$dir/merge.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "merge-outcome-uncommitted: landed merge was reported as failed"
  assert_grep "$url" "$state/.wake-queue" \
    "merge-outcome-uncommitted: interrupted publication emitted no outcome"
  [ ! -e "$state/task-a.pr-poll-merge-notified" ] \
    || fail "merge-outcome-uncommitted: failed marker commit was treated as complete"
  ack_watcher_cycle "$state" \
    || fail "merge-outcome-uncommitted: could not drain the first outcome"
  assert_no_grep "$url" "$state/.wake-queue" \
    "merge-outcome-uncommitted: first outcome remained queued after its drain"
  rm -f "$dir/fakebin/mv" "$state/.last-check"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" \
    >"$dir/watch.out" 2>"$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] \
    || fail "merge-outcome-uncommitted: poll retry failed: $(cat "$dir/watch.err")"
  case "$(cat "$dir/watch.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "merge-outcome-uncommitted: poll retry did not re-emit the outcome" ;;
  esac
  assert_grep "$url" "$state/.wake-queue" \
    "merge-outcome-uncommitted: drained outcome was not durably re-emitted"
  fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 1 \
    || fail "merge-outcome-uncommitted: successful retry did not commit the marker"
  assert_poll_absent "$state" task-a
  pass "staged self-merge and poll interleavings are never silent"
}

test_merged_poll_reports_upward_from_a_secondmate_home_once() {
  local dir state rc replies url
  url=https://github.com/o/r/pull/1
  dir=$(make_case merged-poll-upward)
  state="$dir/home/state"
  replies="$state/parent-replies.status"
  seed_secondmate_home "$dir"
  write_poll_meta "$state" task-a "$url"
  seed_canonical_poll "$dir" task-a "$url"
  add_stop_custom_check "$dir"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged-poll-upward: watcher failed: $(cat "$dir/watch-1.err")"
  case "$(cat "$dir/watch-1.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "merged-poll-upward: the poll's own row was lost: $(cat "$dir/watch-1.out")" ;;
  esac
  assert_grep "done [key=merged-task-a]: merged task-a $url" "$replies" \
    "merged-poll-upward: a merge this home did not perform was never reported upward"
  [ "$(grep -c -F "$url" "$replies")" -eq 1 ] \
    || fail "merged-poll-upward: one detected merge produced more than one upward line"
  ack_watcher_cycle "$state" || fail "merged-poll-upward: acknowledgement failed"

  # Re-registered for the same, already-reported merge: the absorbed duplicate
  # must not tell the parent a second time either.
  seed_canonical_poll "$dir" task-a "$url"
  rm -f "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged-poll-upward: second watcher cycle failed: $(cat "$dir/watch-2.err")"
  [ "$(grep -c -F "$url" "$replies")" -eq 1 ] \
    || fail "merged-poll-upward: an absorbed duplicate detection reported the merge again"
  pass "a merge detected by the poll is reported upward from a secondmate home exactly once"
}

test_different_merged_pr_for_same_task_is_not_absorbed() {
  local dir state rc
  dir=$(make_case different-merged-pr-not-absorbed)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/1
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/1

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "first merged watcher cycle failed: $(cat "$dir/watch-1.err")"
  case "$(cat "$dir/watch-1.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "first PR merge confirmation was not delivered: $(cat "$dir/watch-1.out")" ;;
  esac
  ack_watcher_cycle "$state" || fail "first PR merge confirmation acknowledgement failed"
  assert_poll_absent "$state" task-a

  write_poll_meta "$state" task-a https://github.com/o/r/pull/2
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/2
  rm -f "$state/.last-check"

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "different-PR watcher cycle failed: $(cat "$dir/watch-2.err")"
  case "$(cat "$dir/watch-2.out")" in
    check:*task-a.check.sh:*merged) ;;
    *) fail "a different PR merge was absorbed: $(cat "$dir/watch-2.out")" ;;
  esac
  grep -F "$(printf '\tcheck\tmerged-task-a-https://github.com/o/r/pull/2\t')" \
    "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "the different PR merge did not create a main-blocking wake row"
  fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 2 \
    || fail "the marker was not advanced to the different PR identity"
  ! fm_pr_poll_merge_already_notified "$state" task-a github github.com o/r 1 \
    || fail "the marker still matched the superseded PR identity"
  assert_poll_absent "$state" task-a
  pass "a different merged PR for the same task gets its own first notification"
}

test_persistent_secondmate_retirement_is_poll_only() {
  local dir state meta_before status_before registry_before endpoint_before rc
  dir=$(make_case merged-retirement-secondmate)
  state="$dir/home/state"
  fm_write_meta "$state/domain.meta" \
    'window=session:fm-domain' \
    "worktree=$dir/secondmate-home" \
    "project=$dir/project" \
    'kind=secondmate' \
    'mode=secondmate' \
    'backend=tmux' \
    "home=$dir/secondmate-home" \
    'pr=https://github.com/o/r/pull/2' \
    'pr_head=0123456789abcdef0123456789abcdef01234567'
  mkdir -p "$dir/secondmate-home"
  printf 'working: persistent endpoint remains healthy\n' > "$state/domain.status"
  printf -- '- domain | scope: test | home: %s\n' "$dir/secondmate-home" > "$dir/home/data/secondmates.md"
  printf 'endpoint-alive\n' > "$dir/endpoint-sentinel"
  meta_before=$(shasum -a 256 "$state/domain.meta")
  status_before=$(shasum -a 256 "$state/domain.status")
  registry_before=$(shasum -a 256 "$dir/home/data/secondmates.md")
  endpoint_before=$(shasum -a 256 "$dir/endpoint-sentinel")
  seed_canonical_poll "$dir" domain https://github.com/o/r/pull/2

  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "persistent secondmate merged watcher failed: $(cat "$dir/watch.err")"
  assert_poll_absent "$state" domain
  [ "$(shasum -a 256 "$state/domain.meta")" = "$meta_before" ] || fail "retirement changed secondmate metadata"
  [ "$(shasum -a 256 "$state/domain.status")" = "$status_before" ] || fail "retirement changed secondmate status"
  [ "$(shasum -a 256 "$dir/home/data/secondmates.md")" = "$registry_before" ] || fail "retirement changed secondmate registry"
  [ "$(shasum -a 256 "$dir/endpoint-sentinel")" = "$endpoint_before" ] || fail "retirement changed secondmate endpoint evidence"
  [ -d "$dir/secondmate-home" ] || fail "retirement removed the persistent secondmate home"
  pass "merged poll retirement preserves every persistent secondmate lifecycle artifact"
}

test_retirement_crash_recovery() {
  local dir state rc raw_count drain_count historical_poll

  dir=$(make_case retirement-after-queue)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/3
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/3
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append check "$2" "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state/task-a.check.sh" "check: $state/task-a.check.sh: merged" \
    || fail "could not seed post-queue crash"
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/recovery.out" 2> "$dir/recovery.err" \
    || fail "post-queue crash recovery wake failed: $(cat "$dir/recovery.err")"
  grep -F 'check: rearm-resurface' "$dir/recovery.out" >/dev/null \
    || fail "post-queue crash did not surface its durable recovery first"
  ack_watcher_cycle "$state" || fail "post-queue crash recovery acknowledgement failed"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "post-queue retry watcher failed: $(cat "$dir/watch.err")"
  assert_poll_absent "$state" task-a
  raw_count=$(grep -cF "$(printf '\tcheck\tmerged-task-a-https://github.com/o/r/pull/3\t')" \
    "$state/.wake-queue" || true)
  [ "$raw_count" -eq 1 ] || fail "post-queue retry did not publish exactly one new terminal row"
  FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" "$ROOT/bin/fm-wake-drain.sh" > "$dir/drain.out" 2>/dev/null
  drain_count=$(grep -cF "$(printf '\tcheck\tmerged-task-a-https://github.com/o/r/pull/3\t')" \
    "$dir/drain.out" || true)
  [ "$drain_count" -eq 1 ] || fail "same-key crash retry rows did not deduplicate at drain"

  dir=$(make_case retirement-after-receipt)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/4
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/4
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot receipt crash fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish crash receipt"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "receipt recovery watcher failed: $(cat "$dir/restart.err")"
  assert_poll_absent "$state" task-a
  ! grep -F 'task-a.check.sh: merged' "$dir/restart.out" >/dev/null || fail "receipt recovery duplicated the terminal wake"

  dir=$(make_case retirement-after-check-removal)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/5
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/5
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot partial removal fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish partial removal receipt"
  rm -f "$state/task-a.check.sh"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "post-check-removal restart failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "post-check-removal restart did not reach the control check" ;; esac
  assert_poll_absent "$state" task-a
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" || fail "completed retirement was not idempotent"

  dir=$(make_case retirement-after-registration-removal)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/5
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/5
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot sidecar-removal fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish sidecar-removal receipt"
  rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll-registration"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "post-registration-removal restart failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "post-registration-removal restart did not reach the control check" ;; esac
  assert_poll_absent "$state" task-a

  dir=$(make_case retirement-before-receipt-removal)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/5
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/5
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot receipt-only fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish receipt-only fixture"
  rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll-registration" "$state/task-a.pr-poll"
  add_stop_custom_check "$dir"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "receipt-only restart failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "receipt-only restart did not reach the control check" ;; esac
  assert_poll_absent "$state" task-a

  dir=$(make_case retirement-after-template-update)
  state="$dir/home/state"
  historical_poll="$dir/historical-fm-pr-poll.sh"
  cp "$POLL" "$historical_poll"
  printf '\n' >> "$historical_poll"
  chmod 0600 "$historical_poll"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/22
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/22 "$historical_poll"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1"; fm_wake_append check "$2" "$3"' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$state/task-a.check.sh" "check: $state/task-a.check.sh: merged" \
    || fail "could not seed pre-update terminal wake"
  fm_pr_poll_snapshot_capture "$state" task-a "$historical_poll" \
    || fail "could not snapshot pre-update retirement fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$historical_poll" merged \
    || fail "could not publish pre-update retirement receipt"
  add_stop_custom_check "$dir"
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/template-recovery.out" 2> "$dir/template-recovery.err" \
    || fail "template-update recovery wake failed: $(cat "$dir/template-recovery.err")"
  grep -F 'check: rearm-resurface' "$dir/template-recovery.out" >/dev/null \
    || fail "template-update recovery did not surface its durable wake first"
  ack_watcher_cycle "$state" || fail "template-update recovery acknowledgement failed"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/restart.out" 2> "$dir/restart.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "template-update recovery watcher failed: $(cat "$dir/restart.err")"
  case "$(cat "$dir/restart.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "template-update recovery did not reach the control check" ;; esac
  [ ! -s "$dir/gh.log" ] || fail "template-update migration rebuilt and queried the retired poll"
  ! grep "$(printf '\tcheck\ttask-a.check.sh\t')" "$state/.wake-queue" >/dev/null 2>&1 \
    || fail "template-update recovery left the handled terminal wake queued"
  assert_poll_absent "$state" task-a
  pass "queue, receipt, and every fixed-path removal crash point recover without loss or repeated execution"
}

test_external_merge_transition_retires_only_terminal_poll() {
  local dir state before rc label
  dir=$(make_case external-merge-transition)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/19
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/19
  add_stop_custom_check "$dir"
  before=$(poll_artifact_snapshot "$state" task-a)

  for label in open-green open-red closed-unmerged forge-error malformed; do
    rm -f "$state/.last-check"
    set +e
    case "$label" in
      open-green|open-red)
        FM_TEST_GH_STATE=OPEN run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
      closed-unmerged)
        FM_TEST_GH_STATE=CLOSED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
      forge-error)
        FM_TEST_GH_FAIL=1 run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
      malformed)
        FM_TEST_GH_STATE=NOT_A_FORGE_STATE run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/$label.out" 2> "$dir/$label.err"
        ;;
    esac
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || fail "$label watcher cycle failed: $(cat "$dir/$label.err")"
    case "$(cat "$dir/$label.out")" in check:*z-stop.check.sh:*stop-cycle) ;; *) fail "$label did not reach the control check" ;; esac
    [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "$label changed the armed poll"
    ack_watcher_cycle "$state" || fail "$label control wake acknowledgement failed"
  done

  rm -f "$state/z-stop.check.sh" "$state/z-stop.check-trust" "$state/.last-check"
  set +e
  FM_TEST_GH_STATE=MERGED run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/merged.out" 2> "$dir/merged.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "external merged transition failed: $(cat "$dir/merged.err")"
  case "$(cat "$dir/merged.out")" in check:*task-a.check.sh:*merged) ;; *) fail "external merge did not preserve its notification" ;; esac
  assert_poll_absent "$state" task-a
  pass "open/red, closed-unmerged, malformed, and forge errors remain armed until an exact merged transition"
}

test_retirement_refuses_replacement_and_nonterminal_results() {
  local dir state before rc replacement_check replacement_data replacement_registration replacement_meta
  local historical_poll current_poll
  dir=$(make_case retirement-replacement)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/6
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/6
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot replacement fixture"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/7
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/7
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged \
    && fail "stale terminal snapshot retired a replacement poll"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "snapshot mismatch changed replacement artifacts"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "replacement poll was not left canonical"

  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot nonterminal fixture"
  for result in OPEN CLOSED ERROR 'merged extra'; do
    fm_pr_poll_retirement_publish "$state" task-a "$POLL" "$result" \
      && fail "nonterminal result '$result' received retirement authority"
  done
  [ "$(state_snapshot "$state")" = "$before" ] || fail "nonterminal result changed canonical artifacts"

  printf '# tamper\n' >> "$state/task-a.check.sh"
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged \
    && fail "tampered check received a retirement receipt"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "tampered retirement attempt changed state"

  dir=$(make_case retirement-rearm-race)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/20
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/20
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot rearm-race fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish rearm-race receipt"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/21
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/21
  replacement_check=$(shasum -a 256 "$state/task-a.check.sh")
  replacement_data=$(shasum -a 256 "$state/task-a.pr-poll")
  replacement_registration=$(shasum -a 256 "$state/task-a.pr-poll-registration")
  replacement_meta=$(shasum -a 256 "$state/task-a.meta")
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" || fail "stale receipt did not yield to a canonical replacement"
  [ ! -e "$state/task-a.pr-poll-retirement" ] || fail "stale receipt survived canonical replacement recovery"
  [ "$(shasum -a 256 "$state/task-a.check.sh")" = "$replacement_check" ] || fail "stale receipt changed replacement check"
  [ "$(shasum -a 256 "$state/task-a.pr-poll")" = "$replacement_data" ] || fail "stale receipt changed replacement data"
  [ "$(shasum -a 256 "$state/task-a.pr-poll-registration")" = "$replacement_registration" ] || fail "stale receipt changed replacement registration"
  [ "$(shasum -a 256 "$state/task-a.meta")" = "$replacement_meta" ] || fail "stale receipt changed replacement metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "replacement poll lost canonical provenance"

  dir=$(make_case retirement-template-update-rearm-race)
  state="$dir/home/state"
  historical_poll="$dir/historical-fm-pr-poll.sh"
  current_poll="$dir/current-fm-pr-poll.sh"
  cp "$POLL" "$historical_poll"
  cp "$POLL" "$current_poll"
  printf '\n' >> "$current_poll"
  chmod 0600 "$historical_poll" "$current_poll"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/23
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/23 "$historical_poll"
  fm_pr_poll_snapshot_capture "$state" task-a "$historical_poll" \
    || fail "could not snapshot pre-update rearm fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$historical_poll" merged \
    || fail "could not publish pre-update rearm receipt"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/24
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/24 "$current_poll"
  replacement_check=$(shasum -a 256 "$state/task-a.check.sh")
  replacement_data=$(shasum -a 256 "$state/task-a.pr-poll")
  replacement_registration=$(shasum -a 256 "$state/task-a.pr-poll-registration")
  replacement_meta=$(shasum -a 256 "$state/task-a.meta")
  fm_pr_poll_retirement_recover_one "$state" task-a "$current_poll" \
    || fail "template update blocked stale receipt recovery"
  [ ! -e "$state/task-a.pr-poll-retirement" ] || fail "pre-update receipt survived canonical replacement recovery"
  [ "$(shasum -a 256 "$state/task-a.check.sh")" = "$replacement_check" ] || fail "pre-update receipt changed replacement check"
  [ "$(shasum -a 256 "$state/task-a.pr-poll")" = "$replacement_data" ] || fail "pre-update receipt changed replacement data"
  [ "$(shasum -a 256 "$state/task-a.pr-poll-registration")" = "$replacement_registration" ] || fail "pre-update receipt changed replacement registration"
  [ "$(shasum -a 256 "$state/task-a.meta")" = "$replacement_meta" ] || fail "pre-update receipt changed replacement metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$current_poll" || fail "updated replacement poll lost canonical provenance"

  dir=$(make_case custom-merged-not-retired)
  state="$dir/home/state"
  printf '#!/usr/bin/env bash\nprintf "merged\\n"\n' > "$state/custom.check.sh"
  chmod 0700 "$state/custom.check.sh"
  FM_HOME="$dir/home" "$REGISTER" custom >/dev/null || fail "could not register merged custom check"
  set +e
  run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/custom.out" 2> "$dir/custom.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "merged custom watcher failed: $(cat "$dir/custom.err")"
  [ -f "$state/custom.check.sh" ] && [ -f "$state/custom.check-trust" ] \
    || fail "custom merged output was retired as a PR poll"
  [ ! -e "$state/custom.pr-poll-retirement" ] || fail "custom check received a PR receipt"
  pass "replacement, nonterminal, tampered, and custom results receive no deletion authority"
}

test_retirement_queue_failure_and_receipt_tampering() {
  local dir state before rc external
  dir=$(make_case retirement-queue-failure)
  state="$dir/home/state"
  write_poll_meta "$state" task-a https://github.com/o/r/pull/8
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/8
  # Fail sequence publication without making the queue itself look non-empty:
  # a directory at .wake-queue would now (correctly) trigger re-arm recovery
  # before the poll runs, so it no longer exercises the terminal append path.
  mkdir "$state/.wake-queue.seq"
  before=$(poll_artifact_snapshot "$state" task-a)
  set +e
  FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GH_STATE=MERGED \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "watcher retired despite queue publication failure"
  [ -s "$dir/gh.log" ] || fail "queue failure fixture did not reach the authenticated poll"
  [ "$(poll_artifact_snapshot "$state" task-a)" = "$before" ] || fail "queue failure changed poll artifacts"
  [ ! -e "$state/task-a.pr-poll-retirement" ] || fail "queue failure published a receipt"

  dir=$(make_case retirement-receipt-tamper)
  state="$dir/home/state"
  write_task_meta "$dir"
  printf '%s\n' 'pr=https://github.com/o/r/pull/9' >> "$state/task-a.meta"
  seed_canonical_poll "$dir" task-a https://github.com/o/r/pull/9
  fm_pr_poll_snapshot_capture "$state" task-a "$POLL" || fail "could not snapshot receipt tamper fixture"
  fm_pr_poll_retirement_publish "$state" task-a "$POLL" merged || fail "could not publish receipt tamper fixture"
  printf 'extra\n' >> "$state/task-a.pr-poll-retirement"
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" \
    && fail "malformed receipt authorized poll deletion"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "malformed receipt changed poll state"
  set +e
  run_check_entry "$dir" task-a https://github.com/o/r/pull/10 > "$dir/rearm.out" 2> "$dir/rearm.err"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "rearm accepted an invalid pending retirement receipt"
  [ "$(cat "$dir/rearm.err")" = 'error: pending PR poll retirement could not be validated' ] \
    || fail "rearm did not report the invalid pending receipt"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "refused rearm changed poll state"

  rm -f "$state/task-a.pr-poll-retirement"
  external="$dir/external-receipt"
  printf 'external\n' > "$external"
  ln -s "$external" "$state/task-a.pr-poll-retirement"
  before=$(state_snapshot "$state")
  fm_pr_poll_retirement_recover_one "$state" task-a "$POLL" \
    && fail "receipt symlink authorized poll deletion"
  [ "$(state_snapshot "$state")" = "$before" ] || fail "receipt symlink changed poll state"
  [ "$(cat "$external")" = external ] || fail "receipt symlink target was changed"
  pass "queue failure and untrusted receipts preserve canonical poll evidence"
}

test_gitlab_merged_poll_retires() {
  local dir state url rc
  dir=$(make_case gitlab-merged-retirement)
  state="$dir/home/state"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/17
  write_poll_meta "$state" task-a "$url"
  seed_canonical_poll "$dir" task-a "$url"
  set +e
  FM_TEST_GLAB_STATE=merged run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err"
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "GitLab merged retirement watcher failed: $(cat "$dir/watch.err")"
  case "$(cat "$dir/watch.out")" in check:*task-a.check.sh:*merged) ;; *) fail "GitLab merged wake was missing" ;; esac
  assert_poll_absent "$state" task-a
  grep -qxF "pr=$url" "$state/task-a.meta" || fail "GitLab retirement removed canonical metadata"
  pass "GitHub and GitLab exact merged results share one retirement path"
}

make_frozen_case() {
  local dir
  dir=$(make_case "$1")
  git clone -q --bare "$dir/wt" "$dir/upstream.git"
  git -C "$dir/wt" -c "url.$dir/upstream.git.insteadOf=https://github.com/o/r.git" fetch -q origin || fail "could not seed origin refs"
  printf '%s\n' "$dir"
}

capture_frozen_refs() {
  local dir=$1 repo
  for repo in "$dir/upstream.git" "$dir/wt" "$dir/wt-b"; do
    [ -d "$repo" ] || continue
    printf '%s\n' "$repo"
    capture_all_refs "$repo" || return 1
  done
}

run_frozen_entry() {
  local entry=$1 dir=$2 before_refs after_refs rc=0
  shift 2
  before_refs=$(capture_frozen_refs "$dir") || fail "could not capture fixture refs"
  "run_${entry}_entry" "$dir" "$@" || rc=$?
  after_refs=$(capture_frozen_refs "$dir") || fail "could not recapture fixture refs"
  [ "$before_refs" = "$after_refs" ] || fail "$entry changed upstream or worktree refs"
  return "$rc"
}

test_pr_ready_survives_independent_advance_past_frozen_base() {
  local dir frozen advanced before_refs
  dir=$(make_frozen_case advance-past-frozen)
  write_task_meta "$dir"
  frozen=$(git -C "$dir/wt" rev-parse main)

  sed -i.bak 's/^review_base_ref=main$/review_base_ref=origin\/main/' "$dir/home/state/task-a.meta"
  sed -i.bak 's/^Base ref: main$/Base ref: origin\/main/' "$dir/home/data/task-a/pr-self-review.md"
  git clone -q --branch main "$dir/upstream.git" "$dir/other"
  printf 'independent change\n' > "$dir/other/independent.txt"
  git -C "$dir/other" add independent.txt
  git -C "$dir/other" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm independent-advance
  git -C "$dir/other" push -q origin main
  git -C "$dir/wt" -c "url.$dir/upstream.git.insteadOf=https://github.com/o/r.git" fetch -q origin main || fail "could not refresh origin/main"
  advanced=$(git -C "$dir/other" rev-parse HEAD)

  [ "$advanced" != "$frozen" ] || fail "fixture did not advance origin/main"
  [ "$(git -C "$dir/wt" rev-parse refs/remotes/origin/main)" = "$advanced" ] \
    || fail "fixture did not refresh the actual remote-tracking ref"
  [ "$(git -C "$dir/upstream.git" rev-parse main)" = "$advanced" ] \
    || fail "fixture did not push the independent advance"
  [ "$(git -C "$dir/wt" rev-parse main)" = "$frozen" ] \
    || fail "fixture unexpectedly advanced local main"

  before_refs=$(capture_all_refs "$dir/wt")
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/201 >/dev/null 2> "$dir/stderr" \
    || fail "an independently advanced default branch stranded an already-frozen self-review: $(cat "$dir/stderr")"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "surviving an independent advance did not arm a PR poll"
  [ "$(capture_all_refs "$dir/wt")" = "$before_refs" ] \
    || fail "a successful PR-ready check mutated a ref in the reviewed repository"
  grep -qxF "review_base_sha=$frozen" "$dir/home/state/task-a.meta" \
    || fail "the frozen review base was silently moved to the advanced tip"
  pass "a normally advancing default branch no longer strands an already-approved self-review"
}

test_pr_ready_binds_cached_remote_past_stale_local_branch() {
  local dir stale frozen entry rc
  dir=$(make_frozen_case stale-local-destination)
  stale=$(git -C "$dir/wt" rev-parse main)
  git clone -q --branch main "$dir/upstream.git" "$dir/other"
  printf 'independent advance\n' > "$dir/other/independent.txt"
  git -C "$dir/other" add independent.txt
  git -C "$dir/other" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm independent-advance
  git -C "$dir/other" push -q origin main
  git -C "$dir/wt" -c "url.$dir/upstream.git.insteadOf=https://github.com/o/r.git" fetch -q origin main \
    || fail "could not refresh the destination fixture"
  frozen=$(git -C "$dir/wt" rev-parse refs/remotes/origin/main)
  [ "$frozen" != "$stale" ] || fail "cached remote did not advance"
  [ "$(git -C "$dir/wt" rev-parse refs/heads/main)" = "$stale" ] || fail "local branch did not remain stale"
  git -C "$dir/wt" merge-base --is-ancestor "$stale" "$frozen" || fail "remote advance lost local history"
  git -C "$dir/wt" rebase -q --onto "$frozen" main fm/task-a || fail "could not prepare the reviewed branch"
  write_task_meta "$dir"
  sed -i.bak -e "s/^review_base_ref=main\$/review_base_ref=$frozen/" \
    -e "s/^review_base_sha=$stale\$/review_base_sha=$frozen/" "$dir/home/state/task-a.meta"
  write_self_review_report "$dir/home" task-a "$dir/wt" "$frozen"
  sed -i.bak "s/^Base ref: main\$/Base ref: $frozen/" "$dir/home/data/task-a/pr-self-review.md"

  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/210 --bind-destination main \
    >/dev/null 2> "$dir/bind.err" || fail "stale local branch masked the cached destination: $(cat "$dir/bind.err")"
  grep -qxF 'review_destination_branch=main' "$dir/home/state/task-a.meta" || fail "destination was not persisted"
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/210 \
    >/dev/null 2> "$dir/consume.err" || fail "cached destination failed re-verification: $(cat "$dir/consume.err")"
  sed -i.bak 's/^mode=no-mistakes$/mode=direct-PR/' "$dir/home/state/task-a.meta"
  run_frozen_entry create "$dir" task-a --title accepted >/dev/null \
    || fail "direct creation rejected the cached destination"
  grep -qxF 'pr create --repo o/r --head fm/task-a --base main --title accepted' "$dir/gh-axi.log" \
    || fail "direct creation did not use the verified destination"
  grep -qxF "review_base_sha=$frozen" "$dir/home/state/task-a.meta" || fail "binding changed the frozen baseline"

  git -C "$dir/wt" update-ref -d refs/remotes/origin/main
  cp "$dir/home/state/task-a.meta" "$dir/before.meta"
  : > "$dir/gh-axi.log"
  for entry in check create; do
    set +e
    if [ "$entry" = check ]; then
      run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/210 > "$dir/out" 2> "$dir/err"
    else
      run_frozen_entry create "$dir" task-a --title refused > "$dir/out" 2> "$dir/err"
    fi
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "$entry accepted a destination with no candidate containing the approved SHA"
    grep -qF 'no verifiable destination branch' "$dir/err" || fail "$entry refused for the wrong reason"
    cmp -s "$dir/before.meta" "$dir/home/state/task-a.meta" || fail "$entry changed the binding on refusal"
    [ ! -s "$dir/gh-axi.log" ] || fail "$entry reached the forge without a valid candidate"
  done
  pass "binding and both consumers consider cached remote ancestry past a stale local branch"
}

test_pr_ready_rejects_substituted_older_ancestor() {
  local dir older frozen before_refs rc
  dir=$(make_frozen_case older-ancestor)
  older=$(git -C "$dir/wt" rev-parse main)
  git -C "$dir/wt" checkout -q main
  printf 'second commit on main\n' >> "$dir/wt/fixture.txt"
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qam second-main-commit
  git -C "$dir/wt" checkout -q fm/task-a
  write_task_meta "$dir"
  frozen=$(git -C "$dir/wt" rev-parse main)
  [ "$frozen" != "$older" ] || fail "fixture did not create a genuine older ancestor"

  # A real, genuine ancestor of the destination's current tip - but not this
  # task's actual pinned approval. Only the untouched exact-equality gate
  # (report base_sha vs. task metadata's review_base_sha) may catch this; ancestor
  # tolerance must never be read as "any ancestor is acceptable."
  sed -i.bak "s/^Base SHA: $frozen\$/Base SHA: $older/" "$dir/home/data/task-a/pr-self-review.md"
  rm -f "$dir/home/data/task-a/pr-self-review.md.bak"

  before_refs=$(capture_all_refs "$dir/wt")
  set +e
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/202 >/dev/null 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a report claiming a real-but-wrong older ancestor as its base was accepted"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "a substituted-older-ancestor report armed a poll"
  [ "$(capture_all_refs "$dir/wt")" = "$before_refs" ] \
    || fail "a refused PR-ready check mutated a ref in the reviewed repository"
  grep -qxF "review_base_sha=$frozen" "$dir/home/state/task-a.meta" \
    || fail "a refused check mutated the pinned approved base"
  pass "a real but wrongly-substituted older ancestor is refused by the exact-equality gate"
}

test_pr_ready_rejects_unrelated_history_base() {
  local dir divergent_sha before_refs rc
  dir=$(make_frozen_case unrelated-history)
  git -C "$dir/wt" checkout -q main
  git -C "$dir/wt" checkout -q -b divergent-side
  printf 'divergent side commit\n' >> "$dir/wt/fixture.txt"
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qam divergent-side-commit
  divergent_sha=$(git -C "$dir/wt" rev-parse HEAD)
  git -C "$dir/wt" checkout -q fm/task-a

  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' "worktree=$dir/wt" 'review_base_ref=main' \
    "review_base_sha=$divergent_sha" 'kind=ship' 'mode=no-mistakes'
  write_self_review_report "$dir/home" task-a
  sed -i.bak "s/^Base SHA: .*/Base SHA: $divergent_sha/" "$dir/home/data/task-a/pr-self-review.md"
  rm -f "$dir/home/data/task-a/pr-self-review.md.bak"

  before_refs=$(capture_all_refs "$dir/wt")
  set +e
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/203 >/dev/null 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a base SHA unrelated to the destination's history was accepted"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "an unrelated-history base armed a poll"
  [ "$(capture_all_refs "$dir/wt")" = "$before_refs" ] \
    || fail "a refused PR-ready check mutated a ref in the reviewed repository"
  pass "a base SHA that is real but not an ancestor of the destination branch is refused"
}

test_pr_ready_two_independent_branches_preserve_each_others_baseline() {
  local dir base_a base_b
  dir=$(make_frozen_case two-branches)
  write_task_meta "$dir" task-a
  base_a=$(git -C "$dir/wt" rev-parse main)

  git -C "$dir/wt" worktree add -q "$dir/wt-b" -b fm/task-b main
  printf 'task b change\n' > "$dir/wt-b/task-b.txt"
  git -C "$dir/wt-b" add task-b.txt
  git -C "$dir/wt-b" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm task-b-change
  mkdir -p "$dir/home/data/task-b"
  printf '%s\n' "- Firstmate substrate root: \`$dir/substrate\`" \
    "- Firstmate substrate launch SHA: \`$(git -C "$dir/substrate" rev-parse HEAD)\`" \
    > "$dir/home/data/task-b/brief.md"
  fm_write_meta "$dir/home/state/task-b.meta" \
    'window=firstmate:fm-task-b' "worktree=$dir/wt-b" "project=$dir/project" \
    'review_base_ref=main' "review_base_sha=$base_a" 'kind=ship' 'mode=no-mistakes'
  write_self_review_report "$dir/home" task-b "$dir/wt-b"

  # task-b's own real merge lands on main: a genuine independent advance, shared
  # by every worktree of this one repository, task-a's included.
  git -C "$dir/wt-b" checkout -q main
  git -C "$dir/wt-b" merge --no-edit -q fm/task-b
  base_b=$(git -C "$dir/wt-b" rev-parse main)
  [ "$base_b" != "$base_a" ] || fail "fixture did not advance main via task-b's own merge"
  [ "$(git -C "$dir/wt" rev-parse main)" = "$base_b" ] \
    || fail "task-b's merge did not reach the shared repository task-a's worktree also sees"

  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/204 >/dev/null 2> "$dir/stderr-a" \
    || fail "landing task-b stranded task-a's already-approved baseline: $(cat "$dir/stderr-a")"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "task-a's poll was not armed after task-b's independent merge"
  grep -qxF "review_base_sha=$base_a" "$dir/home/state/task-a.meta" \
    || fail "task-a's frozen base was disturbed by task-b landing"
  pass "landing one branch's real merge does not strand another branch's already-approved baseline"
}

test_pr_ready_commit_shaped_base_requires_and_consumes_bound_destination() {
  local dir base_sha before_refs rc
  dir=$(make_frozen_case commit-shaped-base)
  write_task_meta "$dir"
  base_sha=$(git -C "$dir/wt" rev-parse main)
  sed -i.bak "s/^review_base_ref=main\$/review_base_ref=$base_sha/" "$dir/home/state/task-a.meta"
  rm -f "$dir/home/state/task-a.meta.bak"
  sed -i.bak "s/^Base ref: main\$/Base ref: $base_sha/" "$dir/home/data/task-a/pr-self-review.md"
  rm -f "$dir/home/data/task-a/pr-self-review.md.bak"

  before_refs=$(capture_all_refs "$dir/wt")
  set +e
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/205 >/dev/null 2> "$dir/stderr"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a commit-shaped review base was accepted with no bound destination"
  grep -qF 'no verifiable destination branch' "$dir/stderr" \
    || fail "the ambiguous-destination refusal was not explicit"
  [ ! -e "$dir/home/state/task-a.check.sh" ] || fail "an unbound commit-shaped base armed a poll"
  [ "$(capture_all_refs "$dir/wt")" = "$before_refs" ] \
    || fail "a refused destination check mutated a ref in the reviewed repository"
  assert_no_grep 'review_destination_branch=' "$dir/home/state/task-a.meta" \
    "a refused bind attempt persisted a destination"

  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/205 --bind-destination main >/dev/null 2> "$dir/stderr-bind" \
    || fail "--bind-destination was refused for a real branch containing the approved base: $(cat "$dir/stderr-bind")"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "a successful --bind-destination run did not arm a poll"
  grep -qxF "review_destination_branch=main" "$dir/home/state/task-a.meta" \
    || fail "--bind-destination did not persist the verified destination"

  rm -f "$dir/home/state/task-a.check.sh" "$dir/home/state/task-a.pr-poll" "$dir/home/state/task-a.pr-poll-registration"
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/205 >/dev/null 2> "$dir/stderr-ordinary" \
    || fail "an ordinary run did not consume the already-bound destination: $(cat "$dir/stderr-ordinary")"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "the ordinary re-run after binding did not arm a poll"
  pass "a commit-shaped review base refuses until an explicitly verified destination is bound, then every later run consumes it"
}

test_pr_ready_bind_destination_rejects_unverifiable_or_contradictory() {
  local dir base_sha rc
  dir=$(make_frozen_case commit-shaped-negatives)
  write_task_meta "$dir"
  base_sha=$(git -C "$dir/wt" rev-parse main)
  sed -i.bak "s/^review_base_ref=main\$/review_base_ref=$base_sha/" "$dir/home/state/task-a.meta"
  rm -f "$dir/home/state/task-a.meta.bak"
  sed -i.bak "s/^Base ref: main\$/Base ref: $base_sha/" "$dir/home/data/task-a/pr-self-review.md"
  rm -f "$dir/home/data/task-a/pr-self-review.md.bak"

  set +e
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/206 --bind-destination does-not-exist \
    >/dev/null 2> "$dir/stderr-missing"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "--bind-destination accepted a branch that does not exist"
  assert_no_grep 'review_destination_branch=' "$dir/home/state/task-a.meta" \
    "a nonexistent-branch bind attempt persisted a destination"

  git -C "$dir/wt" checkout -q --orphan unrelated-branch
  git -C "$dir/wt" rm -rf -q . >/dev/null 2>&1 || true
  printf 'unrelated root\n' > "$dir/wt/unrelated.txt"
  git -C "$dir/wt" add unrelated.txt
  git -C "$dir/wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -qm unrelated-root
  git -C "$dir/wt" checkout -q fm/task-a
  set +e
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/206 --bind-destination unrelated-branch \
    >/dev/null 2> "$dir/stderr-unrelated"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "--bind-destination accepted a real branch that does not contain the approved base as an ancestor"
  assert_no_grep 'review_destination_branch=' "$dir/home/state/task-a.meta" \
    "an ancestry-failing bind attempt persisted a destination"

  # A contradiction: review_base_ref itself is branch-shaped and directly
  # resolvable (main), but a separately bound review_destination_branch names a
  # different, independently-verifiable real branch. Neither is preferred.
  git -C "$dir/wt" branch other-target main
  sed -i.bak "s/^review_base_ref=$base_sha\$/review_base_ref=main/" "$dir/home/state/task-a.meta"
  rm -f "$dir/home/state/task-a.meta.bak"
  sed -i.bak "s/^Base ref: $base_sha\$/Base ref: main/" "$dir/home/data/task-a/pr-self-review.md"
  rm -f "$dir/home/data/task-a/pr-self-review.md.bak"
  set +e
  FM_TEST_GH_BASE=other-target run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/206 \
    --bind-destination other-target >/dev/null 2> "$dir/stderr-bind-contradiction"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "explicit binding bypassed the direct-branch contradiction"
  assert_no_grep 'review_destination_branch=' "$dir/home/state/task-a.meta" \
    "a contradictory bind persisted a destination"
  printf 'review_destination_branch=other-target\n' >> "$dir/home/state/task-a.meta"
  set +e
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/206 >/dev/null 2> "$dir/stderr-contradiction"
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "a real direct branch and a disagreeing bound destination were not treated as a contradiction"
  pass "an unverifiable or contradictory destination is refused, never guessed"
}

test_direct_pr_creation_consumes_bound_destination_for_commit_shaped_base() {
  local dir base_sha
  dir=$(make_frozen_case direct-pr-commit-shaped)
  fm_write_meta "$dir/home/state/task-a.meta" \
    'window=firstmate:fm-task-a' "worktree=$dir/wt" 'kind=ship' 'mode=direct-PR'
  git -C "$dir/wt" checkout -q fm/task-a
  base_sha=$(git -C "$dir/wt" rev-parse main)
  sed -i.bak "s/^kind=ship\$/kind=ship\nreview_base_ref=$base_sha\nreview_base_sha=$base_sha\nreview_destination_branch=main/" \
    "$dir/home/state/task-a.meta"
  rm -f "$dir/home/state/task-a.meta.bak"
  write_self_review_report "$dir/home" task-a
  sed -i.bak "s/^Base ref: main\$/Base ref: $base_sha/" "$dir/home/data/task-a/pr-self-review.md"
  rm -f "$dir/home/data/task-a/pr-self-review.md.bak"

  run_frozen_entry create "$dir" task-a --title accepted >/dev/null \
    || fail "direct PR creation rejected a commit-shaped base with an already-bound destination"
  grep -qxF "pr create --repo o/r --head fm/task-a --base main --title accepted" "$dir/gh-axi.log" \
    || fail "direct PR creation did not use the bound destination as the forge base"
  pass "direct PR creation consumes and re-verifies an already-bound destination for a commit-shaped base"
}

test_pr_ready_rejects_invalid_stored_destinations() {
  local dir entry binding rc
  for entry in check create; do
    dir=$(make_frozen_case "invalid-stored-$entry")
    write_task_meta "$dir"
    if [ "$entry" = create ]; then
      sed -i.bak 's/^mode=no-mistakes$/mode=direct-PR/' "$dir/home/state/task-a.meta"
    fi
    cp "$dir/home/state/task-a.meta" "$dir/original.meta"
    git -C "$dir/wt" checkout -q --orphan stale-target
    git -C "$dir/wt" rm -rf -q .
    printf 'unrelated\n' > "$dir/wt/unrelated.txt"
    git -C "$dir/wt" add unrelated.txt
    git -C "$dir/wt" commit -qm unrelated
    git -C "$dir/wt" checkout -q fm/task-a
    for binding in does-not-exist stale-target '' duplicate; do
      cp "$dir/original.meta" "$dir/home/state/task-a.meta"
      if [ "$binding" = duplicate ]; then
        printf 'review_destination_branch=main\nreview_destination_branch=main\n' >> "$dir/home/state/task-a.meta"
      else
        printf 'review_destination_branch=%s\n' "$binding" >> "$dir/home/state/task-a.meta"
      fi
      cp "$dir/home/state/task-a.meta" "$dir/before.meta"
      set +e
      if [ "$entry" = check ]; then
        run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/207 > "$dir/out" 2> "$dir/err"
      else
        run_frozen_entry create "$dir" task-a --title refused > "$dir/out" 2> "$dir/err"
      fi
      rc=$?
      set -e
      [ "$rc" -ne 0 ] || fail "$entry ignored invalid stored destination '$binding'"
      grep -qF 'no verifiable destination branch' "$dir/err" || fail "$entry refused for the wrong reason"
      cmp -s "$dir/before.meta" "$dir/home/state/task-a.meta" || fail "$entry rewrote an invalid binding"
      [ ! -s "$dir/gh-axi.log" ] || fail "$entry reached the forge with an invalid binding"
    done
    cp "$dir/original.meta" "$dir/home/state/task-a.meta"
    printf 'review_destination_branch=main\n' >> "$dir/home/state/task-a.meta"
    if [ "$entry" = check ]; then
      run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/207 >/dev/null \
        || fail "matching valid binding was refused"
    else
      run_frozen_entry create "$dir" task-a --title accepted >/dev/null \
        || fail "matching valid binding was refused by create"
    fi
  done
  pass "both entrypoints refuse missing, stale, empty, and duplicate stored destinations"
}

test_pr_ready_preserves_prefixed_canonical_destinations() {
  local dir branch base_sha parsed index=0
  for branch in origin/release refs/heads/release refs/remotes/origin/release; do
    index=$((index + 1))
    dir=$(make_frozen_case "canonical-prefix-$index")
    write_task_meta "$dir"
    base_sha=$(git -C "$dir/wt" rev-parse main)
    git -C "$dir/wt" branch release main
    git -C "$dir/wt" branch "$branch" main
    sed -i.bak "s/^review_base_ref=main\$/review_base_ref=$base_sha/" "$dir/home/state/task-a.meta"
    sed -i.bak "s/^Base ref: main\$/Base ref: $base_sha/" "$dir/home/data/task-a/pr-self-review.md"
    parsed=$(fm_pr_review_base_branch "refs/heads/$branch") || fail "qualified branch was refused"
    [ "$(fm_pr_review_base_branch "$parsed" canonical)" = "$branch" ] \
      || fail "canonical parsing changed a literal branch prefix"
    FM_TEST_GH_BASE="$branch" run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/208 \
      --bind-destination "refs/heads/$branch" >/dev/null 2> "$dir/bind.err" \
      || fail "prefixed destination binding failed: $(cat "$dir/bind.err")"
    grep -qxF "review_destination_branch=$branch" "$dir/home/state/task-a.meta" \
      || fail "binding did not store the literal branch name"
    FM_TEST_GH_BASE="$branch" run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/208 \
      >/dev/null 2> "$dir/consume.err" || fail "stored prefix changed on consumption: $(cat "$dir/consume.err")"
    sed -i.bak 's/^mode=no-mistakes$/mode=direct-PR/' "$dir/home/state/task-a.meta"
    run_frozen_entry create "$dir" task-a --title accepted >/dev/null \
      || fail "direct creation refused a literal prefixed destination"
    grep -qxF "pr create --repo o/r --head fm/task-a --base $branch --title accepted" "$dir/gh-axi.log" \
      || fail "direct creation changed the literal destination"
  done
  pass "prefixed canonical branch names round-trip through binding and both consumers"
}

test_review_base_resolve_accepts_local_ancestor_without_origin() {
  local dir frozen before_refs resolved
  dir=$(make_frozen_case local-ancestor-resolve)
  write_task_meta "$dir"
  frozen=$(git -C "$dir/wt" rev-parse main)
  git -C "$dir/wt" remote remove origin
  git -C "$dir/wt" worktree add -q "$dir/other" main
  printf 'local advance\n' > "$dir/other/local.txt"
  git -C "$dir/other" add local.txt
  git -C "$dir/other" commit -qm local-advance
  [ "$(git -C "$dir/wt" rev-parse main)" != "$frozen" ] || fail "local branch did not advance"
  before_refs=$(capture_frozen_refs "$dir")
  resolved=$(fm_pr_review_base_resolve "$dir/wt" refs/heads/main "$frozen") \
    || fail "resolver refused a local ancestor without origin"
  [ "$resolved" = refs/heads/main ] || fail "resolver substituted the approved local ref"
  [ "$(capture_frozen_refs "$dir")" = "$before_refs" ] || fail "resolver mutated local refs"
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/209 > "$dir/out" 2> "$dir/err" \
    && fail "PR check accepted a repository with no forge remote"
  git -C "$dir/wt" remote add origin https://github.com/o/r.git
  run_frozen_entry check "$dir" task-a https://github.com/o/r/pull/209 >/dev/null \
    || fail "PR check refused the advanced local branch"
  pass "the resolver preserves an advanced local approval without an origin remote"
}

if [ "${1:-}" = --frozen-base-only ]; then
  test_pr_ready_survives_independent_advance_past_frozen_base
  test_pr_ready_binds_cached_remote_past_stale_local_branch
  test_pr_ready_rejects_substituted_older_ancestor
  test_pr_ready_rejects_unrelated_history_base
  test_pr_ready_two_independent_branches_preserve_each_others_baseline
  test_pr_ready_commit_shaped_base_requires_and_consumes_bound_destination
  test_pr_ready_bind_destination_rejects_unverifiable_or_contradictory
  test_direct_pr_creation_consumes_bound_destination_for_commit_shaped_base
  test_pr_ready_rejects_invalid_stored_destinations
  test_pr_ready_preserves_prefixed_canonical_destinations
  test_review_base_resolve_accepts_local_ancestor_without_origin
  exit 0
fi

if [ "${1:-}" = --overlapping-owners-only ]; then
  test_pr_ready_overlapping_owner_coverage
  exit 0
fi

if [ "${1:-}" = --self-review-only ]; then
  test_pr_ready_requires_durable_self_review
  test_pr_ready_tracks_production_surface_ownership
  test_pr_ready_accepts_external_rust_surface_owners
  test_pr_ready_allows_one_new_file_multiple_surface_coverage
  test_pr_ready_treats_agent_section_docs_as_authority_and_delivery_owners
  test_pr_ready_overlapping_owner_coverage
  test_pr_ready_rejects_irrelevant_surface_evidence_and_proves_owner_mutation
  test_pr_ready_rejects_unrelated_small_diff_surface_evidence
  test_pr_ready_rejects_multiple_lines_from_one_hunk
  test_pr_ready_requires_unaffected_scope_for_unrelated_surface_evidence
  exit 0
fi

test_parser_matrix
test_pr_ready_requires_durable_self_review
test_pr_ready_tracks_production_surface_ownership
test_pr_ready_accepts_external_rust_surface_owners
test_pr_ready_allows_one_new_file_multiple_surface_coverage
test_pr_ready_treats_agent_section_docs_as_authority_and_delivery_owners
test_pr_ready_overlapping_owner_coverage
test_pr_ready_rejects_irrelevant_surface_evidence_and_proves_owner_mutation
test_pr_ready_rejects_unrelated_small_diff_surface_evidence
test_pr_ready_rejects_multiple_lines_from_one_hunk
test_pr_ready_requires_unaffected_scope_for_unrelated_surface_evidence
test_pr_ready_large_diff_is_linear_and_keeps_refusals
test_pr_ready_refuses_path_whose_encoding_od_squeezes
test_local_landing_refuses_advanced_default_after_review
test_pr_check_rejects_local_only_remote_delivery
test_direct_pr_creation_requires_self_review
test_gitlab_merge_watch
test_merged_poll_retires_once
test_merged_poll_reregistration_after_notification_is_absorbed
test_merged_poll_retries_a_failed_upward_report
test_self_merge_and_poll_publish_one_outcome
test_merged_poll_reports_upward_from_a_secondmate_home_once
test_different_merged_pr_for_same_task_is_not_absorbed
test_persistent_secondmate_retirement_is_poll_only
test_retirement_crash_recovery
test_external_merge_transition_retires_only_terminal_poll
test_retirement_refuses_replacement_and_nonterminal_results
test_retirement_queue_failure_and_receipt_tampering
test_gitlab_merged_poll_retires
test_pr_ready_survives_independent_advance_past_frozen_base
test_pr_ready_binds_cached_remote_past_stale_local_branch
test_pr_ready_rejects_substituted_older_ancestor
test_pr_ready_rejects_unrelated_history_base
test_pr_ready_two_independent_branches_preserve_each_others_baseline
test_pr_ready_commit_shaped_base_requires_and_consumes_bound_destination
test_pr_ready_bind_destination_rejects_unverifiable_or_contradictory
test_direct_pr_creation_consumes_bound_destination_for_commit_shaped_base
test_pr_ready_rejects_invalid_stored_destinations
test_pr_ready_preserves_prefixed_canonical_destinations
test_review_base_resolve_accepts_local_ancestor_without_origin
test_invalid_entrypoints_have_zero_side_effects
test_valid_recording_and_merge_derivation
test_rejected_metacharacter_bytes_are_inert
test_static_poll_contract
test_atomic_interruption_leaves_no_partial_artifact
test_concurrent_watcher_sees_only_complete_publication
test_poll_publication_refuses_unsafe_destinations
test_live_artifact_single_link_and_privacy_validation
test_postrename_poll_validation_revokes_and_retries
test_bootstrap_leaves_unauthenticated_checks
test_custom_snapshot_cleanup_on_signal
test_returned_custom_check_descendants_are_drained
test_teardown_removes_poll_artifacts
