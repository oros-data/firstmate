# Zoho Projects provider

The tools are the Zoho Projects connector tools of the first mate's Claude session; load them through tool search when they are deferred.
Every id below comes from the private reference `data/zoho-sync.md`.

## Statuses

- done: `Done`.
- postponed: `Standby`.
- canceled: `Cancelled`.

Set a status by its id with `update_a_task` and `status: {"id": ...}`; a status name returns 400.
A closed status also sets the task to 100 % and fills `completed_on`; reopening means setting an open status.

## Tasks

- The display id is the task `prefix`, such as `ABC-T12`; the key is the 19-digit task `id`.
- `create_a_task` without a task list puts the task in General, so always pass the list id.
- There is no move: `update_a_task` with a task list does not move the task, so create it in the right list the first time.
- There is no delete; removals are the captain's.
- There are no comment tools; write progress and the reverse link into the description.
- A description edit replaces the whole description, so read the task first and write back the full text.
- Subtasks use `parental_info.parent_task_id`; there is no tool that lists subtasks.
- There are no bulk calls; make one call per task.
- `Resource Not Found` (code 6404) means the task was deleted.

## Owners

- The only safe owner shape is `[{"add":[{"zpuid":"<user id>"}]}]`; other shapes silently drop co-owners.
- Omit the owner for an unassigned task.
- There is no user-list tool; learn another person's user id from the private reference or from a task they own.

## Reads

- A task read is about 2 KB, so filter hard (status, owner, task list id, name `contains`, `created_time`) and extract with `jq`.
- Filters on the list name, milestone, or `last_modified_time` fail.
- `last_modified_time` is not an activity signal, because bulk edits touch many tasks.
- Firstmate's own tasks show `created_via` `api` and `created_by` the captain, because the connector acts as the captain.
