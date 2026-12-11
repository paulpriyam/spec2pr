#!/usr/bin/env bash
# gh-as.sh [-C DIR] -- COMMAND...
# Runs one git/gh command as the GitHub account that can push to DIR's origin, without touching the
# active gh account. `gh auth switch` changes the account for every session on this machine, so one
# feature switching accounts used to break another feature's push or PR.
#
#   gh-as.sh -C <worktree> -- git push -u origin ff/KEY
#   gh-as.sh -C <worktree> -- gh pr create --title ... --body-file ...
#
# The account is picked once per repo (first logged-in account with push access, active one first)
# and cached in ~/.spec2pr/gh-accounts.json. Set SPEC2PR_GH_ACCOUNT to force one.
# Only https remotes need this for git; ssh remotes use your ssh key, and gh commands still get the token.
set -u
dir="$PWD"
if [ "${1:-}" = "-C" ]; then dir="$2"; shift 2; fi
[ "${1:-}" = "--" ] && shift
[ $# -gt 0 ] || { echo "usage: gh-as.sh [-C DIR] -- COMMAND..." >&2; exit 64; }

url=$(git -C "$dir" remote get-url origin 2>/dev/null)
slug=$(sed -nE 's#^(https://|git@|ssh://git@)github\.com[:/]([^/]+/[^/]+)$#\2#p' <<<"$url"); slug="${slug%.git}"
if [ -z "$slug" ]; then cd "$dir" && exec "$@"; fi   # not GitHub: run as is

cache="${SPEC2PR_HOME:-$HOME/.spec2pr}/gh-accounts.json"
acct="${SPEC2PR_GH_ACCOUNT:-}"
[ -z "$acct" ] && [ -f "$cache" ] && acct=$(jq -r --arg s "$slug" '.[$s] // ""' "$cache" 2>/dev/null)
token=""
[ -n "$acct" ] && token=$(gh auth token -h github.com -u "$acct" 2>/dev/null)
if [ -z "$token" ]; then
  acct=""
  accounts=$(gh auth status -h github.com --json hosts 2>/dev/null |
             jq -r '.hosts["github.com"] // [] | sort_by(.active | not) | .[].login')
  for a in $accounts; do
    t=$(gh auth token -h github.com -u "$a" 2>/dev/null) || continue
    if [ "$(GH_TOKEN="$t" gh api "repos/$slug" --jq '.permissions.push' 2>/dev/null)" = "true" ]; then
      acct="$a"; token="$t"; break
    fi
  done
  if [ -z "$acct" ]; then
    echo "gh-as: no logged-in gh account can push to $slug (tried: ${accounts:-none}). Running with the active account." >&2
    cd "$dir" && exec "$@"
  fi
  mkdir -p "$(dirname "$cache")"
  { [ -f "$cache" ] && cat "$cache" || echo '{}'; } | jq --arg s "$slug" --arg a "$acct" '.[$s] = $a' > "$cache.tmp" && mv "$cache.tmp" "$cache"
fi

echo "gh-as: running as $acct for $slug" >&2
cd "$dir" || exit 1
# GH_TOKEN covers gh; the git config below makes https git use the same token for this command only.
# The insteadOf puts a username in the URL so a github.com entry in ~/.netrc (which curl reads
# before any credential helper) no longer matches, and git asks gh for the token.
export GH_TOKEN="$token"
export GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=credential.https://github.com.helper GIT_CONFIG_VALUE_0= \
       GIT_CONFIG_KEY_1=credential.https://github.com.helper GIT_CONFIG_VALUE_1='!gh auth git-credential' \
       GIT_CONFIG_KEY_2=url.https://x-access-token@github.com/.insteadOf GIT_CONFIG_VALUE_2=https://github.com/
exec "$@"
