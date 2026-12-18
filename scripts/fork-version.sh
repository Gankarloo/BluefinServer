#!/usr/bin/env bash
# Fork only: print the next fork release version for REF (default HEAD):
# <upstream>.<n>, where <upstream> is the newest official release whose
# commit REF contains and <n> counts this fork's releases on that base.
#
#   bash scripts/fork-version.sh [REF]
#   just set-version "$(bash scripts/fork-version.sh)"
#
# 26.12.4481.1 sorts (strverscmp) above 26.12.4481 and below 26.12.4482, so
# a node following the fork takes the next official release as an update
# once it switches back, and a node following the official releases takes a
# fork release built on the one it runs. Needs gh, and the upstream commits
# fetched (git fetch upstream).
#
# Environment: UPSTREAM_REPO (projectbluefin/server), FORK_REPO
# (Gankarloo/BluefinServer).
set -euo pipefail

upstream="${UPSTREAM_REPO:-projectbluefin/server}"
fork="${FORK_REPO:-Gankarloo/BluefinServer}"
ref="$(git rev-parse --verify "${1:-HEAD}^{commit}")"

die() { echo "fork-version: $*" >&2; exit 1; }

base=""
while read -r tag target; do
    git cat-file -e "${target}^{commit}" 2>/dev/null || continue
    if git merge-base --is-ancestor "${target}" "${ref}"; then
        base="${tag#v}"
        break
    fi
done < <(gh api --paginate "repos/${upstream}/releases?per_page=100" \
    --jq '.[] | select(.draft | not) | select(.prerelease | not) | "\(.tag_name) \(.target_commitish)"')
[ -n "${base}" ] || die "no ${upstream} release is in the history of ${ref} (git fetch upstream?)"

n=0
while read -r tag; do
    suffix="${tag#"v${base}."}"
    if [[ "${suffix}" =~ ^[0-9]+$ ]] && (( suffix > n )); then n="${suffix}"; fi
done < <(gh api --paginate "repos/${fork}/releases?per_page=100" --jq '.[].tag_name')

version="${base}.$((n + 1))"
[[ "${version}" =~ ^[0-9][0-9A-Za-z.]{0,16}$ ]] || die "${version} is not a valid image-version (at most 17 characters)"
echo "${version}"
