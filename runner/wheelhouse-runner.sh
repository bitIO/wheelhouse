#!/usr/bin/env bash
# wheelhouse runner: delivers the next story of an `autopilot` epic with nobody watching.
#
# A plain program with no model in it. It picks the story, starts an agent session in
# herdr, waits for each phase with a timeout, then reads the outcome from GitHub (never
# from the terminal) and either merges the PR or labels the story `needs-human`.
# One story per run. See docs/runner.md.
#
# Bash 3.2 compatible, like setup/install.sh.
set -uo pipefail

REPO=""
WORKDIR=""
ENGINE="claude"
DRIVER="herdr"
STORY_TIMEOUT_MIN=30
DELIVER_TIMEOUT_MIN=90
CI_TIMEOUT_MIN=30
CI_POLL_SEC="${WHEELHOUSE_RUNNER_CI_POLL:-20}"

usage() {
  cat <<'EOF'
Usage: wheelhouse-runner.sh --repo OWNER/REPO --workdir DIR [options]

Delivers the next open story of the repo's open `autopilot` epic, unattended.
Optional: WHEELHOUSE_SESSION_TOKEN, a GitHub token limited to OWNER/REPO that the
agent session gets instead of yours.

  --repo OWNER/REPO       GitHub repository to work on
  --workdir DIR           local clone of that repository, where the agent runs
  --story-timeout MIN     limit for /story (default 30)
  --deliver-timeout MIN   limit for /deliver (default 90)
  --ci-timeout MIN        limit for the PR's checks (default 30)
  -h, --help              show this help
EOF
}

# value OPTION ARGS...: fail on an option given without a value.
value() {
  if [ $# -lt 2 ]; then
    printf 'missing value for %s\n' "$1" >&2
    usage >&2
    exit 2
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo) value "$@"; REPO=$2; shift 2 ;;
    --workdir) value "$@"; WORKDIR=$2; shift 2 ;;
    --story-timeout) value "$@"; STORY_TIMEOUT_MIN=$2; shift 2 ;;
    --deliver-timeout) value "$@"; DELIVER_TIMEOUT_MIN=$2; shift 2 ;;
    --ci-timeout) value "$@"; CI_TIMEOUT_MIN=$2; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    *) printf 'unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
done
if [ -z "$REPO" ] || [ -z "$WORKDIR" ]; then
  usage >&2
  exit 2
fi
for t in "$STORY_TIMEOUT_MIN" "$DELIVER_TIMEOUT_MIN" "$CI_TIMEOUT_MIN"; do
  case "$t" in '' | *[!0-9]* | 0*) printf 'timeouts must be whole minutes, 1 or more (got "%s")\n' "$t" >&2; exit 2 ;; esac
done
SESSION_TOKEN=${WHEELHOUSE_SESSION_TOKEN:-}
if [ -z "$SESSION_TOKEN" ]; then
  printf '[runner] warning: no WHEELHOUSE_SESSION_TOKEN, so the session uses your own GitHub access\n' >&2
fi

log() { printf '[runner] %s\n' "$*" >&2; }

# fail MESSAGE: a problem with the runner itself (gh, arguments), not with the story: exit 2.
fail() {
  log "error: $*"
  exit 2
}

# json_field KEY: the first string value of "KEY" in the JSON on stdin (herdr prints compact JSON).
json_field() { grep -o "\"$1\" *: *\"[^\"]*\"" | head -n 1 | sed 's/.*: *"\(.*\)"$/\1/'; }

# runner_comment OUTCOME DETAIL: the comment the runner leaves on the story.
runner_comment() {
  printf '**Runner** · engine: %s · driver: %s · outcome: %s\n\n%s\n' "$ENGINE" "$DRIVER" "$1" "$2"
}

# escalate DETAIL [CLOSING]: label the story `needs-human`, say why, and stop. CLOSING defaults to "Nothing was merged."
escalate() {
  local tail="${2:-Nothing was merged.}"
  gh label create needs-human -R "$REPO" --color D93F0B --description "The runner stopped and needs a human" >/dev/null 2>&1 || true
  gh issue edit "$STORY" -R "$REPO" --add-label needs-human >/dev/null
  gh issue comment "$STORY" -R "$REPO" --body "$(runner_comment needs-human "$1 $tail")" >/dev/null
  log "story #$STORY: needs-human: $1"
  exit 1
}

# trusted N: true if issue N was written by the repo's owner, a member or a collaborator.
# Anyone can open an issue on a public repo; the runner never acts on theirs.
trusted() {
  local assoc
  assoc=$(gh api "repos/$REPO/issues/$1" --jq .author_association) || fail "gh could not read issue #$1"
  case "$assoc" in OWNER | MEMBER | COLLABORATOR) return 0 ;; esac
  log "skipping #$1: written by an outsider ($assoc)"
  return 1
}

# 1. The epic: the oldest open issue labeled `autopilot` that a trusted author wrote.
epics=$(gh issue list -R "$REPO" --label autopilot --state open --json number --jq 'map(.number) | sort | .[]') ||
  fail "gh could not list the issues of $REPO (auth or network?)"
EPIC=""
for n in $epics; do
  if trusted "$n"; then
    EPIC=$n
    break
  fi
done
if [ -z "$EPIC" ]; then
  log "no open autopilot epic in $REPO: nothing to do"
  exit 0
fi

# 2. The story: the first unticked one in the epic's list that is open and not waiting for a human.
STORY=""
epic_body=$(gh issue view "$EPIC" -R "$REPO" --json body --jq .body) || fail "gh could not read epic #$EPIC"
for n in $(printf '%s\n' "$epic_body" | sed -n 's/^- \[ \] #\([0-9][0-9]*\).*/\1/p'); do
  info=$(gh issue view "$n" -R "$REPO" --json state,labels --jq '.state + " " + ([.labels[].name] | join(","))') ||
    fail "gh could not read story #$n"
  case "$info" in OPEN*) ;; *) continue ;; esac
  case ",${info#* }," in *,needs-human,*) continue ;; esac
  trusted "$n" || continue
  STORY=$n
  break
done
if [ -z "$STORY" ]; then
  log "epic #$EPIC has no open story left"
  exit 0
fi
log "epic #$EPIC: delivering story #$STORY"

# 3. The session: Claude Code in a new herdr workspace, /story then /deliver, each with a timeout.
if ! herdr status server --json >/dev/null 2>&1; then
  escalate "herdr does not answer (\`herdr status server\` failed), so no session was started. Start herdr on the runner's machine and run again."
fi
# With a limited token, the session gets it for gh and for git (the credential helper is reset to gh's).
if [ -n "$SESSION_TOKEN" ]; then
  ws=$(herdr workspace create --cwd "$WORKDIR" --label "wheelhouse #$STORY" --no-focus \
    --env "GH_TOKEN=$SESSION_TOKEN" --env GIT_CONFIG_COUNT=2 \
    --env GIT_CONFIG_KEY_0=credential.helper --env GIT_CONFIG_VALUE_0= \
    --env GIT_CONFIG_KEY_1=credential.helper --env "GIT_CONFIG_VALUE_1=!gh auth git-credential" 2>&1)
  rc=$?
else
  ws=$(herdr workspace create --cwd "$WORKDIR" --label "wheelhouse #$STORY" --no-focus 2>&1)
  rc=$?
fi
[ "$rc" -eq 0 ] || escalate "herdr could not create a workspace: $(printf '%s' "$ws" | head -c 300)"
WS_ID=$(printf '%s' "$ws" | json_field workspace_id)
PANE=$(printf '%s' "$ws" | json_field pane_id)
# Unique per run: a workspace kept after a needs-human still holds the previous run's agent name.
AGENT="wh-$STORY-$(date +%s)"

# herdr waits for the new shell itself. A first-run dialog of the engine ends in agent_not_ready.
out=$(herdr agent start "$AGENT" --kind "$ENGINE" --pane "$PANE" -- --dangerously-skip-permissions 2>&1) ||
  escalate "Claude Code did not start in herdr pane $PANE (herdr: $(printf '%s' "$out" | json_field code)). A first-run dialog may be waiting there."

# stopped_by_session: true if the session labeled the story `needs-human` when it stopped.
stopped_by_session() {
  local labels
  labels=$(gh issue view "$STORY" -R "$REPO" --json labels --jq '[.labels[].name] | join(",")') ||
    fail "gh could not read story #$STORY"
  case ",$labels," in *,needs-human,*) return 0 ;; esac
  return 1
}

# phase COMMAND TIMEOUT_MIN: send the command, wait until the agent settles, and stop on anything but a clean finish.
phase() {
  local out
  if ! out=$(herdr agent prompt "$AGENT" "$1 #$STORY unattended" --wait --timeout $(($2 * 60000)) 2>&1); then
    local stopped="The runner sent it Escape to stop it, but couldn't confirm it stopped: check the pane before touching the clone."
    herdr agent send-keys "$AGENT" Escape >/dev/null 2>&1 || stopped="It could not be interrupted and may still be running."
    escalate "\`$1\` did not finish (herdr: $(printf '%s' "$out" | json_field code), limit $2 min) in $AGENT, workspace $WS_ID. $stopped"
  fi
  if [ "$(printf '%s' "$out" | json_field agent_status)" = blocked ]; then
    escalate "\`$1\` is waiting at a question or an approval in $AGENT, workspace $WS_ID."
  fi
  if stopped_by_session; then
    escalate "The session stopped during \`$1\` and explained why on this issue."
  fi
}
phase /story "$STORY_TIMEOUT_MIN"
phase /deliver "$DELIVER_TIMEOUT_MIN"

# 4. The outcome, from GitHub only: an open PR that closes the story, with green checks.
# Only PRs from a branch of this repo count: anyone can open a fork PR that says "Closes #n".
PRS=$(gh pr list -R "$REPO" --state open --json number,isCrossRepository,closingIssuesReferences \
  --jq "map(select(.isCrossRepository == false and any(.closingIssuesReferences[]; .number == $STORY and ((.repository.owner.login + \"/\" + .repository.name) | ascii_downcase) == (\"$REPO\" | ascii_downcase)))) | .[].number") ||
  fail "gh could not list the PRs of $REPO"
# shellcheck disable=SC2086 # split the PR numbers into words on purpose
set -- $PRS
[ $# -gt 0 ] || escalate "The session ended without an open PR that closes #$STORY."
[ $# -eq 1 ] || escalate "More than one open PR closes #$STORY ($*): the runner won't guess which one."
PR=$1

# The checks and the merge must be about the same commit: capture it first.
HEAD_SHA=$(gh pr view "$PR" -R "$REPO" --json headRefOid --jq .headRefOid) || fail "gh could not read PR #$PR"
deadline=$(($(date +%s) + CI_TIMEOUT_MIN * 60))
while :; do
  # Checks of the captured commit, not of whatever the PR's head is now: check runs plus commit statuses.
  # Every page counts (--paginate runs the filter per page). A failed read stops the run: no merge on half the picture.
  runs=$(gh api --paginate "repos/$REPO/commits/$HEAD_SHA/check-runs" --jq '[.check_runs[] |
      if .status != "completed" then "pending"
      elif (.conclusion == "success" or .conclusion == "neutral" or .conclusion == "skipped") then "pass"
      else "fail" end] | join(" ")') || fail "gh could not read the check runs of $HEAD_SHA"
  statuses=$(gh api --paginate "repos/$REPO/commits/$HEAD_SHA/status" --jq '[.statuses[] |
      if .state == "success" then "pass" elif .state == "pending" then "pending" else "fail" end] | join(" ")') ||
    fail "gh could not read the commit statuses of $HEAD_SHA"
  buckets=" $(printf '%s %s' "$runs" "$statuses" | tr '\n' ' ') "
  case "$buckets" in
    *" fail "* | *" cancel "*) escalate "CI is red on PR #$PR." ;;
    *" pending "*) ;;
    *" pass "*) break ;;
  esac
  [ "$(date +%s)" -lt "$deadline" ] ||
    escalate "The checks on PR #$PR did not pass within $CI_TIMEOUT_MIN min (or none were reported)."
  sleep "$CI_POLL_SEC"
done

# 5. Merge exactly the commit whose checks passed, confirm it, then tick, close and report.
now_sha=$(gh pr view "$PR" -R "$REPO" --json headRefOid --jq .headRefOid) || fail "gh could not read PR #$PR"
[ "$now_sha" = "$HEAD_SHA" ] || escalate "PR #$PR got new commits while its checks ran."
# A person may have put the story on hold while the checks ran.
if stopped_by_session; then
  escalate "Someone labeled #$STORY \`needs-human\` while its checks ran."
fi
gh pr merge "$PR" -R "$REPO" --squash --match-head-commit "$HEAD_SHA" >/dev/null ||
  escalate "\`gh pr merge $PR\` failed (the PR may have changed after its checks passed)."
[ "$(gh pr view "$PR" -R "$REPO" --json state --jq .state)" = MERGED ] ||
  escalate "PR #$PR was accepted for merging but is not merged yet (a merge queue?)." \
    "GitHub may still merge it on its own: check PR #$PR before doing anything."
body=$(gh issue view "$EPIC" -R "$REPO" --json body --jq .body) ||
  escalate "Could not read epic #$EPIC to tick #$STORY." "PR #$PR is already merged; finish the bookkeeping by hand."
ticked=$(printf '%s\n' "$body" | sed "s/^- \[ \] #$STORY\$/- [x] #$STORY/; s/^- \[ \] #$STORY\([^0-9]\)/- [x] #$STORY\1/")
if [ -n "$body" ] && [ "$ticked" != "$body" ]; then
  gh issue edit "$EPIC" -R "$REPO" --body "$ticked" >/dev/null || escalate "Could not tick #$STORY in epic #$EPIC." "PR #$PR is already merged; finish the bookkeeping by hand."
fi
if [ "$(gh issue view "$STORY" -R "$REPO" --json state --jq .state)" != CLOSED ]; then
  gh issue close "$STORY" -R "$REPO" >/dev/null || escalate "Could not close #$STORY." "PR #$PR is already merged; finish the bookkeeping by hand."
fi
gh issue comment "$STORY" -R "$REPO" --body "$(runner_comment merged "PR #$PR merged (squash) with its checks green. Ticked in epic #$EPIC.")" >/dev/null ||
  log "story #$STORY: merged, but the outcome comment failed"
herdr workspace close "$WS_ID" >/dev/null 2>&1 || true
log "story #$STORY: merged PR #$PR"
