#!/usr/bin/env bash
# Behavior tests for bin/fm-glance.sh: a live worker, a live captain hold, an
# open reported PR, a merged reported PR, a hold whose linked PR is merged, and
# the record-shape view of decisions, manual steps, and unchecked projects.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GLANCE="$ROOT/bin/fm-glance.sh"
HEAD_SHA=0123456789abcdef0123456789abcdef01234567
TMP_ROOT=$(fm_test_tmproot fm-glance)
FM_ROOT_OVERRIDE="$TMP_ROOT/fixture-root"
mkdir -p "$FM_ROOT_OVERRIDE"
export FM_ROOT_OVERRIDE

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }
command -v tasks-axi >/dev/null 2>&1 || { echo "skip: tasks-axi not found"; exit 0; }

make_fakebin() {  # <dir>
  local fb
  fb=$(fm_fakebin "$1")
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "axi "|"axi status") [ ! -f "${FM_HOME:?}/fake-run" ] || cat "$FM_HOME/fake-run" ;;
esac
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  list-windows) sed -n 's/^window=[^:]*://p' "${FM_HOME:?}"/state/*.meta 2>/dev/null; exit 0 ;;
  capture-pane) printf 'all quiet\n> \n' ;;
esac
exit 0
SH
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
echo "gh $*" >> "$NET_LOG"
case "$1 $2" in
  "pr list")
    case "$*" in *"--repo acme/widgets"*) ;; *) printf '[]\n'; exit 0 ;; esac
    cat <<'JSON'
[{"number":9,"title":"Add the export button","url":"https://github.com/acme/widgets/pull/9","headRefName":"fm/ready-task","author":{"login":"bot"},"isDraft":false,"mergeable":"MERGEABLE"},
 {"number":11,"title":"Retry the upload","url":"https://github.com/acme/widgets/pull/11","headRefName":"fm/red-task","author":{"login":"bot"},"isDraft":false,"mergeable":"MERGEABLE"},
 {"number":12,"title":"Sort the price list","url":"https://github.com/acme/widgets/pull/12","headRefName":"fm/handed-task","author":{"login":"bot"},"isDraft":false,"mergeable":"MERGEABLE"},
 {"number":13,"title":"Trim the logo","url":"https://github.com/acme/widgets/pull/13","headRefName":"fm/parked-task","author":{"login":"bot"},"isDraft":false,"mergeable":"MERGEABLE"},
 {"number":20,"title":"Fix the footer links by hand","url":"https://github.com/acme/widgets/pull/20","headRefName":"footer-links","author":{"login":"captain"},"isDraft":false,"mergeable":"CONFLICTING"},
 {"number":21,"title":"Bump a dependency","url":"https://github.com/acme/widgets/pull/21","headRefName":"deps/bump","author":{"login":"someone-else"},"isDraft":false,"mergeable":"MERGEABLE"}]
JSON
    exit 0 ;;
  "pr view")
    case "$3" in
      */9|*/13) printf '{"statusCheckRollup":[{"conclusion":"SUCCESS","status":"COMPLETED"}]}\n' ;;
      */11) printf '{"statusCheckRollup":[{"conclusion":"FAILURE","status":"COMPLETED"}]}\n' ;;
      *) printf '{"statusCheckRollup":[]}\n' ;;
    esac
    exit 0 ;;
  "api user")
    printf 'captain\n'
    exit 0 ;;
  "api graphql")
    number=
    for arg in "$@"; do case "$arg" in number=*) number=${arg#number=} ;; esac; done
    case "$number" in
      9|11|12|13) printf 'state=OPEN\nmerged=false\n' ;;
      7|8|30) printf 'state=MERGED\nmerged=true\n' ;;
      *) exit 1 ;;
    esac
    exit 0 ;;
esac
exit 1
SH
  cat > "$fb/gh-axi" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux" "$fb/gh" "$fb/gh-axi"
  printf '%s\n' "$fb"
}

record_claude_state() {  # <state-dir> <id> <busy|idle>
  local state=$1 id=$2 semantic_state=$3 gen event
  case "$semantic_state" in
    busy) event=user-prompt-submit ;;
    *) event=stop ;;
  esac
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" "$semantic_state" --gen "$gen" \
    --source claude-hook --event "$event"
}

write_task() {  # <home> <id> <busy|idle> <status-line> [meta...]
  local home=$1 id=$2 busy=$3 status=$4
  shift 4
  fm_write_meta "$home/state/$id.meta" "window=widgets:fm-$id" "worktree=$home/projects/wt" \
    "project=widgets" "harness=claude" "kind=ship" "mode=no-mistakes" "$@"
  record_claude_state "$home/state" "$id" "$busy"
  [ -z "$status" ] || printf '%s\n' "$status" > "$home/state/$id.status"
}

make_fixture() {  # <name>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects/wt" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  fm_git_init_commit "$home/projects/widgets"
  git -C "$home/projects/widgets" remote add origin https://github.com/acme/widgets
  printf -- '- widgets [direct-PR branch=fm/] - widget catalog fixture (added 2026-07-11)\n' > "$home/data/projects.md"
  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] build-task - widgets: Build the widget catalog (repo: widgets) (kind: ship) (since 2026-07-11)
- [ ] ready-task - widgets: Add the export button (repo: widgets) (kind: ship) (since 2026-07-11)
- [ ] red-task - widgets: Retry the upload (repo: widgets) (kind: ship) (since 2026-07-11)
- [ ] old-task - widgets: Fix the old crash (repo: widgets) (kind: ship) (since 2026-07-11)
- [ ] handed-task - widgets: Sort the price list (repo: widgets) (kind: ship) (since 2026-07-11)
- [ ] parked-task - widgets: Trim the logo (repo: widgets) (kind: ship) (since 2026-07-11)

## Queued
- [ ] pick-colour - Choose the banner colour (kind: task) (hold: pick red or blue) (hold-kind: captain)
- [ ] old-call - Approve the old crash fix https://github.com/acme/widgets/pull/8 (kind: task) (hold: merge it or close it) (hold-kind: captain)
- [ ] run-grants - Run the grants file in DBeaver (kind: manual)

## Done
- [x] resume-flow - Resume the nightly workflow (kind: manual) (done 2026-07-10)
EOF
  write_task "$home" build-task busy 'working: building the catalog'
  write_task "$home" ready-task idle 'done: PR https://github.com/acme/widgets/pull/9' \
    "pr=https://github.com/acme/widgets/pull/9" "pr_head=$HEAD_SHA"
  write_task "$home" red-task idle 'done: PR https://github.com/acme/widgets/pull/11' \
    "pr=https://github.com/acme/widgets/pull/11" "pr_head=$HEAD_SHA"
  write_task "$home" old-task idle 'done: PR https://github.com/acme/widgets/pull/7' \
    "pr=https://github.com/acme/widgets/pull/7" "pr_head=$HEAD_SHA"
  write_handed_in_task "$home"
  write_task "$home" parked-task idle 'done: PR https://github.com/acme/widgets/pull/13' \
    "pr=https://github.com/acme/widgets/pull/13" "pr_head=$HEAD_SHA"
  fm_write_meta "$home/state/parked-task.review-park" \
    "pr=https://github.com/acme/widgets/pull/13" "head=$HEAD_SHA" "parked_at=1783790000"
  printf '%s\n' "$home"
}

write_handed_in_task() {  # <home>
  local home=$1 wt head
  wt=$home/projects/handed-wt
  mkdir -p "$wt"
  git -C "$wt" init -q
  git -C "$wt" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -q --allow-empty -m init
  git -C "$wt" checkout -q -b fm/handed-task
  head=$(git -C "$wt" rev-parse HEAD)
  cat > "$home/fake-run" <<EOF
run:
  id: "01RUN"
  branch: fm/handed-task
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "$head"
  pr: "https://github.com/acme/widgets/pull/12"
  findings[1]{id,severity,file,line,action,description}:
    c1,warning,,,ask-user,the repository has no CI checks
gate: ci
EOF
  fm_write_meta "$home/state/handed-task.meta" "window=widgets:fm-handed-task" "worktree=$wt" \
    "project=widgets" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "pr=https://github.com/acme/widgets/pull/12" "pr_head=$head"
  record_claude_state "$home/state" handed-task idle
  printf 'done: PR https://github.com/acme/widgets/pull/12 ready; the repository has no CI checks\n' \
    > "$home/state/handed-task.status"
}

run_glance() {  # <home>
  local home=$1 fb
  fb=$(make_fakebin "$home")
  PATH="$fb:$PATH" FM_HOME="$home" FM_BEARINGS_NOW=2026-07-11T18:00:00Z \
    FM_SNAPSHOT_NOW=2026-07-11T18:00:00Z NET_LOG="$home/net.log" "$GLANCE"
}

LONG_QUESTION="The nightly export keeps every row for ninety days today. Should the retention policy keep ninety days, cut to thirty days to save storage, or keep a full year for the audit team that asked for it last week and wants an answer soon?"

hold_for_captain() {  # <home> <hold-set> <hold args...>
  local home=$1 at=$2 fb
  shift 2
  fb=$(make_fakebin "$home")
  PATH="$fb:$PATH" FM_HOME="$home" FM_CAPTAIN_HOLD_NOW="$at" "$ROOT/bin/fm-captain-hold.sh" hold "$@" >/dev/null \
    || fail "could not hold $1 for the captain"
}

make_record_fixture() {
  local home=$TMP_ROOT/records
  mkdir -p "$home/state" "$home/data" "$home/projects" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  fm_git_init_commit "$home/projects/widgets"
  git -C "$home/projects/widgets" remote add origin https://github.com/acme/widgets
  fm_git_init_commit "$home/projects/notes"
  cat > "$home/data/projects.md" <<'EOF'
- widgets [direct-PR branch=fm/] - widget catalog fixture (added 2026-07-01)
- notes [local-only] - notes with no remote (added 2026-07-01)
- gadgets [direct-PR] - registered with no clone (added 2026-07-01)
EOF
  cat > "$home/data/backlog.md" <<'EOF'
## In flight

## Queued
- [ ] old-step - Apply the grants in DBeaver (kind: manual) (since 2026-07-01)
  Run: data/grants.sql
  Where: DBeaver on the reporting database
  Expect: the grants report lists the new role
  Check: https://github.com/acme/widgets/pull/30
- [ ] new-step - Rotate the webhook secret (kind: manual) (since 2026-07-10)
  Run: the rotate button on the webhook settings page
  Where: the payment provider console
  Expect: a new secret is shown once
  Check: the webhook delivery log shows status 200
- [ ] thin-step - Restart the nightly job (kind: manual) (since 2026-07-11)

## Done
EOF
  hold_for_captain "$home" 2026-07-08T09:00:00Z shaped-call --title "Pick the export format" \
    --reason "Should the export use CSV or JSON?" \
    --options "CSV keeps spreadsheets working; JSON keeps nested fields" \
    --recommendation "CSV, because the export opens in a spreadsheet" \
    --report data/export-scout/report.md
  hold_for_captain "$home" 2026-07-11T09:00:00Z long-call --title "Choose the retention policy" \
    --reason "$LONG_QUESTION"
  printf '%s\n' "$home"
}

RECORD_OUT=
RECORD_HOME=
RECORD_BACKLOG=
setup_records() {
  [ -z "$RECORD_OUT" ] || return 0
  RECORD_HOME=$(make_record_fixture)
  RECORD_BACKLOG=$(cat "$RECORD_HOME/data/backlog.md")
  RECORD_OUT=$(run_glance "$RECORD_HOME") || fail "fm-glance exited non-zero on the record fixture: $RECORD_OUT"
}

line_after() {  # <output> <line>
  printf '%s\n' "$1" | awk -v want="$2" 'found { print; exit } $0 == want { found = 1 }'
}

OUT=
FIXTURE=
setup_once() {
  [ -z "$OUT" ] || return 0
  FIXTURE=$(make_fixture main)
  OUT=$(run_glance "$FIXTURE") || fail "fm-glance exited non-zero: $OUT"
  [ -n "$OUT" ] || fail "fm-glance printed nothing"
}

test_live_worker_runs_now() {
  setup_once
  assert_contains "$OUT" "Running now: 1 worker (1 working)" "count line counts only the live worker"
  assert_contains "$OUT" "- Build the widget catalog (widgets): working" "live worker line"
  assert_not_contains "$OUT" "- Add the export button (widgets):" "a finished worker is not running"
  pass "a busy worker is listed under Running now and finished workers are not"
}

test_live_hold_is_a_decision() {
  setup_once
  assert_contains "$OUT" "Your decisions: 1 open decision" "decision count line"
  assert_contains "$OUT" "- Choose the banner colour: pick red or blue" "live hold line"
  pass "a live captain hold is listed with its question and options"
}

test_hold_with_merged_pr_is_a_record_to_close() {
  setup_once
  assert_contains "$OUT" "Records to close: 1 decision whose linked PR is already merged or closed" "records-to-close count"
  assert_contains "$OUT" "https://github.com/acme/widgets/pull/8 is merged" "stale hold names its merged PR"
  case "$OUT" in
    *"Your decisions: 1 open decision"*"- Approve the old crash fix"*"Records to close"*)
      fail "a hold whose linked PR is merged is still shown as an open decision" ;;
  esac
  pass "a hold whose linked PR is merged moves to records to close"
}

test_open_pr_is_a_review_with_full_url() {
  setup_once
  assert_contains "$OUT" "- https://github.com/acme/widgets/pull/9 (widgets) - Add the export button: ready for merge" "ready PR line"
  assert_contains "$OUT" "- https://github.com/acme/widgets/pull/11 (widgets) - Retry the upload: failed check" "failed-check PR line"
  pass "open reported PRs are listed with full URL, project, purpose and readiness"
}

test_merged_pr_is_left_out_of_reviews() {
  setup_once
  assert_contains "$OUT" "(1 recorded PR already merged or closed, left out)" "review count line"
  assert_not_contains "$OUT" "https://github.com/acme/widgets/pull/7" "merged reported PR"
  pass "a reported PR that is already merged is left out of reviews"
}

test_handed_in_pr_with_parked_ci_step_is_a_review() {
  setup_once
  local state
  state=$(PATH="$(make_fakebin "$FIXTURE"):$PATH" FM_HOME="$FIXTURE" "$ROOT/bin/fm-crew-state.sh" handed-task)
  assert_contains "$state" "state: parked · source: run-step" "the fixture lane must read as a parked validation step"
  assert_not_contains "$OUT" "Sort the price list (widgets):" "a lane declared done with a PR is not running"
  assert_not_contains "$OUT" "waiting for an answer" "a lane parked only for missing CI is not waiting for an answer"
  assert_contains "$OUT" "- https://github.com/acme/widgets/pull/12 (widgets) - Sort the price list: no CI checks" "handed-in PR line"
  pass "a done lane with an open PR and a parked CI step is only a review item, not in validation"
}

test_review_parked_worker_is_a_review() {
  setup_once
  assert_not_contains "$OUT" "Trim the logo (widgets):" "a worker parked on review is not running"
  assert_contains "$OUT" "- https://github.com/acme/widgets/pull/13 (widgets) - Trim the logo: ready for merge" "parked-on-review PR line"
  assert_contains "$OUT" "Your reviews: 5 open PRs" "review count includes both lanes"
  pass "a worker parked on review is listed as a review item, not as running"
}

test_open_pr_without_task_record_is_a_review() {
  setup_once
  assert_contains "$OUT" "- https://github.com/acme/widgets/pull/20 (widgets) - Fix the footer links by hand: merge conflict" "captain PR with no task record"
  assert_not_contains "$OUT" "https://github.com/acme/widgets/pull/21" "a PR by another account on another branch"
  assert_contains "$OUT" "Your reviews: 5 open PRs" "review count includes the PR with no task record"
  pass "an open captain PR with no task record is found live and listed"
}

test_pr_line_uses_the_owning_task_title() {
  local home out
  home=$(make_fixture owner)
  printf -- '- [ ] a-scout - widgets: Scout the export base (repo: widgets) (kind: scout) (since 2026-07-11)\n' >> "$home/data/backlog.md"
  write_task "$home" a-scout idle 'done: findings only mention https://github.com/acme/widgets/pull/9'
  out=$(run_glance "$home") || fail "fm-glance exited non-zero: $out"
  assert_contains "$out" "- https://github.com/acme/widgets/pull/9 (widgets) - Add the export button: ready for merge" "owner title"
  assert_not_contains "$out" "Scout the export base: " "a task whose text only names the PR"
  pass "a PR line uses the title of the task that owns the PR, not a task that names it"
}

test_no_internal_terms() {
  setup_once
  local term
  for term in build-task ready-task handed-task parked-task pick-colour old-call run-grants worktree harness claude-hook run-step; do
    assert_not_contains "$OUT" "$term" "internal term in the summary"
  done
  pass "the summary carries no task ids or internal mechanics"
}

test_empty_fleet_says_so() {
  local home out
  home=$TMP_ROOT/empty
  mkdir -p "$home/state" "$home/data" "$home/projects" "$home/config"
  fm_test_tasks_toml "$home/.tasks.toml"
  : > "$home/data/backlog.md"
  out=$(run_glance "$home") || fail "fm-glance exited non-zero on an empty fleet: $out"
  assert_contains "$out" "Nothing is running now." "empty running part"
  assert_contains "$out" "No decisions are waiting on you." "empty decisions part"
  assert_contains "$out" "No PRs are waiting for your review." "empty reviews part"
  assert_contains "$out" "Manual steps on you: 0 open steps" "empty manual steps count"
  assert_contains "$out" "No manual steps are waiting on you." "empty manual steps part"
  pass "each empty part says so in one sentence"
}

test_open_manual_item_is_a_manual_step() {
  setup_once
  assert_contains "$OUT" "Manual steps on you: 1 open step" "manual steps count line"
  assert_contains "$OUT" "- Run the grants file in DBeaver" "open manual item line"
  pass "an open manual item is listed under Manual steps on you with the right count"
}

test_done_manual_item_is_left_out() {
  setup_once
  assert_not_contains "$OUT" "Resume the nightly workflow" "done manual item"
  pass "a done manual item is not listed"
}

test_manual_steps_come_last() {
  setup_once
  case "$OUT" in
    *"Your reviews:"*"Manual steps on you:"*) ;;
    *) fail "Manual steps on you does not follow Your reviews" ;;
  esac
  pass "the manual steps part is printed after the reviews part"
}

test_shaped_decision_shows_age_options_and_report() {
  setup_records
  local line="- Pick the export format: Should the export use CSV or JSON? (open 3 days)"
  assert_contains "$RECORD_OUT" "Your decisions: 2 open decisions" "decision count line"
  assert_contains "$RECORD_OUT" "$line" "shaped decision line with its age"
  assert_equals "  Options: CSV keeps spreadsheets working; JSON keeps nested fields Recommendation: CSV, because the export opens in a spreadsheet" \
    "$(line_after "$RECORD_OUT" "$line")" "options and recommendation line"
  assert_contains "$RECORD_OUT" "  Report: data/export-scout/report.md" "report line"
  pass "a decision filed in the record shape shows its age, options, recommendation and report"
}

decision_block() {  # <output> <first-line-prefix>
  printf '%s\n' "$1" | awk -v want="$2" '
    index($0, want) == 1 { on = 1; print; next }
    on && /^  / && $0 != "  no details recorded" { print; next }
    on { exit }'
}

test_long_decision_wraps_at_word_boundaries() {
  setup_records
  local block joined narrow kept full="Choose the retention policy: $LONG_QUESTION"
  block=$(decision_block "$RECORD_OUT" "- Choose the retention policy:")
  [ "$(printf '%s\n' "$block" | wc -l | tr -d ' ')" -gt 1 ] || fail "the long decision did not wrap, so the test proves nothing"
  printf '%s\n' "$block" | awk 'length($0) > 200 { exit 1 }' || fail "a decision line is over the 200 bound: $block"
  joined=$(printf '%s\n' "$block" | sed 's/^[-  ] //' | sed 's/^ //' | paste -sd ' ' -)
  assert_equals "$full (open since today)" "$joined" "the full question is visible across the wrapped lines"
  assert_equals "  no details recorded" \
    "$(line_after "$RECORD_OUT" "$(printf '%s\n' "$block" | tail -n 1)")" "a decision without options is marked"

  narrow=$(FM_GLANCE_WIDTH=60 run_glance "$RECORD_HOME") || fail "fm-glance failed at width 60"
  block=$(decision_block "$narrow" "- Choose the retention policy:")
  assert_equals 3 "$(printf '%s\n' "$block" | wc -l | tr -d ' ')" "a very long question is bounded to three lines"
  printf '%s\n' "$block" | awk 'length($0) > 60 { exit 1 }' || fail "a decision line is over the 60 bound: $block"
  kept=$(printf '%s\n' "$block" | sed 's/^[-  ] //' | sed 's/^ //' | paste -sd ' ' -)
  kept=${kept% (open since today)}
  kept=${kept%…}
  kept=${kept% }
  case "$full" in
    "$kept "*) ;;
    *) fail "the bounded question was not cut at a word boundary: $block" ;;
  esac
  pass "a long decision wraps at word boundaries, shows its full question within the bound, and says no details recorded"
}

test_manual_steps_show_age_check_and_staleness() {
  setup_records
  assert_contains "$RECORD_OUT" "Manual steps on you: 3 open steps" "manual count line"
  assert_equals "  Check: https://github.com/acme/widgets/pull/30 - probably done: confirm" \
    "$(line_after "$RECORD_OUT" "- Apply the grants in DBeaver (open 10 days, still needed?)")" \
    "an old step whose check PR merged"
  assert_equals "  Check: the webhook delivery log shows status 200" \
    "$(line_after "$RECORD_OUT" "- Rotate the webhook secret (open 1 day)")" "a recent step names its check"
  assert_equals "  no details recorded" \
    "$(line_after "$RECORD_OUT" "- Restart the nightly job (open since today)")" "an empty step is marked"
  assert_equals "$RECORD_BACKLOG" "$(cat "$RECORD_HOME/data/backlog.md")" "glance changed the backlog"
  pass "manual steps show age, their check, still needed?, probably done, and no details, without changing a record"
}

test_unchecked_projects_are_named() {
  setup_records
  assert_contains "$RECORD_OUT" "PRs were not checked for notes (its local copy has no GitHub remote), gadgets (no local copy)." \
    "the skipped projects and reasons"
  pass "the projects whose PRs were not checked are named with the reason"
}

fm_test_run \
  test_shaped_decision_shows_age_options_and_report \
  test_long_decision_wraps_at_word_boundaries \
  test_manual_steps_show_age_check_and_staleness \
  test_unchecked_projects_are_named \
  test_live_worker_runs_now \
  test_live_hold_is_a_decision \
  test_hold_with_merged_pr_is_a_record_to_close \
  test_open_pr_is_a_review_with_full_url \
  test_merged_pr_is_left_out_of_reviews \
  test_handed_in_pr_with_parked_ci_step_is_a_review \
  test_review_parked_worker_is_a_review \
  test_open_pr_without_task_record_is_a_review \
  test_pr_line_uses_the_owning_task_title \
  test_no_internal_terms \
  test_empty_fleet_says_so \
  test_open_manual_item_is_a_manual_step \
  test_done_manual_item_is_left_out \
  test_manual_steps_come_last
