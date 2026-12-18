# Runner (unattended delivery)

> **Experimental.** This is the walking skeleton of [#33](https://github.com/bitIO/wheelhouse/issues/33). Use it only on a throwaway repository until the merge guard (#37) and the protected paths (#38) land.

The runner delivers the next story of an epic with nobody watching. It is a plain shell program with no model in it: it picks the story, starts an agent session, waits, then reads the outcome from GitHub and either merges the PR or asks a human. Every judgment happens in the agent session it starts.

## What it does, once per run

1. Finds the repository's oldest open issue labeled `autopilot` (the epic).
2. Picks the first unticked story in the epic's list that is open and not labeled `needs-human`.
3. Opens a herdr workspace in your clone, starts Claude Code there, and sends `/story #<n> unattended`, then `/deliver #<n> unattended`, each with a timeout.
4. Looks on GitHub for an open PR that closes the story and waits for its checks.
5. Green: merges it (squash), ticks the story in the epic, closes the story and comments. Anything else (red checks, no PR, herdr down, a timeout): merges nothing, labels the story `needs-human` and comments the reason.

It never reads the terminal to decide: Claude Code may draw on the alternate screen, so GitHub is the only source of truth.

## Requirements

- `gh`, authenticated with push and merge rights on the repository.
- Optional: a [fine-grained token](https://github.com/settings/personal-access-tokens/new) limited to that one repository, with read and write access to Contents, Issues and Pull requests, exported as `WHEELHOUSE_SESSION_TOKEN`. The agent session gets it as `GH_TOKEN` (git uses it too), so the session cannot reach your other repositories. Optional for now: without it, the runner warns and the session uses your own GitHub access.
- [herdr](https://herdr.dev) with its server running (the app, or `herdr server`).
- Claude Code, signed in, with wheelhouse installed. Accept its first-run dialogs (folder trust, the bypass-permissions warning) once by hand in the clone: a waiting dialog stops the run with `needs-human`.
- A local clone of the repository, on its default branch.
- The repository's CI runs on pull requests: the runner merges only with green checks.

## Usage

```bash
runner/wheelhouse-runner.sh --repo OWNER/REPO --workdir /path/to/clone
```

| Option | Default | Meaning |
|---|---|---|
| `--story-timeout MIN` | 30 | Limit for `/story` |
| `--deliver-timeout MIN` | 90 | Limit for `/deliver` |
| `--ci-timeout MIN` | 30 | Limit for the PR's checks |

The session runs in a herdr workspace named `wheelhouse #<n>`: open herdr to watch it live. The workspace is closed after a merge and kept after a `needs-human`, so you can see where it stopped.

## Running it on a schedule

`runner/wheelhouse-loop.sh` runs the runner once for each repository in a list, so one scheduled job serves every repository in autopilot.

1. List the repositories in `~/.config/wheelhouse/repos`, one `OWNER/REPO /path/to/clone` per line (`#` comments allowed). Each clone is put back on its default branch and pulled before its run.
2. Optional: put the environment the runs need in `~/.config/wheelhouse/env` (sourced first), for example `export GH_TOKEN=...` when your default `gh` account isn't the one for these repositories. Keep it `chmod 600`.
3. On macOS, a LaunchAgent runs the loop every 10 minutes. launchd never starts a second copy while one is still running, so it stays one story at a time. Save this as `~/Library/LaunchAgents/dev.wheelhouse.runner.plist`, with your paths:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.wheelhouse.runner</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>/Users/YOU/path/to/wheelhouse/runner/wheelhouse-loop.sh</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>/Users/YOU/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string></dict>
  <key>StartInterval</key><integer>600</integer>
  <key>StandardOutPath</key><string>/tmp/wheelhouse-runner.log</string>
  <key>StandardErrorPath</key><string>/tmp/wheelhouse-runner.log</string>
</dict>
</plist>
```

`PATH` must reach `gh`, `herdr`, `claude` and `git` (`command -v` each one to check). Start it with `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.wheelhouse.runner.plist`; stop everything with `launchctl bootout gui/$(id -u)/dev.wheelhouse.runner`. herdr must be running, and the Mac awake.

## The `unattended` argument

`story`, `deliver` and `verify`'s PR step accept `unattended`. With it, their checkpoints count as approved, the session commits and opens the PR itself, and it still stops on a STOP gate, a stop condition or a second FAIL. Without it, they behave as always.

## Safety, for now

- Claude Code starts with `--dangerously-skip-permissions`: the session can run **any command as your user on that machine**, not only in the clone. Prefer an isolated place (a container or a dedicated user).
- Outsiders can open issues and comment on a public repository, so the runner only acts on epics and stories written by the repository's owner, members or collaborators, and unattended sessions ignore everyone else's comments.
- The session's GitHub access is the limited token. The token is passed to herdr on its command line, so other users of the same machine could read it from the process list.
- The session and the runner share one GitHub token, so the merge check is advisory until #37.
- The runner touches only repositories with an open `autopilot` epic.
