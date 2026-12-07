#!/bin/bash
# Starts every Claude Code session by refreshing the GitHub issue cache and
# printing its index as session context (see AGENTS.md, "Tracking open
# work").
#
# A Claude Code on the web session is also prepared to work: a new one
# fast-forwards its checkout to origin/main (sync_new_web_session) and moves
# the local main branch there too (update_local_main), installs dependencies,
# and fetches the rest of the git history, since the clone starts shallow. A
# local session keeps whatever branch and commit it started on.
#
# Also run by OpenCode (`.opencode/plugins/issue-cache.ts`), which discards
# stdout and reads the cache's index file instead.
set -euo pipefail

cd "${CLAUDE_PROJECT_DIR:-.}"

# Reads the hook input's "source" field: startup, resume, clear or compact.
hook_source=""
if [ ! -t 0 ]; then
  hook_source="$(node -e 'let s = "";
process.stdin.on("data", (d) => { s += d; }).on("end", () => {
  try { console.log(JSON.parse(s).source ?? ""); } catch {}
});' 2>/dev/null || true)"
fi

# Fast-forwards a new web session's checkout, which can start behind
# origin/main. Runs only at startup, so a resumed session's work is never
# moved. A branch that exists on the remote follows its own remote copy; any
# other branch, such as a harness-assigned one, follows origin/main. It moves
# only when the tree is clean and the branch has no commits of its own;
# otherwise it prints how far behind the checkout is. Best-effort: any failure
# leaves the checkout as it is. Sets checkout_moved=1 when HEAD changes.
checkout_moved=0
sync_new_web_session() {
  local branch target before after behind
  branch="$(git symbolic-ref -q --short HEAD)" || { echo "Checkout is a detached HEAD; not syncing it." >&2; return 0; }
  if [ "$branch" != main ] && git ls-remote --exit-code --heads origin "$branch" >/dev/null 2>&1; then
    target="$branch"
  else
    target=main
  fi
  git fetch -q origin "+refs/heads/$target:refs/remotes/origin/$target" \
    || { echo "git fetch of $target failed; the checkout may be behind origin/$target." >&2; return 0; }
  behind="$(git rev-list --count "HEAD..origin/$target")"
  [ "$behind" -eq 0 ] && return 0
  if ! git merge-base --is-ancestor HEAD "origin/$target"; then
    echo "Warning: $branch has commits that origin/$target lacks and is $behind commits behind it; not syncing it."
    return 0
  fi
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    echo "Warning: $branch is $behind commits behind origin/$target, but has uncommitted changes; not syncing it."
    return 0
  fi
  before="$(git rev-parse HEAD)"
  git merge -q --ff-only "origin/$target" \
    || { echo "Fast-forward of $branch to origin/$target failed; it is $behind commits behind." >&2; return 0; }
  after="$(git rev-parse HEAD)"
  echo "Fast-forwarded $branch by $behind commits to origin/$target ($(git log -1 --format='%h %s' "$after"))."
  [ "$before" != "$after" ] && checkout_moved=1
  return 0
}

# Moves the local main branch to origin/main when it isn't checked out, so
# `git checkout -b <name> main` starts from current code. The checked-out
# branch is sync_new_web_session's job. It moves only a branch that
# origin/main descends from. Best-effort: any failure leaves the branch as it
# is.
update_local_main() {
  git fetch -q origin "+refs/heads/main:refs/remotes/origin/main" \
    || { echo "git fetch of main failed; the local main branch may be behind." >&2; return 0; }
  [ "$(git symbolic-ref -q --short HEAD || true)" = main ] && return 0
  if ! git show-ref --verify -q refs/heads/main; then
    git branch -q main origin/main || true
    return 0
  fi
  if ! git merge-base --is-ancestor main origin/main; then
    echo "Warning: the local main branch has commits that origin/main lacks; not updating it."
    return 0
  fi
  [ "$(git rev-parse main)" = "$(git rev-parse origin/main)" ] && return 0
  git branch -q -f main origin/main \
    && echo "Moved the local main branch to origin/main ($(git log -1 --format='%h %s' main))." \
    || echo "Could not move the local main branch; it may be behind origin/main." >&2
  return 0
}

if [ "${CLAUDE_CODE_REMOTE:-}" = "true" ] && [ "$hook_source" = startup ] && [ -z "${SESSION_START_SYNCED:-}" ]; then
  sync_new_web_session
  update_local_main
  # The fast-forward may have changed this script, so the rest of the start-up
  # runs from the new copy.
  if [ "$checkout_moved" -eq 1 ]; then
    SESSION_START_SYNCED=1 exec "$0" </dev/null
  fi
fi

# `npm ci` installs from package-lock.json without rewriting it: `npm install`
# leaves the lockfile dirty when the container's npm differs from the
# maintainer's.
if [ "${CLAUDE_CODE_REMOTE:-}" = "true" ]; then
  npm ci
fi

# Refresh the GitHub issue cache and surface it as session context (see
# AGENTS.md, "Tracking open work"). Uses `gh` when it is on PATH and
# authenticated, and otherwise `--fetch-api`, whose token and rate-limit
# handling `issues.mjs`'s header covers. Either fetch is best-effort: a
# rate-limited or failed one must not fail session start. When neither works,
# AGENTS.md, "Tracking open work" says what the agent does then.
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  node .claude/scripts/issues.mjs --fetch && cat .claude/cache/issues/index.md || true
else
  node .claude/scripts/issues.mjs --fetch-api && cat .claude/cache/issues/index.md || true
fi

if [ "${CLAUDE_CODE_REMOTE:-}" != "true" ]; then
  exit 0
fi

# The web session's clone is shallow, which hides history from `git log` and
# `git merge-base --is-ancestor` against a release tag. Fetching the rest, with
# the release tags, is best-effort, since a failed fetch must not fail session
# start. A single-branch clone's fetch refspec can name a branch the remote
# lacks, which fails the plain fetch, so the retry names main.
if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
  git fetch --unshallow --tags -q origin 2>/dev/null \
    || git fetch --unshallow --tags -q origin "+refs/heads/main:refs/remotes/origin/main" \
    || echo "git fetch --unshallow failed; history stays shallow." >&2
fi
