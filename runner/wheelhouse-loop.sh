#!/usr/bin/env bash
# wheelhouse loop: runs wheelhouse-runner.sh once for each repository in a list, so one
# scheduled job (launchd, cron) serves every repository in autopilot. See docs/runner.md.
#
# List file (default ~/.config/wheelhouse/repos): one "OWNER/REPO /path/to/clone" per line;
# blank lines and lines starting with # are ignored.
# Env file (default ~/.config/wheelhouse/env), sourced first if present: e.g. export GH_TOKEN=...
#
# Bash 3.2 compatible, like setup/install.sh.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
LIST=${1:-${WHEELHOUSE_REPOS:-$HOME/.config/wheelhouse/repos}}
ENV_FILE=${WHEELHOUSE_ENV_FILE:-$HOME/.config/wheelhouse/env}

if [ -f "$ENV_FILE" ]; then
  # shellcheck disable=SC1090 # the env file is the user's own
  . "$ENV_FILE"
fi
if [ ! -f "$LIST" ]; then
  printf '[loop] no repository list at %s\n' "$LIST" >&2
  exit 2
fi

status=0
while read -r repo dir _; do
  case "$repo" in '' | '#'*) continue ;; esac
  printf '[loop] %s (%s)\n' "$repo" "$dir" >&2
  # A session leaves the clone on its story branch: go back to the default branch and update it.
  default=$(git -C "$dir" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)
  default=${default#origin/}
  if ! git -C "$dir" checkout -q "${default:-main}" || ! git -C "$dir" pull -q --ff-only; then
    printf '[loop] %s: could not update %s, skipped\n' "$repo" "$dir" >&2
    status=1
    continue
  fi
  bash "$HERE/wheelhouse-runner.sh" --repo "$repo" --workdir "$dir" </dev/null || status=1
done <"$LIST"
exit "$status"
