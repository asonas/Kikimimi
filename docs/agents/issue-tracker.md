# Issue tracker: GitHub Issues

Issues and specs for this repo live in GitHub Issues on `asonas/Kikimimi`. Use the `gh` CLI for all operations.

If `gh` returns an authentication error, tell the user to run `gh auth login` and stop.

The repository is public: an issue's title, body, and comments are published. Use only fictional people and company names, and keep local paths, keys, and recordings out of them.

## Older issues in Linear

Issues before 2026-12-11 are in Linear (team `Asonas`, project `interview-recorder`, numbered `ASO-123`). Read one with the Linear MCP (`get_issue`) when a doc or commit cites it. File new issues only on GitHub.

## Conventions

- **Create an issue**: `gh issue create --title ... --body-file ... --label ...`.
- **Update an issue**: `gh issue edit <number>`. Read the current body first and apply your change to it, since the user edits issues too.
- **Read an issue**: `gh issue view <number> --comments`.
- **List issues**: `gh issue list`, filtered with `--label` and `--state` as needed.
- **Comment on an issue**: `gh issue comment <number>`.
- **Apply / remove labels**: `gh issue edit <number> --add-label ... --remove-label ...`. Check existing labels with `gh label list` and reuse them.
- **Sub-issues**: create the child, then link it with `gh api repos/asonas/Kikimimi/issues/<parent>/sub_issues -F sub_issue_id=<child's id>`. The id is the child's `id` field (`gh api repos/asonas/Kikimimi/issues/<child>`), not its number.
- **Blocking**: put `Blocked by #<number>` lines at the end of the body. A ticket is startable when every issue it names is closed.
- **Close**: comment with the explanation first, then `gh issue close <number> --reason completed` or `--reason "not planned"`.
- **Titles and bodies**: start the title with a verb, keep it short, and avoid the user-story format. Write the body in Japanese for the user. Use the `to-tickets` skill to file new tickets.

## When a skill says "publish to the issue tracker"

Create a GitHub issue on `asonas/Kikimimi`.

## When a skill says "fetch the relevant ticket"

Read it with `gh issue view`. The user will normally pass the number (e.g. `#12`) or the URL. An `ASO-123` identifier is an older Linear issue.

## Wayfinding operations

Used by `/wayfinder`. The **map** is a single parent issue with **child** issues as tickets.

- **Map**: a single issue labelled `wayfinder:map`, holding the Notes / Decisions-so-far / Fog body.
- **Child ticket**: a sub-issue of the map. Labels: `wayfinder:<type>` (`research`/`prototype`/`grilling`/`task`).
- **Blocking**: see **Blocking** under Conventions.
- **Frontier query**: list the map's open sub-issues (`gh api repos/asonas/Kikimimi/issues/<map>/sub_issues`), drop any with an open blocker or an assignee; first in map order wins.
- **Claim**: assign the issue to the user (`gh issue edit <number> --add-assignee @me`), the session's first write.
- **Resolve**: comment with the answer, close the issue as completed, then append a context pointer (gist + link) to the map's Decisions-so-far.
