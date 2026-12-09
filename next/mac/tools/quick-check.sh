#!/bin/bash
# Quick Mac checks on any branch of this repository (try-wizard#387): the same checks a pull request's merge waits for,
# so side work arrives already checked and the Builder can take it as it is.
#
#   next/mac/tools/quick-check.sh <branch> [--no-wait]
#
# Starts, on that branch:
#   CI           (ci.yml): Tests and Build on macos-15
#   Mac release  (release.yml, check mode): the app and DMG built on GitHub's Macs with the code-only guest update,
#                then the fresh-Mac launch tests on macos-15 and macOS 27. Nothing is signed or published: on a
#                branch the workflow runs exactly like a pull request.
# and waits for both (unless --no-wait), printing each run's link. Exit 0 when both passed.
# The branch must be pushed to humanitylabs-org/try-wizard (no forks). Needs gh signed in with Actions write.
# The full fresh-Mac setup (fresh-mac.yml on Thales) is advisory and runs once a day; start it on a PR with
# `gh workflow run fresh-mac.yml -f pr=<n>`.
set -euo pipefail
BR=${1:?usage: quick-check.sh <branch> [--no-wait]}; WAIT=yes; [[ "${2:-}" == --no-wait ]] && WAIT=no
REPO=${QUICK_CHECK_REPO:-humanitylabs-org/try-wizard}
git ls-remote --exit-code --heads "https://github.com/$REPO.git" "$BR" >/dev/null \
  || { echo "branch '$BR' is not on $REPO: push it first (git push -u origin $BR)" >&2; exit 2; }
since=$(date -u +%FT%TZ)
gh workflow run ci.yml -R "$REPO" --ref "$BR"
gh workflow run release.yml -R "$REPO" --ref "$BR"
run_of() {   # newest dispatch run of workflow $1 on the branch, started after $since
  local id=""
  for _ in $(seq 1 30); do
    id=$(gh run list -R "$REPO" -w "$1" -b "$BR" -e workflow_dispatch -L 5 --json databaseId,createdAt \
         -q "[.[] | select(.createdAt >= \"$since\")] | sort_by(.createdAt) | last | .databaseId // empty")
    [[ -n "$id" ]] && { echo "$id"; return; }
    sleep 4
  done
  echo "could not find the $1 run for $BR" >&2; return 1
}
CI=$(run_of ci.yml); REL=$(run_of release.yml)
echo "CI:          https://github.com/$REPO/actions/runs/$CI"
echo "Mac release: https://github.com/$REPO/actions/runs/$REL"
[[ $WAIT == yes ]] || exit 0
rc=0
for id in "$CI" "$REL"; do gh run watch "$id" -R "$REPO" --exit-status >/dev/null 2>&1 || rc=1; done
for id in "$CI" "$REL"; do gh run view "$id" -R "$REPO" --json name,conclusion,url -q '"\(.name): \(.conclusion)  \(.url)"'; done
exit $rc
