#!/usr/bin/env bash
# fm-glance.sh - one-screen fleet summary checked against live GitHub state.
#
# Prints four parts in captain-facing plain language:
#   Running now   - one line per live worker: task name, project, and whether it
#                   is working, waiting on a validation run, or stopped
#                   responding. Finished workers, workers parked on a PR
#                   review, and workers whose current declared status line is
#                   done with a PR URL are left out; their PRs are review items.
#   Your decisions - every live captain hold with its question and how long
#                   it has been held, then its Options and Recommendation line
#                   and its Report line in the shape docs/configuration.md
#                   "Record shapes" owns, or "no details recorded" when the
#                   reason lacks options or a recommendation.
#                   A hold whose structured PR links are all merged or closed
#                   moves to a separate "Records to close" list, so a stale
#                   record is visible instead of shown as open or hidden.
#   Your reviews  - every open PR, found live on GitHub, in the repository of
#                   each registered project or task record, that the GitHub
#                   account in use authored, that sits on the project's
#                   registered ship-branch prefix, or that a task record or
#                   decision link names. Each line has the full URL, the
#                   project, one line on what it does, and one status: ready
#                   for merge, in validation, merge conflict, failed check, no
#                   CI checks, or draft. A validation run parked after its
#                   worker declared done does not make the PR read as in
#                   validation. Merged and closed PRs are left out.
#   Manual steps on you - every open backlog item of kind manual, in Queued
#                   or In flight: the title in plain words, no task id, how
#                   long it has been open, and "still needed?" from 3 days
#                   open. A second line names its Check, or says "no details
#                   recorded" for an empty body or "no check recorded". A Check
#                   that names a PR that is merged or closed adds "probably
#                   done: confirm"; the record itself never changes.
#                   Firstmate files one whenever it asks the captain to run
#                   something by hand, with
#                   bin/fm-tasks-axi.sh add <id> '<title>' --kind manual, and
#                   closes it with tasks-axi done when the captain confirms.
#                   PR review and merge are not manual steps, and testing steps
#                   are never filed as manual. With none, the part reads None.
# Every part has a count line, and an empty part says so in one sentence,
# except Manual steps on you, which reads None.
# A decision question wraps at word boundaries onto at most three lines of
# FM_GLANCE_WIDTH; any other line longer than FM_GLANCE_WIDTH ends at a
# sentence or a word boundary.
# A registered project whose PRs were not listed is named with its reason.
#
# Facts come only from existing readers, each read once:
#   - bin/fm-fleet-snapshot.sh --json: workers with their bin/fm-crew-state.sh
#     current state, backlog records with captain-hold buckets and structured
#     PR links, task PR records, status-log paths, and second mate summaries.
#   - status_current_line from bin/fm-classify-lib.sh: each worker's current
#     declared status line, read in one process.
#   - data/projects.md names, each project's clone origin, and
#     bin/fm-project-mode.sh --branch-prefix: the repositories to list.
#     A project's clone is <projects>/<name>, else an absolute path in its
#     registry line or a task record whose last path part is the name.
#   - gh, bounded by FM_GLANCE_GH_TIMEOUT per call and FM_GLANCE_JOBS
#     concurrent calls: one `gh api user` call, one `gh pr list --state open`
#     call per repository, and one fm_pr_github_read_record (bin/fm-pr-lib.sh)
#     call only for a decision-linked or manual-Check PR that is not open, or
#     for a recorded PR whose repository list failed or was capped.
# The snapshot and the repository lists run at the same time. A repository or
# PR that cannot be read is reported in the output, never shown as ready.
#
# Usage: fm-glance.sh [--timings] [-h|--help]
#   --timings  also print the seconds each phase took to stderr
#
# Environment:
#   FM_GLANCE_GH_TIMEOUT  seconds per GitHub call (default 15)
#   FM_GLANCE_JOBS        concurrent GitHub calls (default 8)
#   FM_GLANCE_PR_LIMIT    open PRs read per repository (default 100)
#   FM_GLANCE_WIDTH       maximum characters per line (default 200)
#
# Read-only apart from the snapshot's own observational cache refresh. Refuses
# with bin/fm-afk-return.sh guard's status while an away window is active.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-$FM_ROOT}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  sed -n '2,/^set -u$/s/^# \{0,1\}//p' "$0" | sed '$d'
}

TIMINGS=0
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --timings) TIMINGS=1 ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac

positive_or() {  # <value> <default>
  case "$1" in ''|*[!0-9]*|0) printf '%s\n' "$2" ;; *) printf '%s\n' "$1" ;; esac
}
GH_TIMEOUT=$(positive_or "${FM_GLANCE_GH_TIMEOUT:-}" 15)
JOBS=$(positive_or "${FM_GLANCE_JOBS:-}" 8)
PR_LIMIT=$(positive_or "${FM_GLANCE_PR_LIMIT:-}" 100)
WIDTH=$(positive_or "${FM_GLANCE_WIDTH:-}" 200)
MANUAL_STALE_DAYS=3

command -v jq >/dev/null 2>&1 || { echo "fm-glance: jq not found" >&2; exit 1; }

GUARD_RC=0
GUARD_ERR=$("$SCRIPT_DIR/fm-afk-return.sh" guard 2>&1 >/dev/null) || GUARD_RC=$?
if [ "$GUARD_RC" -ne 0 ] && [ "$GUARD_RC" -ne 4 ]; then
  [ -z "$GUARD_ERR" ] || printf '%s\n' "$GUARD_ERR" >&2
  exit "$GUARD_RC"
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-glance.XXXXXX") \
  || { echo "fm-glance: cannot create a temporary directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT INT TERM
mkdir -p "$WORK/list" "$WORK/state" "$WORK/checks"

now() {
  perl -MTime::HiRes=time -e 'printf "%.2f\n", time' 2>/dev/null || date +%s
}
START=$(now)
mark() {  # <phase>
  [ "$TIMINGS" = 1 ] || return 0
  awk -v a="$START" -v b="$(now)" -v p="$1" 'BEGIN { printf "timing: %-28s %6.2fs\n", p, b - a }' >&2
}

gh_call() {  # <args...>
  fm_run_timed "$GH_TIMEOUT" env GH_PROMPT_DISABLED=1 GH_NO_UPDATE_NOTIFIER=1 gh "$@"
}

repo_slug() {  # <url>
  printf '%s\n' "$1" | sed -n 's#.*github\.com[:/]\([^/]*/[^/]*\)#\1#p' | sed 's#\.git$##; s#/pull/.*$##; s#/$##'
}

throttle() {
  RUNNING=$((RUNNING + 1))
  if [ "$RUNNING" -ge "$JOBS" ]; then
    wait
    RUNNING=0
  fi
}

list_repo() {  # <slug> <index>
  local out rc=0
  out=$(gh_call pr list --repo "$1" --state open --limit "$((PR_LIMIT + 1))" \
    --json number,title,url,headRefName,author,isDraft,mergeable 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
    jq -n --arg repo "$1" '{repo:$repo, ok:false, capped:false, prs:[]}' > "$WORK/list/$2.json"
    return 0
  fi
  printf '%s' "$out" | jq --arg repo "$1" --argjson limit "$PR_LIMIT" '
    {repo:$repo, ok:true, capped:(length > $limit),
     prs:[ .[:$limit][] | {
       url, number, title, head:(.headRefName // ""), author:(.author.login // ""),
       draft:(.isDraft // false), mergeable:(.mergeable // "UNKNOWN")} ]}' > "$WORK/list/$2.json"
}

read_checks() {  # <url> <index>
  local out
  out=$(gh_call pr view "$1" --json statusCheckRollup 2>/dev/null) || out=''
  printf '%s' "$out" | jq -r --arg url "$1" '
    (.statusCheckRollup // []) as $c
    | [$url,
       (if ($c | length) == 0 then "none"
        elif any($c[]; (.conclusion // .state // "") as $s | ($s == "FAILURE" or $s == "ERROR" or $s == "TIMED_OUT" or $s == "CANCELLED" or $s == "ACTION_REQUIRED")) then "failing"
        elif any($c[]; ((.status // "") != "COMPLETED") and ((.state // "") != "SUCCESS")) then "pending"
        else "passing" end)] | @tsv' > "$WORK/checks/$2" 2>/dev/null \
    || printf '%s\tunknown\n' "$1" > "$WORK/checks/$2"
  [ -s "$WORK/checks/$2" ] || printf '%s\tunknown\n' "$1" > "$WORK/checks/$2"
}

list_repos() {  # <slug-file> <index-prefix>
  local slug i=0
  RUNNING=0
  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    i=$((i + 1))
    list_repo "$slug" "$2$i" &
    throttle
  done < "$1"
  wait
}

registry_repos() {
  local registry=$DATA/projects.md line name dir url slug prefix found
  [ -f "$registry" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in '- '*) ;; *) continue ;; esac
    name=${line#- }
    name=${name%% \[*}
    name=${name%% - *}
    [ -n "$name" ] || continue
    url=''
    found=0
    for dir in "$PROJECTS/$name" $(printf '%s\n' "$line" | grep -Eo '/[^[:space:],;()]+' | awk -F/ -v n="$name" '$NF == n'); do
      [ -d "$dir" ] || continue
      found=1
      url=$(git -C "$dir" remote get-url origin 2>/dev/null) && break
      url=''
    done
    slug=$(repo_slug "$url")
    if [ -z "$slug" ]; then
      if [ "$found" = 1 ]; then
        printf '%s\t\t\tits local copy has no GitHub remote\n' "$name"
      else
        printf '%s\t\t\tno local copy\n' "$name"
      fi
      continue
    fi
    prefix=$("$SCRIPT_DIR/fm-project-mode.sh" --branch-prefix "$name" 2>/dev/null) || prefix=''
    printf '%s\t%s\t%s\n' "$name" "$slug" "$prefix"
  done < "$registry"
}

"$SCRIPT_DIR/fm-fleet-snapshot.sh" --json > "$WORK/snap.json" 2> "$WORK/snap.err" &
SNAP_PID=$!

( gh_call api user --jq .login 2>/dev/null | head -n 1 > "$WORK/viewer" ) &
VIEWER_PID=$!

registry_repos > "$WORK/registry.tsv"
awk -F '\t' '$2 != "" && !seen[$2]++ { print $2 }' "$WORK/registry.tsv" > "$WORK/repos-1"
mark "registry read"
list_repos "$WORK/repos-1" a &
LIST_PID=$!

SNAP_RC=0
wait "$SNAP_PID" || SNAP_RC=$?
if [ "$SNAP_RC" -ne 0 ] || ! jq -e '.schema' "$WORK/snap.json" >/dev/null 2>&1; then
  cat "$WORK/snap.err" >&2
  echo "fm-glance: the fleet snapshot failed" >&2
  [ "$SNAP_RC" -ne 0 ] || SNAP_RC=1
  exit "$SNAP_RC"
fi
mark "fleet snapshot"

jq -r '.tasks[] | select(.kind != "secondmate") | [.id, (.kind // "ship"), (.paths.status_log.path // "")] | @tsv' \
  "$WORK/snap.json" > "$WORK/status-paths.tsv"
bash -c '
  . "$1" || exit 1
  while IFS="$(printf "\t")" read -r id kind path; do
    [ -n "$path" ] && [ -f "$path" ] || continue
    printf "%s\t%s\n" "$id" "$(status_current_line "$path" "$kind" | head -n 1)"
  done < "$2"
' _ "$SCRIPT_DIR/fm-classify-lib.sh" "$WORK/status-paths.tsv" > "$WORK/declared.tsv" 2>/dev/null || : > "$WORK/declared.tsv"
mark "declared status lines"

jq -r '
  def pr_url: test("^https://[^[:space:]]+/(pull|-/merge_requests)/[0-9]+$");
  [ (.tasks[] | select(.kind != "secondmate") | .pr.url // empty),
    (.tasks[] | select(.kind != "secondmate") | (.current_state.detail // "") | [scan("https://[^[:space:],\"<>)]+/(?:pull|-/merge_requests)/[0-9]+")][]),
    (.backlog.records[] | select(.structured) | (.links // [])[] | select(pr_url)) ]
  | unique[]' "$WORK/snap.json" > "$WORK/record-urls"
while IFS= read -r url; do repo_slug "$url"; done < "$WORK/record-urls" \
  | awk 'NF' | sort -u | grep -vxF -f "$WORK/repos-1" > "$WORK/repos-2" || true
list_repos "$WORK/repos-2" b &
LIST2_PID=$!
wait "$LIST_PID" "$LIST2_PID"
mark "repository lists"

wait "$VIEWER_PID" 2>/dev/null || true
VIEWER=$(cat "$WORK/viewer" 2>/dev/null || true)
jq -s '.' "$WORK"/list/*.json > "$WORK/lists.json" 2>/dev/null || echo '[]' > "$WORK/lists.json"
[ -s "$WORK/lists.json" ] || echo '[]' > "$WORK/lists.json"

jq -r --slurpfile lists "$WORK/lists.json" '
  ([ $lists[0][] | .prs[].url ]) as $open
  | ([ $lists[0][] | select(.ok and (.capped | not)) | .repo ]) as $complete
  | ([ .backlog.records[] | select(.structured and .hold_bucket == "live") | (.links // [])[]
       | select(test("/(pull|-/merge_requests)/[0-9]+$")) ] | unique) as $hold_urls
  | ([ .tasks[] | select(.kind != "secondmate") | .pr.url // empty ] | unique) as $task_urls
  | ([ .backlog.records[] | select(.structured and .kind == "manual" and (.state == "queued" or .state == "in_flight"))
       | (.body_lines // [])[] | select(test("^Check:"))
       | [scan("https://[^[:space:],\"<>)]+/(?:pull|-/merge_requests)/[0-9]+")][] ] | unique) as $manual_urls
  | def repo_of: (capture("https://github\\.com/(?<r>[^/]+/[^/]+)/pull/") | .r) // "";
    ( $hold_urls[] | . as $u | select(($open | index($u)) == null) ),
    ( $manual_urls[] | . as $u | select(($open | index($u)) == null) ),
    ( $task_urls[] | . as $u | select(($open | index($u)) == null)
      | select((repo_of as $r | $complete | index($r)) == null) )
' "$WORK/snap.json" | awk 'NF && !seen[$0]++' > "$WORK/state-urls"

jq -R 'split("\t") | {name:.[0], repo:(.[1] // ""), prefix:(.[2] // ""), reason:(.[3] // "")}' "$WORK/registry.tsv" \
  | jq -s '.' > "$WORK/registry.json"
jq --slurpfile lists "$WORK/lists.json" --slurpfile registry "$WORK/registry.json" --arg viewer "$VIEWER" '
  def is_pr_url: test("^https://[^[:space:]]+/(pull|-/merge_requests)/[0-9]+$");
  ([ (.tasks[] | select(.kind != "secondmate") | .pr.url // empty),
     (.tasks[] | select(.kind != "secondmate") | (.current_state.detail // "") | [scan("https://[^[:space:],\"<>)]+/(?:pull|-/merge_requests)/[0-9]+")][]),
     (.backlog.records[] | select(.structured and .hold_bucket == "live") | (.links // [])[] | select(is_pr_url)) ]
   | unique) as $named
  | ([ $registry[0][] | select(.repo != "") ] | group_by(.repo)
     | map({key:.[0].repo, value:{name:.[0].name, prefixes:[.[].prefix | select(. != "")]}}) | from_entries) as $projects
  | [ $lists[0][] | .repo as $repo | .prs[]
      | . as $p
      | ($projects[$repo].prefixes // []) as $prefixes
      | select(($viewer != "" and $p.author == $viewer)
               or any($prefixes[]; . as $x | $p.head | startswith($x))
               or (($named | index($p.url)) != null))
      | . + {repo:$repo, project:($projects[$repo].name // ($repo | split("/") | .[-1]))} ]
' "$WORK/snap.json" > "$WORK/selected.json"
jq -r '.[].url' "$WORK/selected.json" > "$WORK/check-urls"
mark "selection"

read_pr_state() {  # <url> <index>
  # shellcheck disable=SC2016
  fm_run_timed "$GH_TIMEOUT" bash -c '
    . "$1" || exit 1
    fm_pr_url_parse "$2" && [ "$FM_PR_PROVIDER" = github ] || exit 1
    fm_pr_github_read_record "$FM_PR_HOST" "$FM_PR_OWNER" "$FM_PR_REPO" "$FM_PR_NUMBER" || exit 1
    printf "%s\n" "$FM_PR_RECORD_STATE"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$1" 2>/dev/null > "$WORK/state/$2.out" || true
  printf '%s\t%s\n' "$1" "$(head -n 1 "$WORK/state/$2.out" 2>/dev/null)" > "$WORK/state/$2"
}
RUNNING=0
i=0
while IFS= read -r url; do
  i=$((i + 1))
  read_pr_state "$url" "$i" &
  throttle
done < "$WORK/state-urls"
while IFS= read -r url; do
  i=$((i + 1))
  read_checks "$url" "$i" &
  throttle
done < "$WORK/check-urls"
wait
find "$WORK/state" -type f ! -name '*.out' -exec cat {} + 2>/dev/null \
  | jq -R 'split("\t") | {key:.[0], value:(if (.[1] // "") | test("^(OPEN|MERGED|CLOSED)$") then .[1] else "UNKNOWN" end)}' \
  | jq -s 'from_entries' > "$WORK/pr-states.json"
[ -s "$WORK/pr-states.json" ] || echo '{}' > "$WORK/pr-states.json"
find "$WORK/checks" -type f -exec cat {} + 2>/dev/null \
  | jq -R 'split("\t") | {key:.[0], value:(.[1] // "unknown")}' \
  | jq -s 'from_entries' > "$WORK/checks.json"
[ -s "$WORK/checks.json" ] || echo '{}' > "$WORK/checks.json"
mark "PR state and check reads"

jq -R 'split("\t") | select(length >= 2) | {key:.[0], value:(.[1:] | join("\t"))}' "$WORK/declared.tsv" \
  | jq -s 'from_entries' > "$WORK/declared.json"

jq -r \
  --slurpfile selected "$WORK/selected.json" \
  --slurpfile checks "$WORK/checks.json" \
  --slurpfile lists "$WORK/lists.json" \
  --slurpfile prstates "$WORK/pr-states.json" \
  --slurpfile declared "$WORK/declared.json" \
  --slurpfile registry "$WORK/registry.json" \
  --arg viewer "$VIEWER" \
  --argjson stale "$MANUAL_STALE_DAYS" \
  --argjson width "$WIDTH" '
  def fit_to($w):
    gsub("\\s+"; " ")
    | if length <= $w then .
      else .[:($w - 1)] as $c
        | ([$c | match("[.?!] "; "g") | .offset] | last) as $s
        | if $s != null and $s >= ($w / 2) then $c[:($s + 1)] + " …"
          else ($c | rindex(" ")) as $sp | (if $sp != null and $sp > 0 then $c[:$sp] else $c end) + "…" end
      end;
  def fit: fit_to($width);
  def with_suffix($s): fit_to($width - ($s | length)) + $s;
  def detail($s): "  " + fit_to($width - 2 - ($s | length)) + $s;
  def wrapped($s):
    ($width - 2 - ($s | length)) as $w
    | (gsub("\\s+"; " ") | reduce (split(" ")[] | select(. != "")) as $word ([];
        if length > 0 and ((.[-1] | length) + 1 + ($word | length)) <= $w then .[-1] += " " + $word
        else . + [$word] end)) as $all
    | (if ($all | length) > 3 then $all[:2] + [($all[2:] | join(" ") | fit_to($w))] else $all end) as $lines
    | range(0; $lines | length) as $i
    | (if $i == 0 then "- " else "  " end) + $lines[$i] + (if $i == ($lines | length) - 1 then $s else "" end);
  def age_text($d):
    if $d == null then null elif $d <= 0 then "open since today" elif $d == 1 then "open 1 day" else "open \($d) days" end;
  def flat: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
  def labeled($label):
    (flat | capture($label + ":\\s*(?<v>.*?)\\s*(?:(?:Options|Recommendation|Report):|$)") | .v | select(. != "")) // null;
  def question_part: flat | sub("\\s*(?:Options|Recommendation|Report):.*$"; "");
  def pr_urls: [scan("https://[^[:space:],\"<>)]+/(?:pull|-/merge_requests)/[0-9]+")];
  def short: gsub("\\s+"; " ") | if length > 90 then .[:89] + "…" else . end;
  def plural($n; $one; $many): "\($n) " + (if $n == 1 then $one else $many end);
  def project_of: if . == null or . == "" then null else (split("/") | map(select(. != "")) | .[-1]) end;
  def humanize: if test("\\s") then . else gsub("[-_]+"; " ") end;
  def plain_name($project):
    (. // "") | sub("^(Ship|Scout|SHIP|SCOUT):\\s*"; "")
    | (if $project != null then sub("^" + ($project | gsub("[^A-Za-z0-9]"; ".")) + ":\\s*"; ""; "i") else . end)
    | humanize;
  def findings($d): ($d | capture("(?<n>[0-9]+) finding") | .n | tonumber) // null;
  def is_pr_url: test("^https://[^[:space:]]+/(pull|-/merge_requests)/[0-9]+$");
  def declared_done_with_pr:
    test("^\\s*done(\\s*\\[[^]]*\\])*\\s*:") and test("https://[^[:space:]]+/(pull|-/merge_requests)/[0-9]+");
  def task_name: ((.backlog.title // "") as $t | if ($t | test("[^[:space:]]")) then $t else .id end);
  def task_project: ((.backlog.repo // .project // null) | project_of);
  def run_label($c):
    if $c.state == "working" and $c.source != "run-step" then {group:"working", status:"working"}
    elif $c.source == "run-step" and $c.state == "working" then {group:"validation", status:"validation run in progress"}
    elif $c.source == "run-step" and $c.state == "parked" then
      {group:"validation",
       status:(findings($c.detail // "") as $n
               | "validation stopped on " + (if $n == null then "a finding" else plural($n; "finding"; "findings") end) + ", waiting for an answer")}
    elif $c.state == "paused" then {group:"paused", status:"paused on purpose while it waits"}
    elif $c.state == "blocked" then {group:"stopped", status:"stuck and asking for help"}
    elif $c.state == "failed" then {group:"stopped", status:"failed"}
    else {group:"stopped", status:"stopped responding"} end;
  ([ $lists[0][] | .prs[] | {key:.url, value:.} ] | from_entries) as $open
  | ([ $lists[0][] | select(.ok | not) | .repo ]) as $failed_repos
  | ([ $lists[0][] | select(.ok and (.capped | not)) | .repo ]) as $complete_repos
  | $prstates[0] as $read
  | def live_state($u):
      if $open[$u] != null then "OPEN"
      elif $read[$u] != null then $read[$u]
      elif ((($u | capture("https://github\\.com/(?<r>[^/]+/[^/]+)/pull/") | .r) // "") as $r
            | ($complete_repos | index($r)) != null) then "GONE"
      else "UNKNOWN" end;
    ([ .tasks[] | select(.kind != "secondmate") ]) as $tasks
  | ([ $tasks[] | select(((.current_state.source // "") == "review-park") or (($declared[0][.id] // "") | declared_done_with_pr)) | .id ]) as $handed_in
  | ([ $tasks[] | select(.pr.url != null and .pr.source == "meta") | {key:.pr.url, value:.} ]
     + [ . as $snap | $tasks[] | . as $t
         | ([ $snap.backlog.records[] | select(.structured and .id == $t.id) | (.links // [])[] | select(is_pr_url) ] | unique[]?)
         | {key:., value:$t} ]
     + [ $tasks[] | select(.pr.url != null and .pr.source != "meta") | {key:.pr.url, value:.} ]
     + [ $tasks[] | . as $t | (.current_state.detail // "") | [scan("https://[^[:space:],\"<>)]+/(?:pull|-/merge_requests)/[0-9]+")][] | {key:., value:$t} ]
     | reverse | from_entries) as $task_by_url
  | ([ $tasks[]
       | select((.backlog.current_role // "worker") != "program")
       | select((.backlog.current_role // "worker") != "held" or .current_state.state == "working")
       | select(.current_state.state != "done")
       | select((. as $t | $handed_in | index($t.id)) == null)
       | . as $t | (task_project) as $project
       | {name:(task_name | plain_name($project)), project:$project} + run_label($t.current_state) ]
     + [ (.secondmate_current.records // [])[] | .active_children[]?
         | ((.repo // null) | project_of) as $project
         | {name:((.name // .id // "") | tostring | plain_name($project)), project:$project}
           + run_label({state:(.state // "working"), source:"", detail:(.doing // "")}) ]) as $running
  | ([ .backlog.records[] | select(.structured and .hold_bucket == "live")
       | ([ (.links // [])[] | select(is_pr_url) ] | unique) as $urls
       | ($urls | map({url:., state:live_state(.)})) as $checked
       | ((.hold_reason // "") | if test("[^[:space:]]") then . else "captain decision pending" end) as $reason
       | {question:(.title + ": " + ($reason | question_part)),
          age:age_text(.hold_age_days), local:true,
          options:($reason | labeled("Options")),
          recommendation:($reason | labeled("Recommendation")),
          report:($reason | labeled("Report")),
          urls:$checked,
          settled:(($checked | length) > 0 and all($checked[]; .state == "MERGED" or .state == "CLOSED" or .state == "GONE"))} ]
     + [ (.secondmate_current.records // [])[] | .decisions_open[]?
         | select(.source == "backlog" and .verb == "captain-hold" and (.hold_bucket // "live") == "live")
         | {question:(.question // ((.summary // .id) + ": " + (.reason // "captain decision pending"))), urls:[], settled:false} ]) as $holds
  | ([ $holds[] | select(.settled | not) ]) as $live_holds
  | ([ $holds[] | select(.settled) ]) as $stale_holds
  | ([ $task_by_url | keys[] ]) as $task_urls
  | ([ $selected[0][]
       | . as $p
       | ($checks[0][$p.url] // "unknown") as $ck
       | ($task_by_url[$p.url]) as $t
       | (if $t == null then false else (($handed_in | index($t.id)) != null or $t.current_state.state == "done") end) as $finished
       | ($t.current_state // {}) as $c
       | {url:$p.url, number:$p.number, project:$p.project,
          what:(if $t != null then ($t | task_name | plain_name($t | task_project)) else $p.title end),
          status:(if $ck == "failing" then "failed check"
                  elif $p.draft then "draft"
                  elif ($finished | not) and $c.source == "run-step" and ($c.state == "working" or $c.state == "parked") then "in validation"
                  elif $ck == "pending" then "in validation"
                  elif $p.mergeable == "CONFLICTING" then "merge conflict"
                  elif $ck == "passing" then "ready for merge"
                  elif $ck == "none" then "no CI checks"
                  else "checks could not be read" end)} ]
     | sort_by(.project, .number)) as $reviews
  | ([ .backlog.records[] | select(.structured and .kind == "manual" and (.state == "queued" or .state == "in_flight"))
       | ([ (.body_lines // [])[] | select(test("^Check:")) | sub("^Check:\\s*"; "") ] | .[0] // null) as $check
       | {title, age:.hold_age_days, empty:((.body_lines // []) | length == 0), check:$check,
          done:($check != null and any(($check | pr_urls)[]; live_state(.) as $s | $s == "MERGED" or $s == "CLOSED" or $s == "GONE"))} ]) as $manual
  | ([ $task_urls[] | select(live_state(.) == "UNKNOWN") ] | unique) as $unchecked
  | ([ $task_urls[] | select(live_state(.) as $s | $s == "MERGED" or $s == "CLOSED" or $s == "GONE") ] | unique | length) as $gone
  | ([ $registry[0][] | select(.repo == "") | .name + " (" + (if .reason == "" then "no local copy" else .reason end) + ")" ]) as $no_repo
  | [
      "Running now: " + plural($running | length; "worker"; "workers")
        + (if ($running | length) > 0 then
             " (" + ([ [["working","working"], ["validation","in validation"], ["paused","paused"], ["stopped","stopped or stuck"]][]
                       | . as $g | ([$running[] | select(.group == $g[0])] | length) as $n
                       | select($n > 0) | "\($n) \($g[1])" ] | join(", "))
             + ")" else "" end),
      (if ($running | length) == 0 then "Nothing is running now."
       else ($running[] | ("- " + .name + (if .project != null then " (" + .project + ")" else "" end) + ": " + .status) | fit) end),
      "",
      "Your decisions: " + plural($live_holds | length; "open decision"; "open decisions"),
      (if ($live_holds | length) == 0 then "No decisions are waiting on you."
       else ($live_holds[]
             | (if .age == null then "" else " (" + .age + ")" end) as $age
             | (.question | wrapped($age)),
               (if (.local | not) then empty
                elif .options == null or .recommendation == null then "  no details recorded"
                else ("Options: " + .options + " Recommendation: " + .recommendation | detail("")) end),
               (if .report == null then empty else ("Report: " + .report | detail("")) end)) end),
      (if ($stale_holds | length) > 0 then
         "",
         "Records to close: " + plural($stale_holds | length; "decision"; "decisions") + " whose linked PR is already merged or closed",
         ($stale_holds[] | ("- " + .question | fit) + "\n  "
           + ([.urls[] | .url + " is " + (if .state == "GONE" then "no longer open" else (.state | ascii_downcase) end)] | join("; ")))
       else empty end),
      "",
      "Your reviews: " + plural($reviews | length; "open PR"; "open PRs")
        + (if $gone > 0 then " (" + plural($gone; "recorded PR"; "recorded PRs") + " already merged or closed, left out)" else "" end),
      (if ($reviews | length) == 0 then "No PRs are waiting for your review."
       else ($reviews[] | "- " + .url + " (" + .project + ") - " + (.what | short) + ": " + .status) end),
      ($unchecked[] | "- " + . + ": could not check its state on GitHub"),
      (if ($failed_repos | length) > 0 then "Could not list open PRs for " + ($failed_repos | join(", ")) + "." else empty end),
      (if ($no_repo | length) > 0 then "PRs were not checked for " + ($no_repo | join(", ")) + "." else empty end),
      "",
      "Manual steps on you: " + plural($manual | length; "open step"; "open steps"),
      (if ($manual | length) == 0 then "None"
       else ($manual[]
             | ([age_text(.age), (if .age != null and .age >= $stale then "still needed?" else empty end)] | map(select(. != null))) as $notes
             | (if ($notes | length) == 0 then "" else " (" + ($notes | join(", ")) + ")" end) as $open_for
             | (if .done then " - probably done: confirm" else "" end) as $done
             | ("- " + .title | with_suffix($open_for)),
               (if .empty then "  no details recorded"
                elif .check == null then "  no check recorded"
                else ("Check: " + .check | detail($done)) end)) end)
    ]
  | .[]
' "$WORK/snap.json"
mark "total"
