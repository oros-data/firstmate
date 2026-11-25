#!/usr/bin/env bash
# fm-glance.sh - one-screen fleet summary checked against live GitHub state.
#
# Prints three parts in captain-facing plain language:
#   Running now   - one line per live worker: task name, project, and whether it
#                   is working, waiting on a validation run, or stopped
#                   responding. Finished workers, workers parked on a PR
#                   review, and workers whose current declared status line is
#                   done with a PR URL are left out; their PRs are review items.
#   Your decisions - every live captain hold with its question and options.
#                   A hold whose structured PR links are all merged or closed
#                   moves to a separate "Records to close" list, so a stale
#                   record is visible instead of shown as open or hidden.
#   Your reviews  - every PR a worker reported, from task records (meta pr=,
#                   the current-state line) and structured backlog links, that
#                   is still open on the forge, with its full URL, project, one
#                   line on what it does, and whether it is ready for merge
#                   (checks passed), ready for review (no CI checks, or its
#                   worker handed it in), still in validation, has a failed
#                   check, or has a conflict. A validation run parked only
#                   because the repository has no CI checks does not make a
#                   handed-in PR read as still in validation.
# Every part has a count line, and an empty part says so in one sentence.
#
# Facts come only from existing readers: bin/fm-bearings-snapshot.sh --json
# --include-prs --fields paths (workers, live captain holds, recorded PRs, live
# open-PR checks, status-log paths), bin/fm-crew-state.sh per worker (current
# state and its source), status_current_line from bin/fm-classify-lib.sh per
# worker (its current declared status line),
# bin/fm-tasks-axi.sh show per live hold and worker (structured PR links), and
# fm_pr_github_read_record from bin/fm-pr-lib.sh per PR (merged, closed, or
# open). A PR whose live state cannot be read stays listed with that fact; it is
# never silently dropped or shown as ready.
#
# Usage: fm-glance.sh [-h|--help]
#
# Environment:
#   FM_GLANCE_PR_TIMEOUT  seconds per live PR state read (default 20)
#   FM_GLANCE_WIDTH       maximum characters per line (default 200)
#
# Read-only apart from the snapshot's own observational cache refresh. Exits
# with the snapshot's status when the snapshot refuses, for example while the
# captain is away.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-pr-lib.sh"

usage() {
  sed -n '2,/^set -u$/s/^# \{0,1\}//p' "$0" | sed '$d'
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  '') ;;
  *) usage >&2; exit 2 ;;
esac

FM_GLANCE_PR_TIMEOUT=${FM_GLANCE_PR_TIMEOUT:-20}
case "$FM_GLANCE_PR_TIMEOUT" in ''|*[!0-9]*|0) FM_GLANCE_PR_TIMEOUT=20 ;; esac
FM_GLANCE_WIDTH=${FM_GLANCE_WIDTH:-200}
case "$FM_GLANCE_WIDTH" in ''|*[!0-9]*|0) FM_GLANCE_WIDTH=200 ;; esac

command -v jq >/dev/null 2>&1 || { echo "fm-glance: jq not found" >&2; exit 1; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-glance.XXXXXX") \
  || { echo "fm-glance: cannot create a temporary directory" >&2; exit 1; }
trap 'rm -rf "$WORK"' EXIT INT TERM

SNAP=$(FM_BEARINGS_IN_FLIGHT=100000 FM_BEARINGS_DECISIONS=100000 \
  FM_BEARINGS_RECORDED_PRS=100000 FM_BEARINGS_PR_LIMIT="${FM_BEARINGS_PR_LIMIT:-100}" \
  "$SCRIPT_DIR/fm-bearings-snapshot.sh" --json --include-prs --all-pr-repos --fields paths) || exit $?
printf '%s' "$SNAP" > "$WORK/snap.json"

declared_line() {  # <status-file> <kind>
  [ -n "$1" ] && [ -f "$1" ] || return 0
  bash -c '. "$1" || exit 1; status_current_line "$2" "$3"' _ "$SCRIPT_DIR/fm-classify-lib.sh" "$1" "$2" 2>/dev/null \
    | head -n 1
}

pr_urls_in() {
  grep -Eo 'https://[^[:space:],"<>)]+/(pull|-/merge_requests)/[0-9]+' || true
}

safe_name() {
  printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'
}

mkdir -p "$WORK/crew" "$WORK/declared" "$WORK/links" "$WORK/pr"

jq -r '(([.in_flight[] | {key:.id, value:.kind}] | from_entries) // {}) as $kinds
  | ((.paths // []) | map({key:.id, value:(.status // "")}) | from_entries) as $status
  | ([.in_flight[].id] + [.recorded_prs[].id]) | unique[] | select(test("/") | not)
  | [., ($kinds[.] // "ship"), ($status[.] // "")] | @tsv' "$WORK/snap.json" > "$WORK/crew-ids"
while IFS="$(printf '\t')" read -r id kind status_file; do
  [ -n "$id" ] || continue
  ( line=$("$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null | head -n 1) || line=''
    declared=$(declared_line "$status_file" "$kind") || declared=''
    printf '%s\t%s\n' "$id" "$line" > "$WORK/crew/$(safe_name "$id")"
    printf '%s\t%s\n' "$id" "$declared" > "$WORK/declared/$(safe_name "$id")" ) &
done < "$WORK/crew-ids"
wait

jq -r '([.in_flight[].id] + [.decisions_open[] | select(.owner == "(main)") | .id]) | unique[] | select(test("/") | not)' \
  "$WORK/snap.json" > "$WORK/link-ids"
while IFS= read -r id; do
  [ -n "$id" ] || continue
  ( show=$("$SCRIPT_DIR/fm-tasks-axi.sh" show "$id" --full 2>/dev/null) || show=''
    printf '%s\n' "$show" | sed -n 's/^[[:space:]]*links:[[:space:]]*//p' | head -n 1 | pr_urls_in \
      | while IFS= read -r url; do printf '%s\t%s\n' "$id" "$url"; done \
      > "$WORK/links/$(safe_name "$id")" ) &
done < "$WORK/link-ids"
wait

cat "$WORK"/crew/* 2>/dev/null > "$WORK/crew.tsv" || : > "$WORK/crew.tsv"
cat "$WORK"/declared/* 2>/dev/null > "$WORK/declared.tsv" || : > "$WORK/declared.tsv"
cat "$WORK"/links/* 2>/dev/null > "$WORK/links.tsv" || : > "$WORK/links.tsv"

{
  jq -r '.recorded_prs[] | [.id, .url] | @tsv' "$WORK/snap.json"
  while IFS="$(printf '\t')" read -r id line; do
    printf '%s\n' "$line" | pr_urls_in | while IFS= read -r url; do printf '%s\t%s\n' "$id" "$url"; done
  done < "$WORK/crew.tsv"
  jq -r '[.in_flight[].id] | .[]' "$WORK/snap.json" | while IFS= read -r id; do
    awk -F '\t' -v id="$id" '$1 == id' "$WORK/links.tsv"
  done
} | awk -F '\t' 'NF == 2 && !seen[$2]++' > "$WORK/reported.tsv"

jq -r '.decisions_open[] | select(.owner == "(main)") | .id' "$WORK/snap.json" | while IFS= read -r id; do
  awk -F '\t' -v id="$id" '$1 == id { print $2 }' "$WORK/links.tsv"
done > "$WORK/hold-urls"

read_pr_state() {
  local url=$1 out
  if ! fm_pr_url_parse "$url" || [ "$FM_PR_PROVIDER" != github ]; then
    printf 'UNKNOWN\n'
    return 0
  fi
  # shellcheck disable=SC2016
  out=$(fm_run_timed "$FM_GLANCE_PR_TIMEOUT" bash -c '
    . "$1" || exit 1
    fm_pr_github_read_record "$2" "$3" "$4" "$5" || exit 1
    printf "%s\n" "$FM_PR_RECORD_STATE"
  ' _ "$SCRIPT_DIR/fm-pr-lib.sh" "$FM_PR_HOST" "$FM_PR_OWNER" "$FM_PR_REPO" "$FM_PR_NUMBER" 2>/dev/null) || out=''
  case "$out" in
    OPEN|MERGED|CLOSED) printf '%s\n' "$out" ;;
    *) printf 'UNKNOWN\n' ;;
  esac
}

{ cut -f 2 "$WORK/reported.tsv"; cat "$WORK/hold-urls"; } | awk 'NF && !seen[$0]++' > "$WORK/all-urls"
n=0
while IFS= read -r url; do
  [ -n "$url" ] || continue
  n=$((n + 1))
  ( printf '%s\t%s\n' "$url" "$(read_pr_state "$url")" > "$WORK/pr/$n" ) &
done < "$WORK/all-urls"
wait
cat "$WORK"/pr/* 2>/dev/null > "$WORK/pr-states.tsv" || : > "$WORK/pr-states.tsv"

tsv_json() {  # <file> <key1> <key2>
  jq -R --arg a "$2" --arg b "$3" 'split("\t") | select(length >= 2) | {($a): .[0], ($b): (.[1:] | join("\t"))}' "$1" | jq -s '.'
}

tsv_json "$WORK/crew.tsv" id line > "$WORK/crew.json"
tsv_json "$WORK/declared.tsv" id line > "$WORK/declared.json"
tsv_json "$WORK/links.tsv" id url > "$WORK/links.json"
tsv_json "$WORK/reported.tsv" id url > "$WORK/reported.json"
tsv_json "$WORK/pr-states.tsv" url state > "$WORK/pr-states.json"

jq -r \
  --slurpfile crew "$WORK/crew.json" \
  --slurpfile declared "$WORK/declared.json" \
  --slurpfile links "$WORK/links.json" \
  --slurpfile reported "$WORK/reported.json" \
  --slurpfile prstates "$WORK/pr-states.json" \
  --argjson width "$FM_GLANCE_WIDTH" '
  def fit: gsub("\\s+"; " ") | if length > $width then .[:($width - 1)] + "…" else . end;
  def short: gsub("\\s+"; " ") | if length > 90 then .[:89] + "…" else . end;
  def plural($n; $one; $many): "\($n) " + (if $n == 1 then $one else $many end);
  def project_of: if . == null or . == "" then null else (split("/") | map(select(. != "")) | .[-1]) end;
  def humanize: if test("\\s") then . else gsub("[-_]+"; " ") end;
  def plain_name($project):
    (. // "") | sub("^(Ship|Scout|SHIP|SCOUT):\\s*"; "")
    | (if $project != null then sub("^" + ($project | gsub("[^A-Za-z0-9]"; ".")) + ":\\s*"; ""; "i") else . end)
    | humanize;
  def parse_crew:
    (split(" · ")) as $p
    | {state:(($p[0] // "") | sub("^state:\\s*"; "")),
       source:(($p[1] // "") | sub("^source:\\s*"; "")),
       detail:($p[2:] | join(" · "))};
  def findings($d): ($d | capture("(?<n>[0-9]+) finding") | .n | tonumber) // null;
  def declared_done_with_pr:
    test("^\\s*done(\\s*\\[[^]]*\\])*\\s*:") and test("https://[^[:space:]]+/(pull|-/merge_requests)/[0-9]+");
  ($crew[0] | map({key:.id, value:(.line | parse_crew)}) | from_entries) as $cs
  | ($declared[0] | map(select(.line | declared_done_with_pr) | {key:.id, value:true}) | from_entries) as $done_pr
  | ([$cs | to_entries[] | select(.value.source == "review-park") | {key, value:true}] | from_entries) as $parked
  | ($done_pr + $parked) as $handed_in
  | ($prstates[0] | map({key:.url, value:.state}) | from_entries) as $live
  | (.candidate_prs // [] | map({key:.url, value:.}) | from_entries) as $open
  | ([.in_flight[] | {key:.id, value:.}] | from_entries) as $rows
  | (.prs | tostring) as $pr_note
  | ([ .in_flight[]
       | . as $r
       | ($cs[$r.id] // {state:$r.state, source:"", detail:($r.doing // "")}) as $c
       | select($c.state != "done")
       | select($handed_in[$r.id] != true)
       | ($r.repo | project_of) as $project
       | {name:($r.name | plain_name($project)), project:$project,
          group:(if $c.state == "working" and $c.source != "run-step" then "working"
                 elif $c.source == "run-step" and ($c.state == "working" or $c.state == "parked") then "validation"
                 elif $c.state == "paused" then "paused"
                 else "stopped" end),
          status:(if $c.state == "working" and $c.source != "run-step" then "working"
                  elif $c.source == "run-step" and $c.state == "working" then "validation run in progress"
                  elif $c.source == "run-step" and $c.state == "parked" then
                    (findings($c.detail) as $n
                     | "validation stopped on " + (if $n == null then "a finding" else plural($n; "finding"; "findings") end) + ", waiting for an answer")
                  elif $c.state == "paused" then "paused on purpose while it waits"
                  elif $c.state == "blocked" then "stuck and asking for help"
                  elif $c.state == "failed" then "failed"
                  else "stopped responding" end)} ]) as $running
  | ([ .decisions_open[]
       | . as $d
       | ([ $links[0][] | select(.id == $d.id and $d.owner == "(main)") | .url ] | unique) as $urls
       | ($urls | map({url:., state:($live[.] // "UNKNOWN")})) as $checked
       | {question:($d.question // $d.summary // $d.id),
          urls:$checked,
          settled:(($checked | length) > 0 and all($checked[]; .state == "MERGED" or .state == "CLOSED"))} ]) as $holds
  | ([ $holds[] | select(.settled | not) ]) as $live_holds
  | ([ $holds[] | select(.settled) ]) as $stale_holds
  | ([ $reported[0][]
       | . as $p
       | ($live[$p.url] // "UNKNOWN") as $state
       | ($rows[$p.id]) as $row
       | ($cs[$p.id] // {state:"", source:"", detail:""}) as $c
       | ($open[$p.url]) as $o
       | ($handed_in[$p.id] == true or $c.state == "done") as $finished
       | ($p.url | capture("https://[^/]+/(?<path>.+)/(pull|-/merge_requests)/[0-9]+$") | .path | project_of) as $project
       | {url:$p.url, state:$state, project:$project,
          what:((($row.name // null) // $p.id) | plain_name(($row.repo // null) | project_of)),
          mark:(if $state == "UNKNOWN" then "could not check its state on GitHub"
                elif $o != null and $o.checks == "failing" then "a check failed"
                elif ($finished | not) and $c.source == "run-step" and ($c.state == "working" or $c.state == "parked") then "still in validation"
                elif $o != null and $o.checks == "pending" then "still in validation, checks running"
                elif $o != null and $o.mergeable == "CONFLICTING" then "has a merge conflict"
                elif $o != null and $o.checks == "passing" then "ready for merge"
                elif $o != null and $o.checks == "none" then "ready for review, the repository has no CI checks"
                elif $finished then "ready for review"
                else "open, checks not read" end)} ]) as $prs
  | ([ $prs[] | select(.state == "OPEN" or .state == "UNKNOWN") ]) as $reviews
  | ([ $prs[] | select(.state == "MERGED" or .state == "CLOSED") ] | length) as $gone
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
       else ($live_holds[] | ("- " + .question) | fit) end),
      (if ($stale_holds | length) > 0 then
         "",
         "Records to close: " + plural($stale_holds | length; "decision"; "decisions") + " whose linked PR is already merged or closed",
         ($stale_holds[] | ("- " + .question | fit) + "\n  " + ([.urls[] | .url + " is " + (.state | ascii_downcase)] | join("; ")))
       else empty end),
      "",
      "Your reviews: " + plural($reviews | length; "open PR"; "open PRs")
        + (if $gone > 0 then " (" + plural($gone; "reported PR"; "reported PRs") + " already merged or closed, left out)" else "" end),
      (if ($reviews | length) == 0 then "No PRs are waiting for your review."
       else ($reviews[] | "- " + .url + " (" + (.project // "unknown project") + ") - " + (.what | short) + ": " + .mark) end),
      (if ($pr_note | startswith("unavailable")) then "Live check details were not available: GitHub CLI not found." else empty end)
    ]
  | .[]
' "$WORK/snap.json"
