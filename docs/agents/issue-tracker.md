# Issue tracker: Forgejo

Issues and specs for this repo live as Forgejo issues in `capsule-corp/KioskCTL` (https://forgejo.nimbus.website). Use the Forgejo MCP tools (`mcp__forgejo__*`) for all operations.

## Conventions

- **Create an issue**: `create_issue` (owner `capsule-corp`, repo `KioskCTL`; labels, assignees and milestone can be set in the same call).
- **Read an issue**: `get_issue_by_index`, then `list_issue_comments`.
- **List issues**: `list_repo_issues` with state/label filters; `search_issues` searches across the org.
- **Blocking**: native issue dependencies. `add_issue_dependency` makes one issue depend on another; `list_issue_dependencies` / `list_issue_dependents` read the edges. A ticket is unblocked when every blocker is closed.
- **Comment on an issue**: `create_issue_comment`.
- **Apply / remove labels**: `add_issue_labels` / `remove_issue_labels` (by name or ID). Create missing labels with `create_repo_label`.
- **Close**: post the explanation with `create_issue_comment`, then `issue_state_change`.
- **Update title/body**: `update_issue`.

## House rules

- Every change starts from an issue and ends as a PR. Branches: `<agent-name>/<issue-number>-<short-name>`. Never push to `main`.
- Agents never merge; the owner merges after review and approval.
- Hand work to another agent with a `/handoff` comment on the issue or PR that @-mentions their Forgejo user.

## Pull requests as a triage surface

**PRs as a request surface: no.**

## When a skill says "publish to the issue tracker"

Create a Forgejo issue.

## When a skill says "fetch the relevant ticket"

Read it as in **Read an issue** above.

## Wayfinding operations

Used by `/wayfinder`. The **map** is a single issue with **child** issues as tickets.

- **Map**: a single issue labelled `wayfinder:map` holding the Notes / Decisions-so-far / Fog body.
- **Child ticket**: an issue with `Part of #<map>` at the top of its body, labelled `wayfinder:<type>` (`research`/`prototype`/`grilling`/`task`). Once claimed, assigned to the driving dev.
- **Blocking**: see above.
- **Frontier query**: list the map's open children, drop any with an open blocker or an assignee; first in map order wins.
- **Claim**: assign the issue (`update_issue`), the session's first write.
- **Resolve**: `create_issue_comment` with the answer, `issue_state_change` to close, then append a context pointer to the map's Decisions-so-far.
