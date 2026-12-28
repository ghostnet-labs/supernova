# GitHub Activity

GitHub Activity combines the 50 most recent events returned by GitHub for your
locally cloned repositories. The Feed, Summary, and open PRs tabs use the same
repositories. Install and start it with `gh-activity-bar --install`.

Discovery reads each immediate child's `origin` in `~/dev`, matching Worktree
Manager. Normal clones, bare clones, linked worktrees, HTTPS remotes, and SSH
aliases are supported; duplicate origins count once. The folder is rescanned
at each refresh. Each repo in the panel's menu has **Open in GitHub** and
**Reveal in Finder** actions. Finder selects all local checkouts of that repo.
The **All repos** filter opens a checklist that stays open for multiple selections,
with **Select All** and **Clear All** actions. All repositories are selected by
default; choices are remembered per clone folder and apply to Feed, Summary,
and PRs. Filtering uses cached pages and shows the newest 50 events across the
selected repos, without additional GitHub requests. So does **Hide bots**: the newer
events of bots leave room for those of people.
Use `gh-activity-bar --root PATH` to choose another folder. Before a folder is
chosen, `GH_ACTIVITY_BAR_ROOT`, `WORKTREE_MANAGER_ROOT`, and `TW_PROJECT_ROOT`
are checked in that order. Non-GitHub remotes are skipped.

The app uses saved `gh` credentials, including private repository access. A
repo owner's saved account takes precedence over the active account, without
switching the active CLI account. Inaccessible repositories are named in the
panel; other repositories still load. Without a login, the panel says to run
`gh auth login`. GitHub's Events API may delay or omit activity, so this is a
recent activity feed, not a complete audit log.
Logins stay in memory only. The app asks `gh` for them again after six hours,
at the next refresh once GitHub refuses one, and at every refresh without one.

Activity loads at startup and refreshes in the background every 15 minutes,
regardless of the selected tab or whether the panel is open. Wake and failed
checks share that cooldown, but one that could not reach GitHub is repeated as soon
as the network is back. Opening the panel and the refresh button check sooner,
once the last check is a minute old. Open PRs load with each refresh too. Without a
login they do so only while their tab is open, and otherwise once an hour. Set
`GH_ACTIVITY_BAR_INTERVAL` when installing to change the interval.
Each repository requests one page of up to 50 events,
with at most 16 requests in flight. ETags reuse unchanged responses.
Open PRs, missing PR titles, and who merged a PR come from GitHub's GraphQL API.
Without a login they come from its search API, which allows few requests a minute.
Each repository's newest 100 PRs show as they arrive. The previous list stays
beside them until the new one is complete. Later refreshes ask only for the number and
update time of every open PR, in one request per repository, and then for the details
of those that differ. The complete list loads again once a day, for new avatars and
logins, and whenever GitHub counts more or fewer open PRs than this finds.
Rate limits pause requests per account and API quota; secondary limits pause
all requests.

Historical badges use the status recorded in the event. Merge attribution is
verified against who merged the PR and when; without a login, up to four are
looked up per refresh. Unresolved rows show “Merge actor unavailable.” Shared GitHub
Octicons come from `../lib/octicons/`.
