---
name: glance
description: Give the captain a one-screen summary of what is running now, the decisions waiting on the captain, the PRs waiting for the captain's review, and the manual steps waiting on the captain, checked against live GitHub state. Use when the captain invokes /glance or asks what is going on right now.
user-invocable: true
metadata:
  internal: true
---

# glance

Run `bin/fm-glance.sh` once and read its complete output.
Its header owns which records it reads, how it checks each PR on GitHub, and every rule for what each part includes or leaves out.

Relay the output to the captain in chat as the four parts it prints (Running now, Your decisions, Your reviews, Manual steps on you), in the same order, with each count line.
Manual steps are the backlog items of kind `manual` that firstmate files, in the shape `docs/configuration.md` "Record shapes" owns, whenever it asks the captain to run something by hand.
PR review and merge are not manual steps, testing steps are never filed as manual, and the part reads None when there are none.
Keep every PR URL exactly as printed.
Keep the "Records to close" list when it is present, because it shows decisions whose linked PR already ended.
Keep each age, detail line, and "still needed?", "probably done: confirm", or "no details recorded" mark, because they show which records may be stale or thin.
Rewrite any remaining internal term under `AGENTS.md` section 9 before sending, and keep the reply to one screen.

Do not add facts from other sources, re-check PRs, or recap the session.
This skill is read-only: it never answers a decision, merges a PR, steers a worker, or changes a record.
If the command refuses, report its message in plain words and stop.
