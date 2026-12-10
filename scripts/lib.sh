#!/usr/bin/env bash
# Shared helpers for spec2pr scripts. Source it: . "$(dirname "$0")/lib.sh"
#
# State always lives in the MAIN checkout's .agent-state/, even when work happens in a feature
# worktree (<root>/.ff-worktrees/<KEY>), so the dashboard, the commit gate and every session agree.

# ff_root DIR -> the main checkout of the git repo containing DIR (DIR itself outside git).
ff_root() {
  local dir="${1:-$PWD}" common
  common=$(cd "$dir" 2>/dev/null && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd -P)
  case "$common" in
    */.git) dirname "$common" ;;
    *) (cd "$dir" 2>/dev/null && pwd -P) || echo "$dir" ;;
  esac
}

# ff_cmd_dir CWD COMMAND -> the directory a git command will run in: `git -C <dir>`, else a leading
# `cd <dir> &&`, else CWD.
ff_cmd_dir() {
  local cwd="$1" cmd="$2" d=""
  d=$(grep -oE 'git[[:space:]]+-C[[:space:]]+("[^"]+"|'"'"'[^'"'"']+'"'"'|[^[:space:]]+)' <<<"$cmd" | head -1 | sed -E 's/^git[[:space:]]+-C[[:space:]]+//')
  [ -z "$d" ] && d=$(grep -oE '^[[:space:]]*cd[[:space:]]+("[^"]+"|'"'"'[^'"'"']+'"'"'|[^[:space:];&]+)' <<<"$cmd" | head -1 | sed -E 's/^[[:space:]]*cd[[:space:]]+//')
  d="${d%\"}"; d="${d#\"}"; d="${d%\'}"; d="${d#\'}"
  d="${d/#\~/$HOME}"
  case "$d" in "") echo "$cwd" ;; /*) echo "$d" ;; *) echo "$cwd/$d" ;; esac
}

# ff_branch_key ROOT DIR -> the feature whose branch is checked out in DIR (branch ff/<KEY>, or a
# state file whose .branch equals it), or nothing.
ff_branch_key() {
  local sd="$1/.agent-state" b k
  b=$(git -C "$2" branch --show-current 2>/dev/null) || return 0
  [ -n "$b" ] || return 0
  case "$b" in ff/*) k="${b#ff/}"; [ -f "$sd/$k.json" ] && { echo "$k"; return 0; } ;; esac
  ls "$sd"/*.json >/dev/null 2>&1 || return 0
  jq -r --arg b "$b" 'select(type == "object" and .branch == $b and .ticket != null) | .ticket' "$sd"/*.json 2>/dev/null | head -1
}

# ff_active_count SD [EXCEPT] -> how many features in SD are marked "active": true (EXCEPT not counted).
ff_active_count() {
  ls "$1"/*.json >/dev/null 2>&1 || { echo 0; return; }
  jq -r --arg x "$2" 'select(type == "object" and .active == true and .phase != "done" and .ticket != $x) | .ticket' \
    "$1"/*.json 2>/dev/null | wc -l | tr -d ' '
}

# ff_key ROOT CWD [SESSION_ID] [COMMAND] -> the active feature KEY for this context, or nothing.
# Candidates, in order: cwd inside a feature worktree; a worktree path named in the command; the
# branch the command's git dir has checked out (only when COMMAND is given: the commit gate); this
# session's feature (written by on-prompt.sh); the repo's most recent feature (.agent-state/current).
# The first candidate with a state file wins. `current` is used only when no other feature is active:
# with several sessions running, it names whichever feature started last, which is usually not this
# session's (that used to block pushes on another feature's verdicts).
# If no candidate has a state file, a worktree candidate is still returned (the gate then refuses:
# state is missing). A feature whose state says "active": false counts as no feature.
ff_key() {
  local root="$1" cwd="$2" sid="$3" cmd="$4" sd="$1/.agent-state" k from_wt="" from_cmd="" from_br="" from_sid="" from_cur=""
  local real
  real="$(cd "$cwd" 2>/dev/null && pwd -P)/"
  case "$real" in
    "$root/.ff-worktrees/"*) from_wt="${real#"$root/.ff-worktrees/"}"; from_wt="${from_wt%%/*}" ;;
  esac
  [ -n "$cmd" ] && from_cmd=$(grep -oE '\.ff-worktrees/[A-Za-z0-9._-]+' <<<"$cmd" | head -1 | cut -d/ -f2)
  [ -n "$cmd" ] && [ -z "$from_wt$from_cmd" ] && from_br=$(ff_branch_key "$root" "$(ff_cmd_dir "$cwd" "$cmd")")
  [ -n "$sid" ] && [ -f "$sd/sessions/$sid" ] && from_sid=$(tr -d '[:space:]' < "$sd/sessions/$sid")
  [ -f "$sd/current" ] && from_cur=$(tr -d '[:space:]' < "$sd/current")
  if [ -n "$from_cur" ] && [ "$(ff_active_count "$sd" "$from_cur")" != "0" ]; then from_cur=""; fi
  # For a commit/push, `current` must also own the branch being pushed: pushing your own unrelated
  # branch while one pipeline runs is not that pipeline's business.
  if [ -n "$from_cur" ] && [ -n "$cmd" ] && [ -z "$from_br" ]; then
    local cb b
    cb=$(jq -r '.branch // ""' "$sd/$from_cur.json" 2>/dev/null)
    b=$(git -C "$(ff_cmd_dir "$cwd" "$cmd")" branch --show-current 2>/dev/null)
    [ -n "$cb" ] && [ -n "$b" ] && [ "$cb" != "$b" ] && from_cur=""
  fi
  local key=""
  for k in "$from_wt" "$from_cmd" "$from_br" "$from_sid" "$from_cur"; do
    [ -n "$k" ] && [ -f "$sd/$k.json" ] && { key="$k"; break; }
  done
  [ -z "$key" ] && key="${from_wt:-$from_cmd}"
  [ -z "$key" ] && return 0
  [ "$(jq -r 'if .active == false then "off" else "on" end' "$sd/$key.json" 2>/dev/null)" = "off" ] && return 0
  echo "$key"
}

# ff_key_from_arg ARG -> KEY exactly as /ship-feature derives it from its first argument.
ff_key_from_arg() {
  local a="$1"
  if [[ "$a" =~ ^[A-Z][A-Z0-9]+-[0-9]+$ ]]; then echo "$a"
  elif [[ "$a" =~ ^#([0-9]+)$ ]] || [[ "$a" =~ /issues/([0-9]+) ]]; then echo "gh-${BASH_REMATCH[1]}"
  else tr '[:upper:]' '[:lower:]' <<<"$a" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
  fi
}

# ff_program_root ROOT SESSION_ID -> the program dir if this session runs /ship-program, else ROOT.
# A /ship-program session works from wherever it was started (its cwd is not the program dir), so
# on-prompt.sh maps the session to its program in ~/.spec2pr/sessions/<sid>.
ff_program_root() {
  local f="${SPEC2PR_HOME:-$HOME/.spec2pr}/sessions/$2"
  if [ -n "$2" ] && [ -f "$f" ] && [ -d "$(head -1 "$f")" ]; then head -1 "$f"; else echo "$1"; fi
}
