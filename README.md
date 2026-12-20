# Conductor

Picks GitHub issues assigned to a runner account, works them with a coding agent in a git working tree, and opens a
pull request when the agent is done. Ash resources and domains for application data and the run status state machine
(`Conductor.Runs.Run`), Phoenix LiveView for the UI, [opencode](https://opencode.ai) (v2.6, `opencode serve`) for the
agent, and PostgreSQL for Conductor's application data.

```
Poller ─search─▶ Coordinator ──provision──▶ Workspace (mirror → clone → issue branch)
                    │  start_run / answer / message / abort    ▲
                    ▼                                          │ git push (agent)
         OpenCode.Runner ◀──HTTP + SSE──▶ opencode serve (OpenCode.Server: own config, data/opencode/opencode.db)
                    │ messages, live state          │ MCP: set_issue_status
                    ▼                               ▼
               Runs (Postgres, PubSub)       /mcp/opencode (Phoenix)
                    │
                    ▼
               LiveViews: / (runs), /runs/:id (transcript, questions), /config
```

## Setup

Start PostgreSQL before setup. By default, Conductor connects as `postgres` with password `postgres` on
`localhost:5432` (override with `PGUSER`, `PGPASSWORD`, `PGHOST`, and `PGPORT`). For example, to use a local PostgreSQL Unix
socket, set `PGHOST=/run/postgresql`.

```sh
mix setup
mix phx.server   # http://localhost:4000, and Conductor's own opencode server on 127.0.0.1:4096
```

Conductor uses the `opencode` executable on the `PATH` (tested with [2.6.4](https://github.com/anomalyco/opencode/releases/tag/v2.6.4)).
Run `opencode upgrade` to update it before starting Conductor. It starts its own server with its own config and
database under `data/opencode`, so its runs stay out of your own opencode history and ignore your global opencode
setup and the repositories' `.opencode/` config. That database holds its own logins, too: your own `opencode auth
login` does not reach it. Connect the providers Conductor should use (Claude Agent, OpenAI, OpenCode, ...) under
Providers on `/config`, with an API key, a sign-in in the browser, or another tool's login (Claude Code's for Claude
Agent), and remove them there. A provider's API key in the environment (`ANTHROPIC_API_KEY`, `OPENROUTER_API_KEY`,
...) works as well. The terminal still works, from the project root:

```sh
XDG_CONFIG_HOME=$PWD/data/opencode/xdg OPENCODE_DB=$PWD/data/opencode/opencode.db opencode auth login --standalone
```

Pick the head and per-complexity models, and their variants (reasoning effort), on `/config`. Leaving a variant at
`default` follows the provider's default, shown when the provider reports it.
Optional [missing-Size classifier suggestions](docs/complexity-classifier.md) are shadow-only and disabled by default.

### Local environment variables

In development, Dotenvy automatically loads `.env` from the project root when Conductor starts.
Copy the example and add your token:

```sh
cp .env.example .env
# Edit .env, then start normally:
mix phx.server
```

`.env` is ignored by Git. Existing shell environment variables take precedence over `.env` values,
and the opencode server inherits the loaded variables. Restart Conductor after changing `.env`.
The file is optional and is not loaded in tests or production; use environment variables there.

Environment:

| Variable | Used for |
|---|---|
| `GITHUB_TOKEN` | Reading the project and its issues, moving issues between statuses, checking the pushed branch, opening and merging PRs, and the agent's `set_issue_status` tool. Needs read/write on projects, issues, pull requests and repository contents (classic token scopes `repo` and `project`) |
| `DATABASE_URL` | PostgreSQL connection URL in production |
| `CONDUCTOR_WORKSPACES` | Workspace root, default `~/conductor-workspaces` |
| `CONDUCTOR_RESOLVE_CONFLICTS` | Set to `true` to allow automatic conflict repairs and fresh Codex review requests for enabled projects. Defaults to `false`. |
| `CONDUCTOR_DATA` | Data directory, default `data`; opencode's config, database and sessions go to `<data>/opencode` |
| `CONDUCTOR_OPENCODE_URL` | Where Conductor's opencode server listens, default `http://127.0.0.1:4096` |
| `CONDUCTOR_OPENCODE_PASSWORD` | That server's password, generated at every start by default |

Git pushes use the machine's own git credentials (SSH agent or credential helper) for the repositories' clone URLs.

## How a run goes

1. Every minute the Poller reads the GitHub Project of each Conductor project and picks up the open issues of its
   repository that are assigned to the runner and in the pickup status. Issue `#12` of repository `shop` becomes run
   `shop-12-1` (`picked_up`). Relationships come first: an issue that is blocked by an open issue waits for it, and
   a sub-issue whose open parent is assigned to the runner is left to the parent's run.
2. Queued runs start by the issue's Priority in the project (the order of the field's options, issues without one
   last), the oldest first among equals. When a slot is free (`max_concurrent`; runs waiting for a human do not
   count), the Coordinator moves the issue to the active status, provisions `<root>/<repo>-issues/<number>` on
   `feature/<number>` or `bugfix/<number>` (issue type or label "bug") from staging (else main), runs the setup
   script once, and sends `start_run` with the rendered prompt.
3. The run is an opencode session (`ses_cdr…`, agent `conductor` on the head model). The head agent hands the
   sub-issues to background `subagent` calls (one child session per sub-issue) on the run's own subagents,
   `cdr-<run>-low|medium|high`, whose models follow the sub-issue's Size in the project (XS and S low, M medium, the
   rest high; "blocked by" dependencies decide the order). A subagent can delegate part of its work one level
   further to another of the run's agents. The head moves sub-issues to the active and the done status
   with `conductor_set_issue_status`, an MCP tool Phoenix serves (done also closes the sub-issue), tests, commits,
   pushes, and ends with `DONE` or `FAILED: reason`. Its `question` tool asks a human: the form appears on the run
   page and the agent waits for the reply. A final message without a verdict also becomes a question, whose answer
   starts another turn. A message typed while the agent works is steered into its next step.
4. On `DONE` the Coordinator checks the branch was pushed, opens (or finds) the PR (`Closes #12`), and moves the
   issue to the hand-off status. The run displays **In review** (`completed` internally), with its prompt still available.
5. Review feedback resumes the same run, conversation, workspace, branch and PR, displaying **In progress**.
   It needs a free concurrency slot and the original workspace. Closed or merged PRs cannot be resumed.
6. Each poll checks review PRs. If a GitHub Project workflow moved an open issue from the hand-off status back
   to active after the PR opened, the poll restores the hand-off status. Manual moves are left alone.
   For enabled projects, Conductor [automatically merges clean Codex reviews](#automatic-merges).
   A confirmed merge marks the run **Done** (`merged`) and removes the prompt.
7. A failed run that got to work can **Continue** in the same conversation and workspace: empty, the agent picks up
   where it stopped (opencode's resume, as after a provider error); with a message, the agent reads it first, which an
   agent that ended with `FAILED` needs. **Retry** instead starts a fresh attempt as `shop-12-2` in a new
   conversation. Only failed or merged workspaces are pruned after `prune_days`, so review workspaces remain
   available; a pruned workspace cannot continue.

### Automatic merges

On each poll, Conductor checks the run's recorded PR against the expected repository, branch and base.
The issue must be open and in the hand-off status. To hold a PR for manual review, mark it as a draft
or move the issue out of the hand-off status.

The Codex connector bot's structured review summary must report a completed code review with no findings
for the current commit. If a security review runs, it must also pass on that commit. A thumbs-up alone
cannot trigger a merge. After pushing changes, request a new Codex review if the repository doesn't
trigger one automatically.

GitHub must report a clean merge state with no pending review requests, requested changes, unresolved
threads or unsuccessful checks. Conductor requests a merge commit and supplies the reviewed SHA so
GitHub can reject the merge if the branch changes. A rejected merge leaves the run in review.

### Automatic Codex fixes

Under **Config**, edit the project and select **Fix Codex review findings automatically**.
This is off by default and independent of merge conflict resolution. It applies to open and
future PRs on the next poll.

When a completed Codex review flags the current commit, Conductor sends the findings together
to the original agent. Only unresolved Codex findings from that commit with no replies qualify.
Human discussions, drafts, manual holds and pending checks pause automation. Conductor waits
for a free slot and a clean checkout of the reviewed branch. The run header shows progress.

The agent is asked to reproduce the issues, add regression tests, run the repository checks and
push to the same branch. Conductor records each attempt to avoid repeating work on an unchanged
commit. Once GitHub shows the agent's new commit, Conductor requests a fresh review if one hasn't
started. A new review can trigger another round of fixes.

After a clean review of the fix, Conductor can resolve the original Codex threads it sent to
the agent if they still have no replies. It rechecks GitHub before each resolution and again
before merging. All the usual [merge checks](#automatic-merges) still apply.

### Merge conflicts

The run header shows when GitHub reports a conflict with the base branch. Once the other review
checks pass, choose **Resolve conflict** to authorize one repair of the reviewed commit. If the
branch changes before the agent starts, that approval won't carry over to the new commit.

To automate this for open and future PRs, edit the project under **Config**, select
**Resolve merge conflicts automatically** and save. This takes effect on the next poll.
`CONDUCTOR_RESOLVE_CONFLICTS=true` enables repairs for all enabled projects regardless of the
individual project setting.

Conductor reuses the original workspace and conversation. It waits for a free slot and checks the
branch, origin, reviewed commit and working tree before starting the agent. A manual hold or draft
pauses repairs.

The agent fetches the base, resolves the conflict, runs the configured checks and pushes to the
existing feature branch. Conductor records each attempt so polling cannot keep restarting an
unchanged commit. If the resolution needs a decision, answer the agent on the run page.

When the new PR head matches the local checkout and includes both commits, Conductor posts
`@codex review` once if the previous review is still the latest. Only a fresh clean review of the
new head can allow a merge.

## Project and session data

The project's fields must be single-select fields named `Status`, `Size` and `Priority`, as in GitHub's templates.

The transcript is opencode's own messages, stored as they come (`Conductor.Runs.Event`); what is streaming, running
shell output and queued messages travel only over PubSub. Failed compactions show on their conversation.

Crashes: opencode keeps every session, and the runner keeps what it must remember of a run (status, questions,
verdict, models) in the head session's metadata. When opencode restarts, the runner resumes the sessions it left
interrupted; a question form that went with the old process is withdrawn, and the agent asks again. When Phoenix
restarts, the Coordinator reconciles with the runner: runs it does not know are started again (`start_run` is
idempotent: Conductor picks the session and message ids), settled ones are handed off, open questions are kept.

## Tests

```sh
mix test   # ExUnit, with test/support/fake_open_code.ex standing in for the opencode server
```

`Conductor.OpenCode.Client` is the HTTP API Conductor uses; `Conductor.OpenCode.Runner` documents what it reports.
