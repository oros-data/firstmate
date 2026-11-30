---
name: remote-backlog
description: Load before marking a task in the captain's remote project tracker done, postponed or canceled, before creating a tracker task, when the captain says done, postponed, canceled or new about a tracker task or a backlog item, before filing a backlog item that will not be dispatched now, and when the captain asks for a tracker review.
user-invocable: false
metadata:
  internal: true
---

# remote-backlog

The remote tracker is the durable queue for work that nobody runs now, so the local backlog stays small.
Firstmate makes every tracker call itself, through the tracker connector of its own session.
Workers never write the tracker, and no script can reach it.

## Provider

Read `config/remote-backlog` first; its single line names the provider.
The only supported provider is `zoho`, described in [`references/zoho.md`](references/zoho.md).
When the file is absent, empty, or names any other value, refuse the tracker action and tell the captain to write `zoho` as the only line of `config/remote-backlog`.
Never guess a provider.
[`docs/configuration.md`](../../../docs/configuration.md) "Remote backlog provider" owns the setting.

Private ids (portal, project, task lists, statuses, the captain's user id, and the map of repository or area to task list) live in the private reference `data/zoho-sync.md`, which firstmate rewrites.
Read it before every tracker call and never copy its ids into tracked files.

## Task list

Never create a task without an explicit task list.
Take the list from the captain's words, else from the private map of repository or area to list.
When neither gives exactly one list, ask the captain and create nothing.
The General list is never a default.
This rule fails closed: a missing or unclear list stops the create.

## Verbs

The captain names a task by its display id, by a local item, or by words.
Resolve words to one task with a name search and ask when more than one task matches.

- **done**: set the provider's done status.
  First add the PR URL or result to the description when firstmate has it.
  When follow-up steps for the captain are still open, keep the task open and add the step instead.
  Close the local twin, if any, with `done --pr` or `done --note`.
- **postponed** [until date] [why]: set the provider's postponed status and add one dated line at the top of the description, `Postponed until YYYY-MM-DD: <why>` or `Postponed, no date: <why>`.
  Close the local twin with a note; when firstmate must act on the date, keep the row and defer it with `hold --kind future --until` instead.
- **canceled** [why]: set the provider's canceled status and add `Canceled on YYYY-MM-DD: <why>`.
  Close the local twin with a note, and never leave a captain hold open on a canceled task: release it or answer it with the captain's words.
- **new** `<title>` [list] [owner] [priority] [dates]: search for duplicates, then create the task in English in the explicit task list.
  Set no priority and no dates unless the captain gives them.
  Add a local row only when firstmate dispatches the work now.

## Owners

- The captain says "for me" or names no one: the owner is the captain.
- The captain names another person: that person is the owner; resolve the name to one user id from the private reference or an existing task, and ask when it is unclear.
- The captain says "unassigned": create the task with no owner.

Ignore other people's existing tasks.
The only exception is a task that conflicts with work in progress or queued work: report the conflict to the captain and write to that task only with the captain's approval.

## Mapping and reverse link

A local item with a tracker twin carries one body line `Remote: <provider> <display id> <task id>`, for example `Remote: zoho ABC-T12 <19-digit task id>`.
The task id is the key; the display id is for people.
Write the line with `tasks-axi update --body-file ... --archive-body` after reading the current body.
While local work runs on a tracker task, the task description carries one line `firstmate: <local id>`.
Add it when the work is dispatched and remove it when the local item closes.

## What stays local

- Running work stays local, because spawn and cleanup need the local item; the tracker task mirrors its state and PR URL.
- A captain decision that gates running or next work stays a local captain hold; when a tracker task already exists, link it.
- A manual step for one of firstmate's PRs stays local.
- Queued work not dispatched soon, follow-ups, and ideas go to the tracker.
  Find or create the task, copy the essential body text into it, then close the local row with `done --note "moved to <provider> <display id> <task id>"`.
- A decision that gates no running work stays local until the captain says `send` it to remote-backlog.
  On `send`, create the tracker task under the explicit task list rules and copy the essential body text into it.
  Then close the local row with a note that names no `Remote:` link, keep no other record, and do not track it again.
  A later tracker fetch or review brings it back.
- Never file a local row whose only job is to create a tracker task.

## Duplicates

Before **new**, search open tasks by name with two or three distinctive words, in English and in the team's language.
Also check local rows with a `Remote:` line.
When a match exists, link to it instead of creating; when unsure, ask the captain with the candidate display id.

## Approval

Firstmate creates and updates tracker tasks without a permission prompt, because the captain allowed it.
The rules below still hold for other people's tasks, owner changes, batches and new lists.

No approval is needed for:

- the captain's own verb on one named task;
- status, dates, state text, and PR links on a task the captain owns;
- a **new** task the captain asked for, in an explicit list.

Ask the captain first for:

- any write to a task someone else owns, or to an unassigned task someone else created;
- an owner change on an existing task;
- a batch of more than about three tasks in one pass;
- a done or cancel that firstmate proposes without the captain's verb;
- a new task list.

Never delete a task, and never recreate a task to move it without the captain's word.

## Review

Review only when the captain asks; there is no scheduled pull and no reminder.

1. For each local row with a `Remote:` line whose task is closed or no longer exists, close the local row with the evidence.
2. List open tasks the captain owns that are past their end date, and postponed tasks whose date has passed, each with a proposed verb; the captain answers per task.
3. Report other people's new tasks only when they conflict with work in progress or queued work.

Write nothing else back to the private reference.

## Connector unreachable

When the session has no tracker connector, or a write is denied, do not guess.
Keep one local row `remote-backlog-outbox` of kind task whose body lists each pending tracker change on one line, such as `done <display id> <task id>: <evidence>`.
Tell the captain once.
Apply the lines and close the row when the connector works again.
